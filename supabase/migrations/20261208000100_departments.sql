-- Hospital departments: each patient belongs to one department, each staff member to one or more.
-- Staff see and write only their departments' patients, orders, alarms and handover notes.
-- Admins see every department. Alarms ring (push) only for staff of the alarm's department.

create table public.departments (
  id text primary key,
  name text not null,
  sort int not null default 0
);
alter table public.departments enable row level security;
create policy "staff read departments" on public.departments for select using (public.is_staff());
grant select on public.departments to authenticated;
insert into public.departments (id, name, sort) values
  ('nicu', 'NICU', 1), ('picu', 'PICU', 2), ('leukemia', 'Leukemia', 3),
  ('surgery', 'Surgery', 4), ('nephrology', 'Nephrology', 5), ('palliative', 'Palliative care', 6);

alter table public.patients add column department text not null default 'nicu' references public.departments(id);
alter table public.alarms add column department text references public.departments(id);
alter table public.handover_notes add column department text references public.departments(id);
update public.alarms set department = 'nicu' where department is null;
update public.handover_notes set department = 'nicu' where department is null;
alter table public.profiles add column departments text[] not null default '{nicu}';
alter table public.invites add column departments text[] not null default '{nicu}';
create index on public.patients (department);
create index on public.alarms (department);
create index on public.handover_notes (department);

create or replace function public.my_departments() returns text[]
language sql stable security definer set search_path to '' as $$
  select coalesce((select departments from public.profiles
                   where id = (select auth.uid()) and approved and removed_at is null), '{}');
$$;
create or replace function public.can_see_dept(d text) returns boolean
language sql stable security definer set search_path to '' as $$
  select public.is_admin() or d = any(public.my_departments());
$$;
create or replace function public.patient_dept(p uuid) returns text
language sql stable security definer set search_path to '' as $$
  select department from public.patients where id = p;
$$;

-- Alarms and handover notes take the patient's department; general ones keep the department sent
create or replace function public.fill_department() returns trigger
language plpgsql security definer set search_path to '' as $$
begin
  if new.patient_id is not null then
    new.department := coalesce(public.patient_dept(new.patient_id), new.department);
  end if;
  if new.department is null then
    new.department := coalesce((public.my_departments())[1], 'nicu');
  end if;
  return new;
end $$;
create trigger alarms_fill_department before insert on public.alarms for each row execute function public.fill_department();
create trigger handover_fill_department before insert on public.handover_notes for each row execute function public.fill_department();
alter table public.alarms alter column department set not null;
alter table public.handover_notes alter column department set not null;

-- Policies
drop policy "staff read" on public.patients;
drop policy "staff insert" on public.patients;
drop policy "staff update" on public.patients;
create policy "staff read" on public.patients for select using (public.is_staff() and public.can_see_dept(department));
create policy "staff insert" on public.patients for insert with check (public.can_write() and public.can_see_dept(department));
create policy "staff update" on public.patients for update using (public.can_write() and public.can_see_dept(department))
  with check (public.can_write() and public.can_see_dept(department));

drop policy "staff read" on public.med_orders;
drop policy "staff insert" on public.med_orders;
drop policy "staff update" on public.med_orders;
create policy "staff read" on public.med_orders for select using (public.is_staff() and public.can_see_dept(public.patient_dept(patient_id)));
create policy "staff insert" on public.med_orders for insert with check (public.can_write() and public.has_page('meds') and public.can_see_dept(public.patient_dept(patient_id)));
create policy "staff update" on public.med_orders for update using (public.can_write() and public.has_page('meds') and public.can_see_dept(public.patient_dept(patient_id)))
  with check (public.can_write() and public.has_page('meds') and public.can_see_dept(public.patient_dept(patient_id)));

drop policy "staff read" on public.feeding_orders;
drop policy "staff insert" on public.feeding_orders;
create policy "staff read" on public.feeding_orders for select using (public.is_staff() and public.can_see_dept(public.patient_dept(patient_id)));
create policy "staff insert" on public.feeding_orders for insert with check (public.can_write() and public.has_page('feeding') and public.can_see_dept(public.patient_dept(patient_id)));

