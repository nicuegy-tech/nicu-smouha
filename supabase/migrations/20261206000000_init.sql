-- NICU Clinical Workflow — Supabase schema
-- Smouha University Hospital
-- Run once in the Supabase SQL editor (or as a migration).

-- ============ ROLES & PROFILES ============
create type public.staff_role as enum ('doctor', 'pharmacist', 'admin');

create table public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  full_name   text not null,
  role        public.staff_role not null default 'pharmacist',
  approved    boolean not null default false,   -- an admin must approve each new account
  created_at  timestamptz not null default now()
);

-- Create a profile automatically on sign-up (role/approval are NOT taken from the client)
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (id, full_name, role, approved)
  values (
    new.id,
    coalesce(nullif(trim(new.raw_user_meta_data->>'full_name'), ''), new.email),
    case when new.raw_user_meta_data->>'requested_role' = 'doctor'
         then 'doctor'::public.staff_role else 'pharmacist'::public.staff_role end,
    false
  );
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Helper functions used by RLS (security definer so they can read profiles)
create or replace function public.is_staff()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles
                 where id = (select auth.uid()) and approved);
$$;

create or replace function public.my_role()
returns public.staff_role language sql stable security definer set search_path = '' as $$
  select role from public.profiles where id = (select auth.uid()) and approved;
$$;

-- ============ CLINICAL TABLES ============
create table public.patients (
  id            uuid primary key default gen_random_uuid(),
  file_number   text not null unique,              -- MRN
  name          text not null,
  weight        numeric(6,3) not null check (weight > 0 and weight < 10),
  ga            text,
  dob           date,
  diagnosis     text,
  maternal_data text,
  adm_date      date not null default current_date,
  status        text not null default 'active' check (status in ('active','discharged','died')),
  archive_date  date,
  created_by    uuid references public.profiles(id) default auth.uid(),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table public.med_orders (
  id                 uuid primary key default gen_random_uuid(),
  patient_id         uuid not null references public.patients(id) on delete restrict,
  name               text not null,
  dose_kg            numeric not null check (dose_kg > 0),
  unit               text not null,
  total_dose         text not null,
  route              text not null,
  freq               text not null,
  notes              text,
  status             text not null default 'active' check (status in ('active','stopped')),
  accepted_by_doctor boolean not null default false,
  accepted_by        uuid references public.profiles(id),
  accepted_by_name   text,
  accepted_at        timestamptz,
  ordered_by         uuid references public.profiles(id) default auth.uid(),
  ordered_by_name    text,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);
create index on public.med_orders (patient_id);

create table public.feeding_orders (
  id          uuid primary key default gen_random_uuid(),
  patient_id  uuid not null references public.patients(id) on delete restrict,
  type        text not null,
  vol         numeric,
  freq_label  text,
  route       text,
  notes       text,
  daily_vol   numeric,
  ml_kg_day   numeric,
  kcal_kg_day numeric,
  by_name     text,
  created_by  uuid references public.profiles(id) default auth.uid(),
  created_at  timestamptz not null default now()
);
create index on public.feeding_orders (patient_id);

create table public.tpn_orders (
  id          uuid primary key default gen_random_uuid(),
  patient_id  uuid not null references public.patients(id) on delete restrict,
  line        text not null,
  total_vol   numeric,
  rate_hr     numeric,
  gir         numeric,
  osmolarity  numeric,
  mix_str     text,
  calc        jsonb not null,           -- full calculator output (AA, Na, K, Ca, Ph, glucose rows …)
  by_name     text,
  created_by  uuid references public.profiles(id) default auth.uid(),
  created_at  timestamptz not null default now()
);
create index on public.tpn_orders (patient_id);

create table public.alarms (
  id          uuid primary key default gen_random_uuid(),
  patient_id  uuid references public.patients(id) on delete set null,
  message     text not null,
  by_name     text,
  created_by  uuid references public.profiles(id) default auth.uid(),
  created_at  timestamptz not null default now()
);
create index on public.alarms (created_at desc);

create table public.daily_files (
  file_date          date primary key,
  active_files_count int not null,
  snapshot           jsonb not null,
  saved_by_name      text,
  saved_by           uuid references public.profiles(id) default auth.uid(),
  saved_at           timestamptz not null default now()
);

-- ============ AUDIT LOG (who changed what, before/after) ============
create table public.audit_log (
  id          bigint generated always as identity primary key,
  table_name  text not null,
  row_id      text,
  action      text not null,
  old_data    jsonb,
  new_data    jsonb,
  changed_by  uuid default auth.uid(),
  changed_at  timestamptz not null default now()
);

create or replace function public.audit_trigger()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.audit_log (table_name, row_id, action, old_data, new_data, changed_by)
  values (
    tg_table_name,
    coalesce((case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end)->>'id',
             (case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end)->>'file_date'),
    tg_op,
    case when tg_op in ('UPDATE','DELETE') then to_jsonb(old) end,
    case when tg_op in ('INSERT','UPDATE') then to_jsonb(new) end,
    auth.uid()
  );
  return coalesce(new, old);
end $$;

create or replace function public.touch_updated_at()
returns trigger language plpgsql set search_path = '' as $$
begin new.updated_at = now(); return new; end $$;

create trigger patients_touch before update on public.patients
  for each row execute function public.touch_updated_at();
create trigger med_orders_touch before update on public.med_orders
  for each row execute function public.touch_updated_at();

create trigger patients_audit after insert or update or delete on public.patients
  for each row execute function public.audit_trigger();
create trigger med_orders_audit after insert or update or delete on public.med_orders
  for each row execute function public.audit_trigger();
create trigger feeding_audit after insert or update or delete on public.feeding_orders
  for each row execute function public.audit_trigger();
create trigger tpn_audit after insert or update or delete on public.tpn_orders
  for each row execute function public.audit_trigger();
create trigger daily_files_audit after insert or update or delete on public.daily_files
  for each row execute function public.audit_trigger();

-- ============ MEDICATION SAFETY RULES (enforced on the server) ============
-- 1) Only an approved DOCTOR can accept an order; the name/time come from the account.
-- 2) Any change to dose, route or frequency by a non-doctor resets acceptance to pending.
-- 3) The ordering user is always the logged-in account.
create or replace function public.med_orders_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  r public.staff_role := public.my_role();
  nm text := (select full_name from public.profiles where id = auth.uid());
