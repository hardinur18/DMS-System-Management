-- Keep Biofinger ingestion responsive under mixed current/historical backlog.
-- Conversion stays on the existing business rules, but is bounded, serialized,
-- current-day first, and no longer waits for payroll-cycle rebuilding.

create extension if not exists pg_cron with schema extensions;

create table if not exists public.biofinger_payroll_refresh_queue (
  employee_id uuid primary key references public.employees(id) on delete cascade,
  min_attendance_date date not null,
  max_attendance_date date not null,
  requested_at timestamptz not null default now(),
  attempts integer not null default 0,
  last_attempt_at timestamptz,
  last_error text,
  updated_at timestamptz not null default now(),
  constraint biofinger_payroll_refresh_queue_date_check
    check (min_attendance_date <= max_attendance_date)
);

create index if not exists idx_biofinger_payroll_refresh_queue_requested
on public.biofinger_payroll_refresh_queue(requested_at, attempts);

alter table public.biofinger_payroll_refresh_queue enable row level security;
revoke all on table public.biofinger_payroll_refresh_queue from public, anon, authenticated;
grant select, insert, update, delete on public.biofinger_payroll_refresh_queue to service_role;

create table if not exists public.biofinger_pipeline_state (
  pipeline_key text primary key,
  last_started_at timestamptz,
  last_succeeded_at timestamptz,
  last_error_at timestamptz,
  last_error text,
  consecutive_failures integer not null default 0,
  last_result jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

alter table public.biofinger_pipeline_state enable row level security;
revoke all on table public.biofinger_pipeline_state from public, anon, authenticated;
grant select, insert, update, delete on public.biofinger_pipeline_state to service_role;

insert into public.biofinger_pipeline_state(pipeline_key)
values ('attendance-conversion')
on conflict (pipeline_key) do nothing;

do $$
declare
  function_definition text;
  old_limit text := 'safe_limit integer := least(greatest(coalesce(target_limit, 1000), 1), 5000);';
  new_limit text := 'safe_limit integer := least(greatest(coalesce(target_limit, 10), 1), 10);';
  permission_block text := '  if actor_role = ''authenticated''
     and not (
       public.has_app_permission(''biofinger.manage'')
       or public.has_app_permission(''attendance.review'')
       or public.has_app_permission(''employees.manage'')
     ) then
    raise exception ''Tidak punya izin untuk memproses absensi Biofinger.''
      using errcode = ''42501'';
  end if;';
  lock_block text := permission_block || '

  if not pg_try_advisory_xact_lock(hashtext(''dms-biofinger-attendance-conversion'')) then
    events_selected := 0;
    events_converted := 0;
    events_ignored := 0;
    events_error := 0;
    attendance_logs_upserted := 0;
    employees_refreshed := 0;
    return next;
    return;
  end if;';
  old_order text := '    order by events.device_event_at asc';
  new_order text := '    order by
      case
        when (events.device_event_at at time zone ''Asia/Jakarta'')::date
           = (now() at time zone ''Asia/Jakarta'')::date then 0
        else 1
      end,
      events.device_event_at asc';
  old_payroll_block text := '  select count(*)::integer
  into employees_refreshed
  from (
    select public.refresh_employee_payroll_cycles(affected_employees.employee_id)
    from (
      select distinct tmp_biofinger_upserted.employee_id
      from tmp_biofinger_upserted
      where tmp_biofinger_upserted.employee_id is not null
    ) as affected_employees
  ) as refreshed_employees;';
  new_payroll_block text := '  insert into public.biofinger_payroll_refresh_queue (
    employee_id,
    min_attendance_date,
    max_attendance_date,
    requested_at,
    attempts,
    last_attempt_at,
    last_error,
    updated_at
  )
  select
    upserted.employee_id,
    min(upserted.attendance_date),
    max(upserted.attendance_date),
    now(),
    0,
    null,
    null,
    now()
  from tmp_biofinger_upserted as upserted
  where upserted.employee_id is not null
    and upserted.attendance_date is not null
  group by upserted.employee_id
  on conflict (employee_id) do update set
    min_attendance_date = least(
      public.biofinger_payroll_refresh_queue.min_attendance_date,
      excluded.min_attendance_date
    ),
    max_attendance_date = greatest(
      public.biofinger_payroll_refresh_queue.max_attendance_date,
      excluded.max_attendance_date
    ),
    requested_at = now(),
    attempts = 0,
    last_attempt_at = null,
    last_error = null,
    updated_at = now();

  get diagnostics employees_refreshed = row_count;';
begin
  select pg_get_functiondef(
    'public.convert_biofinger_attendance_events(uuid, integer)'::regprocedure
  )
  into function_definition;

  if function_definition is null then
    raise exception 'convert_biofinger_attendance_events(uuid, integer) tidak ditemukan.';
  end if;

  if position(old_limit in function_definition) = 0
     or position(permission_block in function_definition) = 0
     or position(old_order in function_definition) = 0
     or position(old_payroll_block in function_definition) = 0 then
    raise exception 'Gagal hardening pipeline Biofinger: definisi fungsi tidak sesuai baseline.';
  end if;

  function_definition := replace(function_definition, old_limit, new_limit);
  function_definition := replace(function_definition, permission_block, lock_block);
  function_definition := replace(function_definition, old_order, new_order);
  function_definition := replace(function_definition, old_payroll_block, new_payroll_block);
  execute function_definition;