drop policy "staff read" on public.tpn_orders;
drop policy "staff insert" on public.tpn_orders;
create policy "staff read" on public.tpn_orders for select using (public.is_staff() and public.can_see_dept(public.patient_dept(patient_id)));
create policy "staff insert" on public.tpn_orders for insert with check (public.can_write() and public.has_page('tpn') and public.can_see_dept(public.patient_dept(patient_id)));

drop policy "staff read" on public.alarms;
drop policy "staff insert" on public.alarms;
create policy "staff read" on public.alarms for select using (public.is_staff() and public.can_see_dept(department));
create policy "staff insert" on public.alarms for insert with check (public.can_write() and public.can_see_dept(department));

drop policy "staff read handover" on public.handover_notes;
drop policy "staff write handover" on public.handover_notes;
create policy "staff read handover" on public.handover_notes for select using (public.is_staff() and public.can_see_dept(department));
create policy "staff write handover" on public.handover_notes for insert with check (public.can_write() and public.can_see_dept(department));

-- RPCs only act inside the caller's departments
create or replace function public.ack_alarm(p_id uuid) returns integer
language plpgsql security definer set search_path to '' as $$
declare n int;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  update public.alarms
     set acknowledged_at = now(), acknowledged_by = auth.uid(),
         acknowledged_name = (select case when role = 'doctor' then 'Dr. ' || full_name else full_name end
                              from public.profiles where id = auth.uid())
   where id = p_id and acknowledged_at is null and public.can_see_dept(department);
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.ack_alarms() returns integer
language plpgsql security definer set search_path to '' as $$
declare n int;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  update public.alarms
     set acknowledged_at = now(), acknowledged_by = auth.uid(),
         acknowledged_name = (select case when role = 'doctor' then 'Dr. ' || full_name else full_name end
                              from public.profiles where id = auth.uid())
   where acknowledged_at is null and created_at > now() - interval '1 day' and public.can_see_dept(department);
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.accept_order(p_kind text, p_id uuid) returns integer
language plpgsql security definer set search_path to '' as $$
declare n int; nm text := (select full_name from public.profiles where id = auth.uid());
begin
  if not public.is_staff() or public.my_role()::text <> 'doctor' then raise exception 'Only a doctor can accept an order'; end if;
  if p_kind = 'feeding' then
    update public.feeding_orders set accepted_by_doctor = true, accepted_by = auth.uid(), accepted_by_name = nm, accepted_at = now()
     where id = p_id and not accepted_by_doctor and public.can_see_dept(public.patient_dept(patient_id));
  elsif p_kind = 'tpn' then
    update public.tpn_orders set accepted_by_doctor = true, accepted_by = auth.uid(), accepted_by_name = nm, accepted_at = now()
     where id = p_id and not accepted_by_doctor and public.can_see_dept(public.patient_dept(patient_id));
  else
    raise exception 'unknown order kind';
  end if;
  get diagnostics n = row_count;
  return n;
end $$;

-- Push: return the department so send-push only rings that department's phones
drop function public.claim_alarm_pushes(uuid);
create function public.claim_alarm_pushes(p_alarm_id uuid default null)
returns table(id uuid, message text, origin_endpoint text, push_count integer, department text)
language sql security definer set search_path to '' as $$
  update public.alarms a
     set pushed_at = now(), push_count = a.push_count + 1
   where a.acknowledged_at is null
     and a.push_count < 5
     and a.created_at > now() - interval '15 minutes'
     and (p_alarm_id is null or a.id = p_alarm_id)
     and (a.pushed_at is null or a.pushed_at < now() - interval '50 seconds')
  returning a.id, a.message, a.origin_endpoint, a.push_count, a.department;
$$;
revoke execute on function public.claim_alarm_pushes(uuid) from public, anon, authenticated;
grant execute on function public.claim_alarm_pushes(uuid) to service_role;
revoke execute on function public.fill_department() from public, anon, authenticated;
