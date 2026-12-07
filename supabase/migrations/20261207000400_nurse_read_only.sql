-- Nurse role: can see everything, cannot write clinical data.
alter type public.staff_role add value if not exists 'nurse';

create or replace function public.can_write()
returns boolean language sql stable security definer set search_path = '' as $$
  select public.is_staff() and coalesce(public.my_role()::text, '') <> 'nurse';
$$;
revoke execute on function public.can_write() from anon, public;
grant  execute on function public.can_write() to authenticated;

alter policy "staff insert" on public.alarms          with check (public.can_write());
alter policy "staff insert" on public.daily_files     with check (public.can_write() and public.has_page('files'));
alter policy "staff update" on public.daily_files     using (public.can_write() and public.has_page('files')) with check (public.can_write() and public.has_page('files'));
alter policy "staff insert" on public.feeding_orders  with check (public.can_write() and public.has_page('feeding'));
alter policy "staff insert" on public.med_orders      with check (public.can_write() and public.has_page('meds'));
alter policy "staff update" on public.med_orders      using (public.can_write() and public.has_page('meds')) with check (public.can_write() and public.has_page('meds'));
alter policy "staff insert" on public.patients        with check (public.can_write());
alter policy "staff update" on public.patients        using (public.can_write()) with check (public.can_write());
alter policy "staff insert" on public.tpn_orders      with check (public.can_write() and public.has_page('tpn'));
alter policy "staff write handover" on public.handover_notes with check (public.can_write());
