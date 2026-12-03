-- Keep historical converted Biofinger events immutable when a device user mapping
-- is refreshed. Only unconverted staging rows may follow the latest mapping.

do $$
declare
  function_definition text;
  old_filter text := '  where events.attendance_device_id = link_row.attendance_device_id
    and events.external_user_id = link_row.external_user_id
    and events.import_status in (''pending'', ''mapped'', ''ignored'');';
  new_filter text := '  where events.attendance_device_id = link_row.attendance_device_id
    and events.external_user_id = link_row.external_user_id
    and events.import_status in (''pending'', ''mapped'', ''ignored'')
    and events.converted_attendance_log_id is null;';
begin
  select pg_get_functiondef(
    'public.update_biofinger_user_mapping(uuid, uuid, text)'::regprocedure
  )
  into function_definition;

  if function_definition is null then
    raise exception 'update_biofinger_user_mapping(uuid, uuid, text) tidak ditemukan.';
  end if;

  if position(new_filter in function_definition) = 0 then
    if position(old_filter in function_definition) = 0 then
      raise exception 'Gagal memperketat mapping Biofinger: definisi fungsi tidak sesuai baseline.';
    end if;

    function_definition := replace(function_definition, old_filter, new_filter);
    execute function_definition;
  end if;
end
$$;

-- Rows whose linked attendance log still belongs to the same employee and event
-- are already converted; only their staging label was reopened by an old mapping refresh.
update public.biofinger_attendance_events as events
set import_status = 'converted',
    notes = concat_ws(
      E'\n',
      nullif(events.notes, ''),
      'SYSTEM: Status staging dinormalisasi; attendance log Biofinger sudah valid.'
    ),
    updated_at = now()
from public.attendance_logs as logs
where events.import_status = 'mapped'
  and events.converted_attendance_log_id = logs.id
  and logs.employee_id = events.employee_id
  and logs.biofinger_event_id = events.id;

-- If a historical event was later remapped to another employee, keep the original
-- attendance log immutable. The remapped event is a duplicate only when the current
-- employee already has the equivalent Biofinger event for that work date.
update public.biofinger_attendance_events as events
set import_status = 'ignored',
    converted_attendance_log_id = null,
    notes = concat_ws(
      E'\n',
      nullif(events.notes, ''),
      'SYSTEM: Event historis diabaikan setelah perubahan mapping; log karyawan lama dipertahankan dan karyawan saat ini sudah memiliki event setara.'
    ),
    updated_at = now()
from public.attendance_logs as old_logs
where events.import_status = 'mapped'
  and events.converted_attendance_log_id = old_logs.id
  and old_logs.employee_id is distinct from events.employee_id
  and exists (
    select 1
    from public.attendance_logs as current_logs
    where current_logs.employee_id = events.employee_id
      and current_logs.attendance_date = events.attendance_date
      and current_logs.event_type = events.normalized_event_type
      and current_logs.source = 'biofinger'
  );

create or replace function public.get_biofinger_pipeline_health()
returns jsonb
language sql
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'status', case
      when coalesce(state.consecutive_failures, 0) > 0
        or exists (select 1 from public.biofinger_attendance_events where import_status = 'error')
        then 'error'
      when exists (
        select 1
        from public.biofinger_attendance_events
        where import_status = 'mapped'
          and converted_attendance_log_id is null
          and updated_at < now() - interval '5 minutes'
      ) then 'stalled'
      else 'healthy'
    end,
    'mapped_events', (
      select count(*)
      from public.biofinger_attendance_events
      where import_status = 'mapped'
        and converted_attendance_log_id is null
    ),
    'stalled_mapped_events', (
      select count(*)
      from public.biofinger_attendance_events
      where import_status = 'mapped'
        and converted_attendance_log_id is null
        and updated_at < now() - interval '5 minutes'
    ),
    'oldest_mapped_at', (
      select min(updated_at)
      from public.biofinger_attendance_events
      where import_status = 'mapped'
        and converted_attendance_log_id is null
    ),
    'pending_events', (select count(*) from public.biofinger_attendance_events where import_status = 'pending'),
    'error_events', (select count(*) from public.biofinger_attendance_events where import_status = 'error'),
    'payroll_queue', (select count(*) from public.biofinger_payroll_refresh_queue),
    'payroll_queue_failed', (
      select count(*)
      from public.biofinger_payroll_refresh_queue
      where attempts > 0
    ),
    'last_started_at', state.last_started_at,
    'last_succeeded_at', state.last_succeeded_at,
    'last_error_at', state.last_error_at,
    'last_error', coalesce(state.last_error, ''),
    'consecutive_failures', coalesce(state.consecutive_failures, 0),
    'last_result', coalesce(state.last_result, '{}'::jsonb)
  )
  from public.biofinger_pipeline_state as state
  where state.pipeline_key = 'attendance-conversion';
$$;

revoke all on function public.get_biofinger_pipeline_health() from public;
grant execute on function public.get_biofinger_pipeline_health() to authenticated;
grant execute on function public.get_biofinger_pipeline_health() to service_role;

insert into public.audit_logs(actor_name, action, target_table, target_id, status, metadata)
values (
  'System',
  'Protect converted Biofinger events from mapping refresh',
  'biofinger_attendance_events',
  '20261203000300',
  'success',
  '{"source":"migration","module":"biofinger","historical_logs_immutable":true,"staging_status_repaired":true}'::jsonb
);
