-- Separate "admin or user" (access level) from the title (doctor / clinical pharmacist).
-- Adds per-user page access, soft removal of users, and a staff-readable activity feed.

-- 1) Access level, page access, removal
alter table public.profiles
  add column if not exists is_admin   boolean not null default false,
  add column if not exists pages      text[],          -- null = default pages for a user
  add column if not exists removed_at timestamptz;

alter table public.invites
  add column if not exists is_admin boolean not null default false;

-- Old "admin" role becomes admin access; title defaults to pharmacist until an admin sets it
update public.profiles set is_admin = true where role = 'admin';
update public.profiles set role = 'pharmacist' where role = 'admin';
update public.invites  set is_admin = true, role = 'pharmacist' where role = 'admin';

alter table public.profiles add constraint profiles_title_check check (role in ('doctor', 'pharmacist'));
alter table public.invites add constraint invites_title_check check (role in ('doctor', 'pharmacist'));

alter table public.profiles add constraint profiles_pages_check check (
  pages is null or pages <@ array['dashboard','alerts','meds','feeding','tpn','files']::text[]);

-- 2) Helpers
create or replace function public.is_staff()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles
                 where id = (select auth.uid()) and approved and removed_at is null);
$$;

create or replace function public.my_role()
returns public.staff_role language sql stable security definer set search_path = '' as $$
  select role from public.profiles where id = (select auth.uid()) and approved and removed_at is null;
$$;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles
                 where id = (select auth.uid()) and approved and removed_at is null and is_admin);
$$;

-- Admins see every page. Users see the default pages unless an admin set their list.
create or replace function public.has_page(p text)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((
    select case when pr.is_admin then true
                when pr.pages is null then p <> 'dashboard'
                else p = any(pr.pages) end
      from public.profiles pr
     where pr.id = (select auth.uid()) and pr.approved and pr.removed_at is null), false);
$$;

revoke execute on function public.is_admin(), public.has_page(text) from anon, public;
grant  execute on function public.is_admin(), public.has_page(text) to authenticated;

-- 3) Admin policies use the access flag
alter policy "admin manages profiles" on public.profiles
  using (public.is_admin()) with check (public.is_admin());

alter policy "admin reads invites"   on public.invites using (public.is_admin());
alter policy "admin creates invites" on public.invites with check (public.is_admin());
alter policy "admin updates invites" on public.invites using (public.is_admin()) with check (public.is_admin());

-- An admin cannot lock themselves out; full_name follows first/last name
create or replace function public.profiles_guard()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.id = auth.uid() and (not new.is_admin or not new.approved or new.removed_at is not null)
     and old.is_admin then
    raise exception 'You cannot remove your own admin access';
  end if;
  if coalesce(trim(new.first_name), '') <> '' and coalesce(trim(new.last_name), '') <> '' then
    new.full_name := trim(new.first_name) || ' ' || trim(new.last_name);
  end if;
  return new;
end $$;
create or replace trigger profiles_guard before update on public.profiles
  for each row execute function public.profiles_guard();
revoke execute on function public.profiles_guard() from anon, authenticated, public;

-- 4) Writing orders needs access to that page
alter policy "staff insert" on public.med_orders with check (public.is_staff() and public.has_page('meds'));
alter policy "staff update" on public.med_orders using (public.is_staff() and public.has_page('meds')) with check (public.is_staff() and public.has_page('meds'));
alter policy "staff insert" on public.feeding_orders with check (public.is_staff() and public.has_page('feeding'));
alter policy "staff insert" on public.tpn_orders with check (public.is_staff() and public.has_page('tpn'));
alter policy "staff insert" on public.daily_files with check (public.is_staff() and public.has_page('files'));
alter policy "staff update" on public.daily_files using (public.is_staff() and public.has_page('files')) with check (public.is_staff() and public.has_page('files'));

-- 5) Audit log stays admin-only
alter policy "admin reads audit" on public.audit_log using (public.is_admin());

-- 6) Whether an invite link gives admin access (invite_info keeps its shape)
create or replace function public.invite_access(p_token uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((select i.is_admin from public.invites i where i.token = p_token), false);
$$;
revoke execute on function public.invite_access(uuid) from public;
grant execute on function public.invite_access(uuid) to anon, authenticated;

grant select, update on public.profiles to service_role;
grant select, update on public.invites to service_role;
