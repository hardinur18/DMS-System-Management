-- Lock only the employee row. PostgreSQL cannot apply an unqualified
-- FOR UPDATE to the nullable side introduced by the employment type LEFT JOIN.
create or replace function public.extend_employee_contract(
  target_employee_id uuid,
  new_contract_start_date date,
  new_contract_end_date date,
  extension_notes text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  employee_record record;
  actor_user_id uuid;
  actor_name text;
  extension_id uuid;
begin
  if not public.has_app_permission('employees.manage') then
    raise exception 'Tidak punya akses untuk memperpanjang kontrak karyawan.' using errcode = '42501';
  end if;

  if target_employee_id is null then
    raise exception 'Karyawan wajib dipilih.';
  end if;

  if new_contract_start_date is null or new_contract_end_date is null then
    raise exception 'Tanggal awal dan akhir kontrak wajib diisi.';
  end if;

  if new_contract_start_date > new_contract_end_date then
    raise exception 'Tanggal awal kontrak tidak boleh melewati tanggal akhir kontrak.';
  end if;

  select
    employees.id,
    employees.employee_code,
    employees.full_name,
    employees.contract_start_date,
    employees.contract_end_date,
    employment_types.code as employment_type_code
  into employee_record
  from public.employees
  left join public.employee_employment_types employment_types
    on employment_types.id = employees.employment_type_id
  where employees.id = target_employee_id
  for update of employees;

  if not found then
    raise exception 'Karyawan tidak ditemukan.';
  end if;

  if coalesce(employee_record.employment_type_code, 'EMPSTAT-TETAP') = 'EMPSTAT-TETAP' then
    raise exception 'Karyawan tetap tidak memakai periode kontrak.';
  end if;

  select app_users.id, app_users.full_name
  into actor_user_id, actor_name
  from public.app_users
  where app_users.auth_user_id = auth.uid()
     or app_users.id = auth.uid()
  limit 1;

  update public.employees
  set contract_start_date = new_contract_start_date,
      contract_end_date = new_contract_end_date
  where id = target_employee_id;

  insert into public.employee_contract_extensions (
    employee_id,
    previous_start_date,
    previous_end_date,
    new_start_date,
    new_end_date,
    notes,
    created_by
  )
  values (
    target_employee_id,
    employee_record.contract_start_date,
    employee_record.contract_end_date,
    new_contract_start_date,
    new_contract_end_date,
    nullif(trim(coalesce(extension_notes, '')), ''),
    actor_user_id
  )
  returning id into extension_id;

  insert into public.audit_logs (actor_user_id, actor_name, action, target_table, target_id, status, metadata)
  values (
    actor_user_id,
    coalesce(actor_name, 'System'),
    'Extend employee contract',
    'employees',
    target_employee_id::text,
    'success',
    jsonb_build_object(
      'employee_code', employee_record.employee_code,
      'full_name', employee_record.full_name,
      'previous_start_date', employee_record.contract_start_date,
      'previous_end_date', employee_record.contract_end_date,
      'new_start_date', new_contract_start_date,
      'new_end_date', new_contract_end_date,
      'extension_id', extension_id
    )
  );

  return extension_id;
end;
$$;

revoke all on function public.extend_employee_contract(uuid, date, date, text) from public;
grant execute on function public.extend_employee_contract(uuid, date, date, text) to authenticated;
grant execute on function public.extend_employee_contract(uuid, date, date, text) to service_role;

notify pgrst, 'reload schema';

insert into public.audit_logs (actor_name, action, target_table, target_id, status, metadata)
values (
  'System',
  'Fix employee contract extension row lock',
  'employees',
  '20261202000100',
  'success',
  '{"source":"migration","module":"employees","summary":"scope-contract-extension-row-lock"}'::jsonb
);
