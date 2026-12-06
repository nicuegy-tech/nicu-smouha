-- Explicit Data API grants (RLS still decides which rows). No DELETE/TRUNCATE for app users; anon gets nothing.
revoke all on all tables in schema public from anon;
revoke truncate, references, trigger on all tables in schema public from authenticated;

grant select, update on public.profiles to authenticated;
grant select, insert, update on public.patients, public.med_orders, public.daily_files to authenticated;
grant select, insert on public.feeding_orders, public.tpn_orders, public.alarms to authenticated;
grant select on public.audit_log to authenticated;
grant usage on type public.staff_role to authenticated;