end
$$;

revoke all on function public.convert_biofinger_attendance_events(uuid, integer) from public;
grant execute on function public.convert_biofinger_attendance_events(uuid, integer) to authenticated;
grant execute on function public.convert_biofinger_attendance_events(uuid, integer) to service_role;

create or replace function public.process_biofinger_payroll_refresh_queue(
  target_limit integer default 5
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  safe_limit integer := least(greatest(coalesce(target_limit, 5), 1), 10);
  queue_record record;
  processed_count integer := 0;
  failed_count integer := 0;
begin
  for queue_record in
    select queue.*
    from public.biofinger_payroll_refresh_queue as queue
    order by queue.requested_at asc, queue.attempts asc
    limit safe_limit
    for update skip locked
  loop
    begin
      perform public.refresh_employee_payroll_cycles(queue_record.employee_id);

      delete from public.biofinger_payroll_refresh_queue
      where employee_id = queue_record.employee_id;

      processed_count := processed_count + 1;
    exception when others then
      update public.biofinger_payroll_refresh_queue
      set attempts = attempts + 1,
          last_attempt_at = now(),
          last_error = sqlerrm,
          updated_at = now()
      where employee_id = queue_record.employee_id;

      failed_count := failed_count + 1;
    end;
  end loop;

  return jsonb_build_object(
    'processed', processed_count,
    'failed', failed_count,
    'remaining', (select count(*) from public.biofinger_payroll_refresh_queue)
  );
end;
$$;

revoke all on function public.process_biofinger_payroll_refresh_queue(integer) from public;
grant execute on function public.process_biofinger_payroll_refresh_queue(integer) to service_role;

create or replace function public.process_biofinger_conversion_queue(
  target_limit integer default 10
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  conversion_result record;
  result_json jsonb;
begin
  insert into public.biofinger_pipeline_state(pipeline_key, last_started_at, updated_at)
  values ('attendance-conversion', now(), now())
  on conflict (pipeline_key) do update set
    last_started_at = excluded.last_started_at,
    updated_at = now();

  begin
    select *
    into conversion_result
    from public.convert_biofinger_attendance_events(null, target_limit);

    result_json := jsonb_build_object(
      'events_selected', coalesce(conversion_result.events_selected, 0),
      'events_converted', coalesce(conversion_result.events_converted, 0),
      'events_ignored', coalesce(conversion_result.events_ignored, 0),
      'events_error', coalesce(conversion_result.events_error, 0),
      'attendance_logs_upserted', coalesce(conversion_result.attendance_logs_upserted, 0),
      'payroll_refresh_queued', coalesce(conversion_result.employees_refreshed, 0)
    );

    update public.biofinger_pipeline_state
    set last_succeeded_at = now(),
        last_error = null,
        consecutive_failures = 0,
        last_result = result_json,
        updated_at = now()
    where pipeline_key = 'attendance-conversion';

    return result_json;
  exception when others then
    update public.biofinger_pipeline_state
    set last_error_at = now(),
        last_error = sqlerrm,
        consecutive_failures = consecutive_failures + 1,
        last_result = jsonb_build_object('error', sqlerrm),
        updated_at = now()
    where pipeline_key = 'attendance-conversion';

    return jsonb_build_object('error', sqlerrm);
  end;
end;
$$;

revoke all on function public.process_biofinger_conversion_queue(integer) from public;
grant execute on function public.process_biofinger_conversion_queue(integer) to service_role;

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
          and updated_at < now() - interval '5 minutes'
      ) then 'stalled'
      else 'healthy'
    end,
    'mapped_events', (select count(*) from public.biofinger_attendance_events where import_status = 'mapped'),
    'stalled_mapped_events', (
      select count(*)
      from public.biofinger_attendance_events
      where import_status = 'mapped'
        and updated_at < now() - interval '5 minutes'
    ),
    'oldest_mapped_at', (select min(updated_at) from public.biofinger_attendance_events where import_status = 'mapped'),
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

do $$
declare
  existing_job record;
begin
  for existing_job in
    select jobid from cron.job
    where jobname in ('dms-biofinger-conversion', 'dms-biofinger-payroll-refresh')
  loop
    perform cron.unschedule(existing_job.jobid);
  end loop;

  perform cron.schedule(
    'dms-biofinger-conversion',
    '* * * * *',
    'select public.process_biofinger_conversion_queue(10);'
  );

  perform cron.schedule(
    'dms-biofinger-payroll-refresh',
    '* * * * *',
    'select public.process_biofinger_payroll_refresh_queue(5);'
  );
end
$$;

insert into public.audit_logs(actor_name, action, target_table, target_id, status, metadata)
values (
  'System',
  'Harden Biofinger conversion pipeline',
  'biofinger_attendance_events',
  '20261203000200',
  'success',
  '{"source":"migration","module":"biofinger","batch_limit":10,"current_day_priority":true,"payroll_queue":true,"retry_schedule":"every-minute"}'::jsonb
);
