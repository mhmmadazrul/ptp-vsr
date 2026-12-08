-- PTP VSR — Teams, duplicate-reference block, edit every phase, archive
-- Run once in Supabase → SQL Editor BEFORE the new app version goes live. Safe to re-run.
-- Needs migration_add_datetimes.sql and migration_prediction_audit.sql to have been run first.
--
-- The existing prediction audit trigger stays as it is. This adds, next to it:
--   1. Columns: team per phase, edit tracking for all phases, archive.
--   2. Team roster table (employee ID → A / B / C). The app can only ask "which team is this ID?".
--      The roster rows are loaded by a separate script that is NOT kept in this public repository.
--   3. A guard trigger on vsr_records that
--        • refuses a vessel reference that is already used (open, completed or archived),
--        • stamps the team when a phase is first saved, and keeps it after that,
--        • refuses a change to a saved arrival or departure without remarks + editor ID, and logs old → new,
--        • logs Remove (→ Archive) and Restore, which also need remarks.
--   4. The app can no longer delete rows: Remove always means Archive.

begin;

-- 1 ── Columns ───────────────────────────────────────────────────────────
alter table public.vsr_records
  add column if not exists arrival_team     text,               -- 'A' / 'B' / 'C'; null = No team
  add column if not exists prediction_team  text,
  add column if not exists departure_team   text,
  add column if not exists edit_count       integer not null default 0,   -- every edit, remove and restore
  add column if not exists last_edited_by   text,
  add column if not exists last_edited_at   timestamptz,
  add column if not exists last_edit_reason text,
  add column if not exists archived_at      timestamptz,        -- null = active
  add column if not exists archived_by      text,
  add column if not exists archived_team    text,
  add column if not exists archived_reason  text;

-- 2 ── Team roster ───────────────────────────────────────────────────────
create table if not exists public.vsr_team_roster (
  employee_id text primary key,                                 -- stored without leading zeros
  team        text not null check (team in ('A', 'B', 'C')),
  updated_at  timestamptz not null default now()
);
alter table public.vsr_team_roster enable row level security;   -- no policies: not readable through the API
revoke all on public.vsr_team_roster from anon, authenticated;

create or replace function public.vsr_id_key(p text) returns text
language sql immutable set search_path = '' as
$$ select ltrim(upper(btrim(coalesce(p, ''))), '0') $$;

-- Team of one employee ID, or null. Used by the triggers and by the app's ID chip.
create or replace function public.vsr_team_of(p_employee_id text) returns text
language sql stable security definer set search_path = '' as
$$ select r.team from public.vsr_team_roster r where r.employee_id = public.vsr_id_key(p_employee_id) $$;
revoke all on function public.vsr_team_of(text) from public;
grant execute on function public.vsr_team_of(text) to anon, authenticated;

-- 3 ── Audit log: also record the editor's team ───────────────────────────
alter table public.vsr_audit_log add column if not exists edited_team text;

create or replace function public.vsr_audit_stamp_team() returns trigger
language plpgsql security definer set search_path = '' as
$$ begin NEW.edited_team := public.vsr_team_of(NEW.edited_by); return NEW; end $$;

create or replace trigger vsr_audit_stamp_team_trg
  before insert on public.vsr_audit_log
  for each row execute function public.vsr_audit_stamp_team();

-- 4 ── Guard trigger on vsr_records ───────────────────────────────────────
-- Same reference = same characters, whatever the capitals or spaces
create or replace function public.vsr_ref_key(p text) returns text
language sql immutable set search_path = '' as
$$ select upper(regexp_replace(coalesce(p, ''), '\s+', '', 'g')) $$;
create index if not exists vsr_records_ref_key_idx on public.vsr_records (public.vsr_ref_key(vessel_reference));

-- Field-by-field differences between two versions of a row
create or replace function public.vsr_diff(o jsonb, n jsonb, fields text[]) returns jsonb
language sql immutable set search_path = '' as
$$ select coalesce(jsonb_object_agg(f, jsonb_build_object('old', o -> f, 'new', n -> f)), '{}'::jsonb)
   from unnest(fields) f where (o -> f) is distinct from (n -> f) $$;

