-- Alarms behave like an alarm: they repeat until someone on the team acknowledges.
create extension if not exists pg_cron;

alter table public.alarms
  add column acknowledged_at   timestamptz,
  add column acknowledged_by   uuid references public.profiles(id),
  add column acknowledged_name text,
  add column push_count        int not null default 0;

-- Any approved staff member acknowledges every open alarm (name/time taken from the account)
create or replace function public.ack_alarms()
returns int language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  if not public.is_staff() then raise exception 'not allowed'; end if;
  update public.alarms
     set acknowledged_at = now(), acknowledged_by = auth.uid(),
         acknowledged_name = (select case when role = 'doctor' then 'Dr. ' || full_name else full_name end
                              from public.profiles where id = auth.uid())
   where acknowledged_at is null and created_at > now() - interval '1 day';
  get diagnostics n = row_count;
  return n;
end $$;
revoke execute on function public.ack_alarms() from public, anon;
grant execute on function public.ack_alarms() to authenticated;

-- Server-only: atomically claim the alarms that need a (re)push now.
--  * first push: right away
--  * repeats: every ~60 s while not acknowledged, at most 5 pushes, within 15 min
create or replace function public.claim_alarm_pushes(p_alarm_id uuid default null)
returns table (id uuid, message text, origin_endpoint text, push_count int)
language sql security definer set search_path = '' as $$
  update public.alarms a
     set pushed_at = now(), push_count = a.push_count + 1
   where a.acknowledged_at is null
     and a.push_count < 5
     and a.created_at > now() - interval '15 minutes'
     and (p_alarm_id is null or a.id = p_alarm_id)
     and (a.pushed_at is null or a.pushed_at < now() - interval '50 seconds')
  returning a.id, a.message, a.origin_endpoint, a.push_count;
$$;
revoke execute on function public.claim_alarm_pushes(uuid) from public, anon, authenticated;
grant execute on function public.claim_alarm_pushes(uuid) to service_role;

-- Every minute: ask send-push to repeat unacknowledged alarms
select cron.schedule('nicu-alarm-repeat', '* * * * *', $cron$
  select net.http_post(
    url := 'https://qcfdmilwtuwqaqdnjwne.supabase.co/functions/v1/send-push',
    body := '{"action":"repeat"}'::jsonb,
    headers := '{"Content-Type":"application/json"}'::jsonb,
    timeout_milliseconds := 20000)
  where exists (select 1 from public.alarms
                where acknowledged_at is null and push_count between 1 and 4
                  and created_at > now() - interval '15 minutes');
$cron$);
