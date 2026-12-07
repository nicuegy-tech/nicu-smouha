-- Acknowledge one alert at a time
create or replace function public.ack_alarm(p_id uuid)
returns integer language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  update public.alarms
     set acknowledged_at = now(), acknowledged_by = auth.uid(),
         acknowledged_name = (select case when role = 'doctor' then 'Dr. ' || full_name else full_name end
                              from public.profiles where id = auth.uid())
   where id = p_id and acknowledged_at is null;
  get diagnostics n = row_count;
  return n;
end $$;
revoke execute on function public.ack_alarm(uuid) from anon, public;
grant  execute on function public.ack_alarm(uuid) to authenticated;

-- Doctor approval for feeding and TPN orders (same rule as medication orders)
alter table public.feeding_orders
  add column if not exists accepted_by_doctor boolean not null default false,
  add column if not exists accepted_by uuid,
  add column if not exists accepted_by_name text,
  add column if not exists accepted_at timestamptz;
alter table public.tpn_orders
  add column if not exists accepted_by_doctor boolean not null default false,
  add column if not exists accepted_by uuid,
  add column if not exists accepted_by_name text,
  add column if not exists accepted_at timestamptz;

-- Orders saved before this change count as accepted
update public.feeding_orders set accepted_by_doctor = true, accepted_at = coalesce(accepted_at, created_at) where not accepted_by_doctor;
update public.tpn_orders     set accepted_by_doctor = true, accepted_at = coalesce(accepted_at, created_at) where not accepted_by_doctor;

create or replace function public.order_accept_stamp()
returns trigger language plpgsql security definer set search_path = '' as $$
declare nm text := (select full_name from public.profiles where id = auth.uid());
begin
  if public.my_role()::text = 'doctor' then
    new.accepted_by_doctor := true; new.accepted_by := auth.uid(); new.accepted_by_name := nm; new.accepted_at := now();
  else
    new.accepted_by_doctor := false; new.accepted_by := null; new.accepted_by_name := null; new.accepted_at := null;
  end if;
  return new;
end $$;
drop trigger if exists feeding_accept_stamp on public.feeding_orders;
create trigger feeding_accept_stamp before insert on public.feeding_orders for each row execute function public.order_accept_stamp();
drop trigger if exists tpn_accept_stamp on public.tpn_orders;
create trigger tpn_accept_stamp before insert on public.tpn_orders for each row execute function public.order_accept_stamp();

create or replace function public.accept_order(p_kind text, p_id uuid)
returns integer language plpgsql security definer set search_path = '' as $$
declare n int; nm text := (select full_name from public.profiles where id = auth.uid());
begin
  if not public.is_staff() or public.my_role()::text <> 'doctor' then raise exception 'Only a doctor can accept an order'; end if;
  if p_kind = 'feeding' then
    update public.feeding_orders set accepted_by_doctor = true, accepted_by = auth.uid(), accepted_by_name = nm, accepted_at = now()
     where id = p_id and not accepted_by_doctor;
  elsif p_kind = 'tpn' then
    update public.tpn_orders set accepted_by_doctor = true, accepted_by = auth.uid(), accepted_by_name = nm, accepted_at = now()
     where id = p_id and not accepted_by_doctor;
  else
    raise exception 'unknown order kind';
  end if;
  get diagnostics n = row_count;
  return n;
end $$;
revoke execute on function public.accept_order(text, uuid) from anon, public;
grant  execute on function public.accept_order(text, uuid) to authenticated;
