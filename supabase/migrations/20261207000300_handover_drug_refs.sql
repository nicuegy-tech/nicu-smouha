-- Handover notes between shifts, and the unit's own drug reference list.
-- New tables only; nothing existing is changed.

create table if not exists public.handover_notes (
  id          uuid primary key default gen_random_uuid(),
  patient_id  uuid references public.patients(id),
  shift       text not null check (shift in ('morning', 'evening', 'night')),
  note        text not null check (char_length(note) between 1 and 4000),
  important   boolean not null default false,
  created_by  uuid references public.profiles(id) default auth.uid(),
  by_name     text,
  created_at  timestamptz not null default now()
);
create index if not exists handover_notes_created_idx on public.handover_notes (created_at desc);

create or replace trigger handover_stamp before insert on public.handover_notes
  for each row execute function public.stamp_by_name();
create or replace trigger handover_audit after insert or update or delete on public.handover_notes
  for each row execute function public.audit_trigger();

alter table public.handover_notes enable row level security;
create policy "staff read handover"  on public.handover_notes for select to authenticated using (public.is_staff());
create policy "staff write handover" on public.handover_notes for insert to authenticated with check (public.is_staff());
grant select, insert on public.handover_notes to authenticated;
grant select on public.handover_notes to service_role;

create table if not exists public.drug_refs (
  id              uuid primary key default gen_random_uuid(),
  name            text not null check (char_length(name) between 1 and 120),
  dose_kg         numeric,
  unit            text,
  route           text,
  freq            text,
  notes           text check (notes is null or char_length(notes) <= 2000),
  active          boolean not null default true,
  updated_by      uuid references public.profiles(id) default auth.uid(),
  updated_by_name text,
  updated_at      timestamptz not null default now(),
  created_at      timestamptz not null default now()
);

create or replace function public.drug_refs_stamp()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  new.updated_by := auth.uid();
  new.updated_by_name := (select full_name from public.profiles where id = auth.uid());
  new.updated_at := now();
  if tg_op = 'UPDATE' then new.created_at := old.created_at; end if;
  return new;
end $$;
revoke execute on function public.drug_refs_stamp() from anon, authenticated, public;
create or replace trigger drug_refs_stamp before insert or update on public.drug_refs
  for each row execute function public.drug_refs_stamp();
create or replace trigger drug_refs_audit after insert or update or delete on public.drug_refs
  for each row execute function public.audit_trigger();

alter table public.drug_refs enable row level security;
create policy "staff read drugs" on public.drug_refs for select to authenticated using (public.is_staff());
create policy "pharmacist or admin adds drugs" on public.drug_refs for insert to authenticated
  with check (public.is_staff() and (public.is_admin() or public.my_role() = 'pharmacist'));
create policy "pharmacist or admin edits drugs" on public.drug_refs for update to authenticated
  using (public.is_staff() and (public.is_admin() or public.my_role() = 'pharmacist'))
  with check (public.is_staff() and (public.is_admin() or public.my_role() = 'pharmacist'));
grant select, insert, update on public.drug_refs to authenticated;
grant select on public.drug_refs to service_role;

-- Start the list with the presets the order form already uses
insert into public.drug_refs (name, dose_kg, unit, route, freq, notes)
select * from (values
  ('Unasyn', 75, 'mg/kg', 'IV', 'q12h', null),
  ('Meropenem', 20, 'mg/kg', 'IV', 'q8h', null),
  ('Ampicillin', 50, 'mg/kg', 'IV', 'q12h', null),
  ('Gentamicin', 4, 'mg/kg', 'IV', 'q24h', null),
  ('Caffeine Citrate', 5, 'mg/kg', 'IV/PO', 'q24h', null),
  ('Vancomycin', 15, 'mg/kg', 'IV', 'q12h', null),
  ('Furosemide', 1, 'mg/kg', 'IV', 'q12h', null)
) v(name, dose_kg, unit, route, freq, notes)
where not exists (select 1 from public.drug_refs);

alter publication supabase_realtime add table public.handover_notes, public.drug_refs;