create or replace function public.vsr_record_guard() returns trigger
language plpgsql security definer set search_path = '' as
$$
declare
  arrival_fields text[] := array['vessel_name','vessel_reference','first_line_time','rtw_time','first_lift_time',
    'first_line_at','rtw_at','first_lift_at','arrival_remarks','quick_start_minutes','quick_start_class'];
  prediction_fields text[] := array['qc_number','qc_model','qc_speed','cmph','f1','f2','f3','f4','f5','f6','f7','f8',
    'container_min','gantry_min','buffer_min','total_min','predicted_last_lift_time','suggested_srt',
    'predicted_last_lift_at','suggested_srt_at','prediction_remarks'];
  departure_fields text[] := array['actual_last_lift_time','actual_pilot_onboard_time','actual_srt_time','last_line_time',
    'actual_last_lift_at','pilot_onboard_at','actual_srt_at','last_line_at','departure_remarks',
    'quick_sail_minutes','quick_sail_class'];
  idle_fields text[] := array['total_idle_minutes','total_idle_class'];                       -- follows arrival or departure
  srt_fields  text[] := array['srt_window_start','srt_window_end','srt_class','deviation_minutes']; -- follows prediction or departure
  o jsonb; n jsonb; d_arr jsonb; d_pred jsonb := '{}'; d_dep jsonb := '{}'; d_idle jsonb := '{}'; d_srt jsonb := '{}';
  act text; why text; who text; dup text;
  had_pred boolean; had_dep boolean;
