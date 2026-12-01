-- BASELINE: copia literal de la migración ya aplicada (version 20261201014626). NO volver a ejecutar.
alter table public.quotes add constraint rv_quote_one_per_lead unique(lead_id);
alter table public.rentals add constraint rv_rental_one_per_lead unique(lead_id);
grant insert(lead_id,amount,currency,status,sent_at),update(amount,currency,status,sent_at) on public.quotes to authenticated;
grant insert(lead_id,quote_id,amount,currency,start_date,end_date,closed_at),update(quote_id,amount,currency,start_date,end_date,closed_at) on public.rentals to authenticated;
create policy rv_quotes_insert on public.quotes for insert to authenticated with check (rv_private.is_sales());
create policy rv_quotes_update on public.quotes for update to authenticated using (rv_private.is_sales()) with check (rv_private.is_sales());
create policy rv_rentals_insert on public.rentals for insert to authenticated with check (rv_private.is_sales() and (quote_id is null or exists(select 1 from public.quotes q where q.id=quote_id and q.lead_id=rentals.lead_id)));
create policy rv_rentals_update on public.rentals for update to authenticated using (rv_private.is_sales()) with check (rv_private.is_sales() and (quote_id is null or exists(select 1 from public.quotes q where q.id=quote_id and q.lead_id=rentals.lead_id)));
create function public.rv_save_financial(p_lead uuid,p_kind text,p_amount numeric,p_currency text,p_date date,p_start date default null,p_end date default null) returns void language plpgsql security invoker set search_path='' as $$ declare qid uuid; current_state text; begin
if not rv_private.is_sales() then raise exception 'No autorizado'; end if;
if p_kind not in ('quote','rental') or p_kind is null or p_amount is null or p_amount<=0 or p_amount>1000000000000 or p_amount<>round(p_amount,2) or p_currency is null or p_currency not in ('ARS','USD') or p_date is null or p_date> (now() at time zone 'America/Argentina/Buenos_Aires')::date or (p_end is not null and p_start is not null and p_end<p_start) then raise exception 'Datos económicos inválidos'; end if;
select status into current_state from public.leads where id=p_lead for update;
if not found then raise exception 'Oportunidad inexistente'; end if;
if p_kind='quote' then
insert into public.quotes(lead_id,amount,currency,status,sent_at) values(p_lead,p_amount,p_currency,'sent',p_date::timestamp at time zone 'America/Argentina/Buenos_Aires') on conflict(lead_id) do update set amount=excluded.amount,currency=excluded.currency,sent_at=excluded.sent_at;
if current_state in ('new','contacted','qualified') then update public.leads set status='quoted',updated_at=now() where id=p_lead; end if;
else
select id into qid from public.quotes where lead_id=p_lead;
insert into public.rentals(lead_id,quote_id,amount,currency,start_date,end_date,closed_at) values(p_lead,qid,p_amount,p_currency,p_start,p_end,p_date::timestamp at time zone 'America/Argentina/Buenos_Aires') on conflict(lead_id) do update set quote_id=excluded.quote_id,amount=excluded.amount,currency=excluded.currency,start_date=excluded.start_date,end_date=excluded.end_date,closed_at=excluded.closed_at;
if qid is not null then update public.quotes set status='accepted' where id=qid; end if;
update public.leads set status='won',loss_reason=null,updated_at=now() where id=p_lead;
end if; end; $$;
revoke all on function public.rv_save_financial(uuid,text,numeric,text,date,date,date) from public,anon;
grant execute on function public.rv_save_financial(uuid,text,numeric,text,date,date,date) to authenticated;
