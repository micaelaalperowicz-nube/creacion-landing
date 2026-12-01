-- BASELINE: copia literal de la migración ya aplicada (version 20261130171437). NO volver a ejecutar.

create function public.rv_submit_quote(p jsonb) returns jsonb language plpgsql security invoker set search_path='' as $$
declare cid uuid; lid uuid; rk uuid; a jsonb; n text; ph text;
begin
rk := (p->>'request_key')::uuid; n:=trim(p->>'name'); ph:=p->>'phone'; a:=coalesce(p->'attribution','{}'::jsonb);
if rk is null or n is null or length(n) not between 1 and 120 or ph is null or ph !~ '^\+[1-9][0-9]{7,14}$' or p->>'privacy' is distinct from 'yes' or coalesce(length(trim(p->>'job')),0) not between 1 and 1000 or coalesce(length(trim(p->>'locality')),0) not between 1 and 150 or coalesce(p->>'equipment','') not in ('Manipulador telescópico','Retroexcavadora','Minicargadora','Brazo articulado','Plataforma tijera','Autoelevador','Excavadora','Varios equipos','Necesito asesoramiento') or coalesce(p->>'start_window','') not in ('Lo antes posible','Dentro de 7 días','Entre 8 y 30 días','Dentro de 1 a 3 meses','A definir') or coalesce(p->>'duration','') not in ('Menos de una semana','Una semana','Una quincena','Un mes','Más de un mes','A definir') then raise exception 'invalid quote' using errcode='22023'; end if;
perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(rk::text,0));
select id into lid from public.leads where request_key=rk;
if found then return jsonb_build_object('id',lid,'created',false); end if;
perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(ph,1));
if (select count(*) from public.leads l join public.contacts c on c.id=l.contact_id where c.phone=ph and l.created_at>now()-interval '1 hour')>=5 then raise exception 'rate limit' using errcode='P0001'; end if;
insert into public.contacts(phone,name) values(ph,n) on conflict(phone) do nothing returning id into cid;
if cid is null then select id into cid from public.contacts where phone=ph; end if;
insert into public.leads(contact_id,source,equipment,job,locality,start_window,duration,privacy_notice_version,privacy_ack_at,request_key) values(cid,'web_form',array[p->>'equipment'],trim(p->>'job'),trim(p->>'locality'),p->>'start_window',p->>'duration','2026-11-30',now(),rk) returning id into lid;
insert into public.attribution(lead_id,utm_source,utm_medium,utm_campaign,utm_content,utm_term,campaign_id,adset_id,ad_id,fbclid,landing_path) values(lid,left(a->>'utm_source',300),left(a->>'utm_medium',300),left(a->>'utm_campaign',300),left(a->>'utm_content',300),left(a->>'utm_term',300),left(a->>'campaign_id',100),left(a->>'adset_id',100),left(a->>'ad_id',100),left(a->>'fbclid',500),left(p->>'landing_path',300));
return jsonb_build_object('id',lid,'created',true);
end $$;
revoke all on function public.rv_submit_quote(jsonb) from public,anon,authenticated;
grant execute on function public.rv_submit_quote(jsonb) to service_role;