begin
  why := btrim(coalesce(NEW.edit_reason_input, ''));
  who := btrim(coalesce(NEW.edit_by_input, ''));

  -- Poka-yoke: one record per vessel reference. The lock makes two phones saving at once take turns.
  if TG_OP = 'INSERT' or public.vsr_ref_key(NEW.vessel_reference) <> public.vsr_ref_key(OLD.vessel_reference) then
    if public.vsr_ref_key(NEW.vessel_reference) = '' then
      raise exception 'Vessel reference is required' using errcode = 'VSR02';
    end if;
    perform pg_advisory_xact_lock(hashtextextended('vsr_ref:' || public.vsr_ref_key(NEW.vessel_reference), 0));
    select r.id::text into dup from public.vsr_records r
     where public.vsr_ref_key(r.vessel_reference) = public.vsr_ref_key(NEW.vessel_reference)
       and r.id is distinct from NEW.id limit 1;
    if dup is not null then
      raise exception 'Vessel reference % is already in the system', NEW.vessel_reference using errcode = 'VSR01', detail = dup;
    end if;
  end if;

  if TG_OP = 'INSERT' then
    NEW.arrival_team := public.vsr_team_of(NEW.operator_id);
    NEW.prediction_team := case when NEW.predicted_last_lift_time is not null then public.vsr_team_of(NEW.prediction_operator) end;
    NEW.departure_team  := case when NEW.actual_last_lift_time    is not null then public.vsr_team_of(NEW.departure_operator) end;
    NEW.edit_count := 0; NEW.last_edited_by := null; NEW.last_edited_at := null; NEW.last_edit_reason := null;
    NEW.archived_at := null; NEW.archived_by := null; NEW.archived_team := null; NEW.archived_reason := null;
    NEW.edit_reason_input := null; NEW.edit_by_input := null;
    return NEW;
  end if;

  -- Remove → Archive, and Restore. Nothing else on the record changes in the same step.
  if (OLD.archived_at is null) <> (NEW.archived_at is null) then
    act := case when NEW.archived_at is null then 'restore' else 'archive' end;
    if why = '' or who = '' then
      raise exception 'Remarks and employee ID are required to remove or restore a record' using errcode = 'VSR03';
    end if;
    NEW := OLD;
    NEW.edit_count := OLD.edit_count + 1;
    if act = 'archive' then
      NEW.archived_at := now(); NEW.archived_by := who; NEW.archived_team := public.vsr_team_of(who); NEW.archived_reason := why;
    else
      NEW.archived_at := null; NEW.archived_by := null; NEW.archived_team := null; NEW.archived_reason := null;
    end if;
    insert into public.vsr_audit_log (record_id, vessel_name, action, changes, reason, edited_by)
    values (OLD.id::text, OLD.vessel_name, act, '{}'::jsonb, why, who);
    return NEW;
  end if;

  had_pred := OLD.predicted_last_lift_time is not null;
  had_dep  := OLD.actual_last_lift_time is not null;

  -- Kept by the database: who entered each phase, when, the edit counter and the archive details
  NEW.created_at := OLD.created_at; NEW.operator_id := OLD.operator_id;
  if had_pred then NEW.prediction_operator := OLD.prediction_operator; end if;
  if had_dep  then NEW.departure_operator  := OLD.departure_operator;  end if;
  NEW.edit_count := OLD.edit_count; NEW.last_edited_by := OLD.last_edited_by;
  NEW.last_edited_at := OLD.last_edited_at; NEW.last_edit_reason := OLD.last_edit_reason;
  NEW.archived_at := OLD.archived_at; NEW.archived_by := OLD.archived_by;
  NEW.archived_team := OLD.archived_team; NEW.archived_reason := OLD.archived_reason;

  -- Team: stamped when the phase is first saved. Afterwards an empty team can only be filled with the
  -- roster's own answer for that employee ID (that is how old records get their team).
  if not had_pred and NEW.predicted_last_lift_time is not null then NEW.prediction_team := public.vsr_team_of(NEW.prediction_operator);
  elsif OLD.prediction_team is not null or NEW.prediction_team is distinct from public.vsr_team_of(NEW.prediction_operator)
    then NEW.prediction_team := OLD.prediction_team; end if;
  if not had_dep and NEW.actual_last_lift_time is not null then NEW.departure_team := public.vsr_team_of(NEW.departure_operator);
  elsif OLD.departure_team is not null or NEW.departure_team is distinct from public.vsr_team_of(NEW.departure_operator)
    then NEW.departure_team := OLD.departure_team; end if;
  if OLD.arrival_team is not null or NEW.arrival_team is distinct from public.vsr_team_of(NEW.operator_id)
    then NEW.arrival_team := OLD.arrival_team; end if;

  if (had_pred and NEW.predicted_last_lift_time is null) or (had_dep and NEW.actual_last_lift_time is null) then
    raise exception 'A saved phase cannot be cleared' using errcode = 'VSR02';
  end if;
  if not had_dep and NEW.actual_last_lift_time is not null and NEW.predicted_last_lift_time is null then   -- old rows may already be like this
    raise exception 'Save the prediction before the departure' using errcode = 'VSR02';
  end if;

  -- What changed in phases that were already saved?
  o := to_jsonb(OLD); n := to_jsonb(NEW);
  d_arr := public.vsr_diff(o, n, arrival_fields);
  if had_pred then d_pred := public.vsr_diff(o, n, prediction_fields); end if;
  if had_dep then
    d_dep  := public.vsr_diff(o, n, departure_fields);
    d_idle := public.vsr_diff(o, n, idle_fields);
    d_srt  := public.vsr_diff(o, n, srt_fields);
  end if;

  if OLD.archived_at is not null and (d_arr || d_pred || d_dep || d_idle || d_srt <> '{}'
       or (not had_pred and NEW.predicted_last_lift_time is not null) or (not had_dep and NEW.actual_last_lift_time is not null)) then
    raise exception 'This record is in the Archive. Restore it before changing it.' using errcode = 'VSR04';
  end if;

  if d_arr || d_pred || d_dep || d_idle || d_srt = '{}' then return NEW; end if;       -- first save of a phase

  if why = '' or who = '' then
    raise exception 'Remarks and employee ID are required to edit a saved entry' using errcode = 'VSR03';
  end if;
  NEW.edit_count := OLD.edit_count + 1;
  NEW.last_edited_by := who; NEW.last_edited_at := now(); NEW.last_edit_reason := why;

  -- Prediction changes (with their SRT result) are logged by the existing prediction audit trigger,
  -- which runs after this one. Log everything else here.
  if d_pred <> '{}' then d_srt := '{}'; end if;
  if d_arr || d_dep || d_idle || d_srt <> '{}' then
    insert into public.vsr_audit_log (record_id, vessel_name, action, changes, reason, edited_by)
    values (OLD.id::text, NEW.vessel_name,
            case when d_arr <> '{}' and d_dep <> '{}' then 'record_edit' when d_arr <> '{}' then 'arrival_edit' else 'departure_edit' end,
            d_arr || d_dep || d_idle || d_srt, why, who);
  end if;
  return NEW;
end;
$$;

-- Trigger names run in alphabetical order: this one must come before vsr_prediction_audit_trg,
-- which uses up the remarks and employee ID sent with the change.
create or replace trigger vsr_guard_trg
  before insert or update on public.vsr_records
  for each row execute function public.vsr_record_guard();

-- 5 ── No deleting from the app ──────────────────────────────────────────
revoke delete, truncate on public.vsr_records from anon, authenticated;

commit;

-- Refresh the API schema cache so the app sees the new columns immediately
notify pgrst, 'reload schema';