begin
  if tg_op = 'INSERT' then
    new.ordered_by := auth.uid();
    new.ordered_by_name := case when r = 'doctor' then 'Dr. ' || nm else nm || ' (Pharmacist)' end;
    if r = 'doctor' then
      new.accepted_by_doctor := true; new.accepted_by := auth.uid();
      new.accepted_by_name := nm; new.accepted_at := now();
    else
      new.accepted_by_doctor := false; new.accepted_by := null;
      new.accepted_by_name := null; new.accepted_at := null;
    end if;
    return new;
  end if;

  -- UPDATE
  new.ordered_by := old.ordered_by;          -- immutable
  new.created_at := old.created_at;
  if new.patient_id <> old.patient_id then
    raise exception 'Cannot move an order to another patient';
  end if;

  if r is distinct from 'doctor' and (new.accepted_by_doctor and not old.accepted_by_doctor) then
    raise exception 'Only a doctor can accept a medication order';
  end if;

  if (new.dose_kg, new.unit, new.route, new.freq, new.name, new.total_dose)
     is distinct from (old.dose_kg, old.unit, old.route, old.freq, old.name, old.total_dose) then
    new.ordered_by_name := case when r = 'doctor' then 'Dr. ' || nm else nm || ' (Pharmacist)' end;
    if r is distinct from 'doctor' then
      new.accepted_by_doctor := false;   -- any change by a non-doctor needs doctor re-acceptance
    end if;
  end if;

  if new.accepted_by_doctor and (not old.accepted_by_doctor or new.accepted_by is distinct from old.accepted_by
                                 or (new.dose_kg, new.unit, new.route, new.freq, new.name, new.total_dose)
                                    is distinct from (old.dose_kg, old.unit, old.route, old.freq, old.name, old.total_dose)) then
    new.accepted_by := auth.uid(); new.accepted_by_name := nm; new.accepted_at := now();
  elsif not new.accepted_by_doctor then
    new.accepted_by := null; new.accepted_by_name := null; new.accepted_at := null;
  else
    new.accepted_by := old.accepted_by; new.accepted_by_name := old.accepted_by_name; new.accepted_at := old.accepted_at;
  end if;
  return new;
