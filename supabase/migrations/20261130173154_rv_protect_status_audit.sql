-- BASELINE: copia literal de la migración ya aplicada (version 20261130173154). NO volver a ejecutar.
create schema if not exists rv_private; revoke all on schema rv_private from public,anon,authenticated;
create function rv_private.track_status() returns trigger language plpgsql security definer set search_path='' as $$ declare actor uuid; begin select id into actor from public.team_members where user_id=(select auth.uid()) and active; if tg_op='INSERT' then insert into public.status_history(lead_id,new_status,changed_by) values(new.id,new.status,actor); elsif old.status is distinct from new.status then insert into public.status_history(lead_id,old_status,new_status,changed_by) values(new.id,old.status,new.status,actor); end if; return new; end; $$;
revoke all on function rv_private.track_status() from public,anon,authenticated;
drop trigger rv_lead_history on public.leads;
create trigger rv_lead_history after insert or update of status on public.leads for each row execute function rv_private.track_status();
drop policy rv_team_history_insert on public.status_history;
revoke insert(lead_id,old_status,new_status,changed_by) on public.status_history from authenticated;
