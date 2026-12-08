-- Department admin page, access requests (permanent or temporary), patient transfers,
-- and per-department settings (color, calculators, handover template, drug list).

-- 1. Department settings
alter table public.departments
  add column color text not null default '#2e8b7a',
  add column calcs text[],              -- null = every calculator
  add column handover_template text,
  add column active boolean not null default true;
update public.departments set color = case id
  when 'nicu' then '#2e8b7a' when 'picu' then '#1e88f2' when 'leukemia' then '#a855f7'
  when 'surgery' then '#f0457a' when 'nephrology' then '#f59e0b' when 'palliative' then '#64748b' else color end;
create policy "admin adds departments" on public.departments for insert with check (public.is_admin());
create policy "admin edits departments" on public.departments for update using (public.is_admin()) with check (public.is_admin());
grant insert, update on public.departments to authenticated;

-- Drugs can be limited to some departments (null = all)
alter table public.drug_refs add column departments text[];

-- 2. Temporary / granted access on top of profiles.departments
create table public.dept_grants (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  department text not null references public.departments(id),
  expires_at timestamptz not null,
  granted_by uuid,
  created_at timestamptz not null default now()
);
create index on public.dept_grants (user_id);
alter table public.dept_grants enable row level security;
create policy "own or admin read grants" on public.dept_grants for select using (user_id = (select auth.uid()) or public.is_admin());
create policy "admin deletes grants" on public.dept_grants for delete using (public.is_admin());
grant select, delete on public.dept_grants to authenticated;

create or replace function public.my_departments() returns text[]
language sql stable security definer set search_path to '' as $$
  select coalesce((select pr.departments from public.profiles pr
                   where pr.id = (select auth.uid()) and pr.approved and pr.removed_at is null), '{}')
      || coalesce((select array_agg(g.department) from public.dept_grants g
                   where g.user_id = (select auth.uid()) and g.expires_at > now()
                     and exists (select 1 from public.profiles pr where pr.id = g.user_id and pr.approved and pr.removed_at is null)), '{}');
$$;

-- 3. Access requests
create table public.access_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  user_name text,
  department text not null references public.departments(id),
  reason text,
  hours int,                              -- null = permanent, else temporary access
  status text not null default 'pending' check (status in ('pending', 'approved', 'denied')),
  decided_by uuid,
  decided_by_name text,
  decided_at timestamptz,
  created_at timestamptz not null default now()
);
create index on public.access_requests (status);
alter table public.access_requests enable row level security;
create policy "staff asks" on public.access_requests for insert
  with check (public.is_staff() and user_id = (select auth.uid()) and status = 'pending' and (hours is null or hours between 1 and 168));
create policy "own or admin read requests" on public.access_requests for select using (user_id = (select auth.uid()) or public.is_admin());
grant select, insert on public.access_requests to authenticated;

create or replace function public.stamp_request() returns trigger
language plpgsql security definer set search_path to '' as $$
begin
  new.user_name := (select full_name from public.profiles where id = new.user_id);
  return new;
end $$;
create trigger access_requests_stamp before insert on public.access_requests for each row execute function public.stamp_request();

create or replace function public.decide_access(p_id uuid, p_approve boolean) returns void
language plpgsql security definer set search_path to '' as $$
declare r public.access_requests;
begin
  if not public.is_admin() then raise exception 'Only an admin can decide'; end if;
  select * into r from public.access_requests where id = p_id and status = 'pending' for update;
  if not found then raise exception 'This request was already handled'; end if;
  update public.access_requests
     set status = case when p_approve then 'approved' else 'denied' end,
         decided_by = auth.uid(), decided_by_name = (select full_name from public.profiles where id = auth.uid()), decided_at = now()
   where id = p_id;
  if p_approve then
    if r.hours is null then
      update public.profiles set departments = array_append(departments, r.department)
       where id = r.user_id and not (r.department = any(departments));
    else
      insert into public.dept_grants (user_id, department, expires_at, granted_by)
      values (r.user_id, r.department, now() + make_interval(hours => r.hours), auth.uid());
    end if;
  end if;
end $$;
revoke execute on function public.decide_access(uuid, boolean) from public, anon;
grant execute on function public.decide_access(uuid, boolean) to authenticated;

-- 4. Transfers between departments
create table public.transfers (
  id uuid primary key default gen_random_uuid(),
  patient_id uuid not null references public.patients(id) on delete cascade,
  patient_name text, file_number text,
  from_dept text not null references public.departments(id),
  to_dept text not null references public.departments(id),
  note text,
  by uuid, by_name text,
  created_at timestamptz not null default now()
);
create index on public.transfers (from_dept);
create index on public.transfers (to_dept);
alter table public.transfers enable row level security;
create policy "staff read transfers" on public.transfers for select
  using (public.is_staff() and (public.can_see_dept(from_dept) or public.can_see_dept(to_dept)));
grant select on public.transfers to authenticated;

-- Any staff who can write in the patient's department may send the patient to another department
create or replace function public.transfer_patient(p_id uuid, p_to text, p_note text default null) returns void
language plpgsql security definer set search_path to '' as $$
declare p public.patients;
begin
  select * into p from public.patients where id = p_id for update;
  if not found then raise exception 'Patient not found'; end if;
  if not (public.can_write() and public.can_see_dept(p.department)) then raise exception 'Not allowed'; end if;
  if not exists (select 1 from public.departments where id = p_to and active) then raise exception 'Unknown department'; end if;
  if p_to = p.department then return; end if;
  insert into public.transfers (patient_id, patient_name, file_number, from_dept, to_dept, note, by, by_name)
  values (p.id, p.name, p.file_number, p.department, p_to, nullif(trim(p_note), ''), auth.uid(),
          (select full_name from public.profiles where id = auth.uid()));
  update public.patients set department = p_to where id = p_id;
  -- open alarms of this patient move with them
  update public.alarms set department = p_to where patient_id = p_id and acknowledged_at is null;
end $$;
revoke execute on function public.transfer_patient(uuid, text, text) from public, anon;
grant execute on function public.transfer_patient(uuid, text, text) to authenticated;

-- 5. Admin overview: counts for every department (no patient details)
create or replace function public.dept_stats() returns table(department text, patients int, staff int, pending int, alarms int)
language sql stable security definer set search_path to '' as $$
  select d.id,
    (select count(*)::int from public.patients p where p.department = d.id and p.status = 'active'),
    (select count(*)::int from public.profiles pr where pr.approved and pr.removed_at is null and d.id = any(pr.departments)),
    (select count(*)::int from public.med_orders m join public.patients p on p.id = m.patient_id
       where p.department = d.id and p.status = 'active' and m.status = 'active' and not m.accepted_by_doctor),
    (select count(*)::int from public.alarms a where a.department = d.id and a.acknowledged_at is null and a.created_at > now() - interval '12 hours')
  from public.departments d
  where public.is_admin();
$$;
revoke execute on function public.dept_stats() from public, anon;
grant execute on function public.dept_stats() to authenticated;
revoke execute on function public.stamp_request() from public, anon, authenticated;
