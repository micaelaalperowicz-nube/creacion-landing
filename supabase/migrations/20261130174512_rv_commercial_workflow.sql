-- BASELINE: copia literal de la migración ya aplicada (version 20261130174512). NO volver a ejecutar.
create function rv_private.is_sales() returns boolean language sql stable security definer set search_path='' as $$ select exists(select 1 from public.team_members where user_id=(select auth.uid()) and active and role in ('admin','sales')) $$;
grant usage on schema rv_private to authenticated;
revoke all on function rv_private.is_sales() from public,anon;
grant execute on function rv_private.is_sales() to authenticated;
create policy rv_team_directory on public.team_members for select to authenticated using (active and rv_private.is_sales());
grant update(assigned_to) on public.leads to authenticated;
drop policy rv_team_update on public.leads;
create policy rv_team_update on public.leads for update to authenticated using (rv_private.is_sales()) with check (rv_private.is_sales() and (assigned_to is null or exists(select 1 from public.team_members m where m.id=assigned_to and m.active and m.role in ('admin','sales'))));
grant insert(lead_id,assigned_to,notes,due_at),update(completed_at) on public.followups to authenticated;
create policy rv_followup_insert on public.followups for insert to authenticated with check (rv_private.is_sales() and exists(select 1 from public.leads l where l.id=lead_id) and (assigned_to is null or exists(select 1 from public.team_members m where m.id=assigned_to and m.active and m.role in ('admin','sales'))));
create policy rv_followup_update on public.followups for update to authenticated using (rv_private.is_sales()) with check (rv_private.is_sales());
alter table public.followups add constraint rv_followup_notes_limit check (char_length(notes)<=4000);
