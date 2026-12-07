-- Staff details (first/last name, position, gender, username) and one-time invite links.

alter table public.profiles
  add column if not exists first_name text,
  add column if not exists last_name  text,
  add column if not exists position   text,
  add column if not exists gender     text check (gender in ('female', 'male')),
  add column if not exists username   text,
  add column if not exists email      text;

create unique index if not exists profiles_username_key on public.profiles (lower(username));

-- Fill email for existing accounts
update public.profiles p set email = u.email
from auth.users u where u.id = p.id and p.email is null;

-- New sign-ups: copy email and names (role/approval still never taken from the client)
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  fn text := nullif(trim(new.raw_user_meta_data->>'first_name'), '');
  ln text := nullif(trim(new.raw_user_meta_data->>'last_name'), '');
begin
  insert into public.profiles (id, full_name, first_name, last_name, email, role, approved)
  values (
    new.id,
    coalesce(nullif(trim(concat_ws(' ', fn, ln)), ''), nullif(trim(new.raw_user_meta_data->>'full_name'), ''), new.email),
    fn, ln, new.email,
    case when new.raw_user_meta_data->>'requested_role' = 'doctor'
         then 'doctor'::public.staff_role else 'pharmacist'::public.staff_role end,
    false
  );
  return new;
end $$;

-- Each person can edit their own name / position / gender (not role or approval)
create or replace function public.update_my_profile(p_first text, p_last text, p_position text, p_gender text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if coalesce(trim(p_first), '') = '' or coalesce(trim(p_last), '') = '' then raise exception 'First and last name are required'; end if;
  if p_gender is not null and p_gender not in ('female', 'male') then raise exception 'Invalid gender'; end if;
  update public.profiles
     set first_name = trim(p_first), last_name = trim(p_last),
         full_name = trim(p_first) || ' ' || trim(p_last),
         position = nullif(trim(p_position), ''), gender = p_gender
   where id = auth.uid();
end $$;
revoke execute on function public.update_my_profile(text, text, text, text) from anon, public;
grant execute on function public.update_my_profile(text, text, text, text) to authenticated;

-- One-time invite links
create table if not exists public.invites (
  id          uuid primary key default gen_random_uuid(),
  token       uuid not null unique default gen_random_uuid(),
  role        public.staff_role not null default 'pharmacist',
  note        text,
  created_by  uuid references public.profiles(id) default auth.uid(),
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '7 days',
  used_at     timestamptz,
  used_by     uuid references public.profiles(id),
  revoked_at  timestamptz
);
alter table public.invites enable row level security;
create policy "admin reads invites"   on public.invites for select to authenticated using (public.my_role() = 'admin');
create policy "admin creates invites" on public.invites for insert to authenticated with check (public.my_role() = 'admin');
create policy "admin updates invites" on public.invites for update to authenticated using (public.my_role() = 'admin') with check (public.my_role() = 'admin');
grant select, insert, update on public.invites to authenticated;
grant select, insert, update on public.invites to service_role;
grant select, update on public.profiles to service_role;

-- The sign-up page asks whether a link is still valid (no other invite data is exposed)
create or replace function public.invite_info(p_token uuid)
returns table (valid boolean, role public.staff_role)
language sql stable security definer set search_path = '' as $$
  select (i.used_at is null and i.revoked_at is null and i.expires_at > now()), i.role
  from public.invites i where i.token = p_token;
$$;
revoke execute on function public.invite_info(uuid) from public;
grant execute on function public.invite_info(uuid) to anon, authenticated;

-- Live updates for the users list
alter publication supabase_realtime add table public.profiles, public.invites;
