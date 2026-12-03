-- Avoid refreshing every active employee for the entire date span of a
-- Biofinger batch. A mixed historical/current backlog made that global refresh
-- exceed the database statement timeout and left otherwise valid events mapped.
do $$
declare
  function_definition text;
  old_block text := '  perform public.refresh_attendance_daily_summaries(
    (select min(attendance_date) from tmp_biofinger_upserted),
    (select max(attendance_date) from tmp_biofinger_upserted)
  );';
  new_block text := '  for employee_record in
    select distinct
      upserted.employee_id,
      upserted.attendance_date
    from tmp_biofinger_upserted as upserted
    where upserted.employee_id is not null
      and upserted.attendance_date is not null
  loop
    perform public.refresh_attendance_daily_summary(
      employee_record.employee_id,
      employee_record.attendance_date
    );
    perform public.refresh_attendance_daily_summary(
      employee_record.employee_id,
      employee_record.attendance_date - 1
    );
  end loop;';
begin
  select pg_get_functiondef(
    'public.convert_biofinger_attendance_events(uuid, integer)'::regprocedure
  )
  into function_definition;

  if function_definition is null then
    raise exception 'convert_biofinger_attendance_events(uuid, integer) tidak ditemukan.';
  end if;

  if position('from tmp_biofinger_upserted as upserted' in function_definition) > 0
     and position('refresh_attendance_daily_summary(' in function_definition) > 0
     and position(old_block in function_definition) = 0 then
    return;
  end if;

  if position(old_block in function_definition) = 0 then
    raise exception 'Gagal optimasi konversi Biofinger: blok refresh global tidak ditemukan.';
  end if;

  function_definition := replace(function_definition, old_block, new_block);
  execute function_definition;
end
$$;

revoke all on function public.convert_biofinger_attendance_events(uuid, integer) from public;
grant execute on function public.convert_biofinger_attendance_events(uuid, integer) to authenticated;
grant execute on function public.convert_biofinger_attendance_events(uuid, integer) to service_role;

insert into public.audit_logs (actor_name, action, target_table, target_id, status, metadata)
values (
  'System',
  'Optimize Biofinger attendance conversion refresh',
  'biofinger_attendance_events',
  '20261203000100',
  'success',
  '{"source":"migration","module":"biofinger","optimization":"refresh-affected-employee-days-only"}'::jsonb
);