end $$;

create trigger med_orders_guard before insert or update on public.med_orders
  for each row execute function public.med_orders_guard();

-- Stamp by_name from the account (never trusted from the client)
create or replace function public.stamp_by_name()
returns trigger language plpgsql security definer set search_path = '' as $$
declare r public.staff_role := public.my_role();
        nm text := (select full_name from public.profiles where id = auth.uid());
begin
  new.created_by := auth.uid();
  new.by_name := case when r = 'doctor' then 'Dr. ' || nm else nm end;
  return new;
end $$;
create trigger feeding_stamp before insert on public.feeding_orders for each row execute function public.stamp_by_name();
create trigger tpn_stamp     before insert on public.tpn_orders     for each row execute function public.stamp_by_name();
create trigger alarms_stamp  before insert on public.alarms         for each row execute function public.stamp_by_name();

-- ============ ROW LEVEL SECURITY ============
alter table public.profiles       enable row level security;
alter table public.patients       enable row level security;
alter table public.med_orders     enable row level security;
alter table public.feeding_orders enable row level security;
alter table public.tpn_orders     enable row level security;
alter table public.alarms         enable row level security;
alter table public.daily_files    enable row level security;
alter table public.audit_log      enable row level security;

-- Profiles: each user sees their own; approved staff see the team list. Only admins change roles/approval.
create policy "own profile" on public.profiles for select to authenticated
  using (id = (select auth.uid()) or public.is_staff());
create policy "admin manages profiles" on public.profiles for update to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');

-- Clinical data: approved staff only. No DELETE policy at all => nobody can delete from the app.
create policy "staff read"   on public.patients for select to authenticated using (public.is_staff());
create policy "staff insert" on public.patients for insert to authenticated with check (public.is_staff());
create policy "staff update" on public.patients for update to authenticated using (public.is_staff()) with check (public.is_staff());

create policy "staff read"   on public.med_orders for select to authenticated using (public.is_staff());
create policy "staff insert" on public.med_orders for insert to authenticated with check (public.is_staff());
create policy "staff update" on public.med_orders for update to authenticated using (public.is_staff()) with check (public.is_staff());

create policy "staff read"   on public.feeding_orders for select to authenticated using (public.is_staff());
create policy "staff insert" on public.feeding_orders for insert to authenticated with check (public.is_staff());

create policy "staff read"   on public.tpn_orders for select to authenticated using (public.is_staff());
create policy "staff insert" on public.tpn_orders for insert to authenticated with check (public.is_staff());

create policy "staff read"   on public.alarms for select to authenticated using (public.is_staff());
create policy "staff insert" on public.alarms for insert to authenticated with check (public.is_staff());

create policy "staff read"   on public.daily_files for select to authenticated using (public.is_staff());
create policy "staff insert" on public.daily_files for insert to authenticated with check (public.is_staff());
create policy "staff update" on public.daily_files for update to authenticated using (public.is_staff()) with check (public.is_staff());

-- Audit log: readable by admins only, written only by triggers.
create policy "admin reads audit" on public.audit_log for select to authenticated
  using (public.my_role() = 'admin');

-- Lock down function execution from anonymous users
revoke execute on function public.is_staff(), public.my_role() from anon, public;
grant  execute on function public.is_staff(), public.my_role() to authenticated;

-- Trigger-only functions must not be callable through the API
revoke execute on function public.handle_new_user(), public.audit_trigger(), public.med_orders_guard(),
  public.stamp_by_name(), public.touch_updated_at() from anon, authenticated, public;

-- ============ REALTIME (replaces the public MQTT broker) ============
alter publication supabase_realtime add table
  public.patients, public.med_orders, public.feeding_orders,
  public.tpn_orders, public.alarms, public.daily_files;
