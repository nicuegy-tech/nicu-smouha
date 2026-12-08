-- Admins also see only the departments they have access to (granted in Users)
create or replace function public.can_see_dept(d text) returns boolean
language sql stable security definer set search_path to '' as $$
  select d = any(public.my_departments());
$$;
