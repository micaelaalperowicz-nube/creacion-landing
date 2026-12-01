-- Prueba integral LOCAL de 20261201120000 + 20261201120100 (no ejecutar en Supabase).
-- Uso: psql -v ON_ERROR_STOP=1 -v payload="$(cat payload.json)" -f 10_meta_ingest_funnel_test.sql
-- Todos los datos comerciales son ficticios. Falla con excepción ante el primer resultado incorrecto.
\set QUIET on
create temp table t_payload(p jsonb);
insert into t_payload values (:'payload'::jsonb);
grant select on t_payload to service_role, authenticated;

create or replace function pg_temp.check(ok boolean, msg text) returns void language plpgsql as $$
begin if not coalesce(ok,false) then raise exception 'FALLÓ: %', msg; end if; raise notice 'OK  %', msg; end $$;

-- ---------- 1. Ingesta como service_role ----------
set role service_role;
select pg_temp.check((r->>'rows_written')::int = jsonb_array_length((select p->'insights' from t_payload))
   and (r->>'spend_total')::numeric = (select sum((e->>'spend')::numeric) from t_payload, jsonb_array_elements(p->'insights') e),
   '1a ingesta: filas y gasto total coinciden con lo recibido de Meta')
from (select public.rv_meta_ingest(p) r from t_payload) x;
select pg_temp.check((r->>'rows_deleted')::int = 0 and (select count(*) from public.meta_ad_insights_daily) = jsonb_array_length((select p->'insights' from t_payload)),
   '1b reingesta idéntica: idempotente (sin duplicados ni borrados)')
from (select public.rv_meta_ingest(p) r from t_payload) x;
select pg_temp.check((select count(*) from public.meta_sync_runs where status='success') = 2, '1c auditoría: 2 corridas exitosas registradas');

-- Meta deja de informar una fila de la ventana → se elimina; el resto se conserva.
select pg_temp.check((r->>'rows_deleted')::int = 1, '1d reproceso: fila que Meta ya no informa se elimina')
from (select public.rv_meta_ingest(jsonb_set(p,'{insights}', (select jsonb_agg(e) from jsonb_array_elements(p->'insights') with ordinality t(e,i) where i>1))) r from t_payload) x;
select public.rv_meta_ingest(p) from t_payload;  -- restaurar

do $$ begin
  perform public.rv_meta_ingest(jsonb_set(p,'{insights,0,account_id}','"999999999"')) from t_payload;
  raise exception 'FALLÓ: aceptó una fila de otra cuenta';
exception when sqlstate '22023' then raise notice 'OK  1e rechaza filas de otra cuenta'; end $$;
do $$ begin
  perform public.rv_meta_ingest(jsonb_set(p,'{insights,0,currency}','"USD"')) from t_payload;
  raise exception 'FALLÓ: aceptó otra moneda';
exception when sqlstate '22023' then raise notice 'OK  1f rechaza moneda distinta de la cuenta'; end $$;
do $$ begin
  perform public.rv_meta_ingest(jsonb_set(p,'{insights,0,date}','"2025-01-01"')) from t_payload;
  raise exception 'FALLÓ: aceptó fecha fuera de ventana';
exception when sqlstate '22023' then raise notice 'OK  1g rechaza fechas fuera de la ventana'; end $$;
reset role;
select pg_temp.check((select sum(spend) from public.meta_ad_insights_daily) = (select sum((e->>'spend')::numeric) from t_payload, jsonb_array_elements(p->'insights') e),
   '1h tras rechazos, el gasto almacenado sigue intacto');
select pg_temp.check((select count(*) from public.meta_entities where level='adset' and daily_budget is not null) > 0, '1i catálogo con presupuestos convertidos');

-- ---------- 2. Equipo y oportunidades ficticias ----------
insert into auth.users(id) values ('aaaaaaaa-0000-0000-0000-000000000001'),('aaaaaaaa-0000-0000-0000-000000000002'),('aaaaaaaa-0000-0000-0000-000000000003');
insert into public.team_members(id,user_id,display_name,role) values
 ('bbbbbbbb-0000-0000-0000-000000000001','aaaaaaaa-0000-0000-0000-000000000001','Admin test','admin'),
 ('bbbbbbbb-0000-0000-0000-000000000002','aaaaaaaa-0000-0000-0000-000000000002','Ventas test','sales'),
 ('bbbbbbbb-0000-0000-0000-000000000003','aaaaaaaa-0000-0000-0000-000000000003','Analista test','analyst');

create temp table t_ids as
select (select ad_id from public.meta_ad_insights_daily group by ad_id order by sum(spend) desc limit 1) ad_x,
       (select ad_id from public.meta_ad_insights_daily group by ad_id order by sum(spend) desc offset 1 limit 1) ad_y;
grant select on t_ids to authenticated, service_role;

insert into public.contacts(id,name,phone) values
 ('cccccccc-0000-0000-0000-000000000001','Ficticio A','+5491100000001'),('cccccccc-0000-0000-0000-000000000002','Ficticio B','+5491100000002'),
 ('cccccccc-0000-0000-0000-000000000003','Ficticio C','+5491100000003'),('cccccccc-0000-0000-0000-000000000004','Ficticio D','+5491100000004'),
 ('cccccccc-0000-0000-0000-000000000005','Ficticio E','+5491100000005');
-- A: web con IDs en URL → won ARS 1.000.000 | B: WhatsApp, atribución manual, calificado y luego perdido
-- C: prueba (is_test) → excluido | D: sin atribución | E: won USD 1.000 (requiere tipo de cambio)
insert into public.leads(id,contact_id,source,status,is_test,created_at) values
 ('dddddddd-0000-0000-0000-000000000001','cccccccc-0000-0000-0000-000000000001','web_form','new',false,'2026-11-24 12:00-03'),
 ('dddddddd-0000-0000-0000-000000000002','cccccccc-0000-0000-0000-000000000002','whatsapp_direct','new',false,'2026-11-25 12:00-03'),
 ('dddddddd-0000-0000-0000-000000000003','cccccccc-0000-0000-0000-000000000003','web_form','new',true,'2026-11-25 12:00-03'),
 ('dddddddd-0000-0000-0000-000000000004','cccccccc-0000-0000-0000-000000000004','whatsapp_direct','new',false,'2026-11-26 12:00-03'),
 ('dddddddd-0000-0000-0000-000000000005','cccccccc-0000-0000-0000-000000000005','web_form','new',false,'2026-11-27 23:30-03');
insert into public.attribution(lead_id,utm_source,campaign_id,adset_id,ad_id)
select 'dddddddd-0000-0000-0000-000000000001','meta',e.campaign_id,e.adset_id,e.id from public.meta_entities e, t_ids where e.id=t_ids.ad_x;
insert into public.attribution(lead_id,campaign_id,adset_id,ad_id)
select 'dddddddd-0000-0000-0000-000000000003',e.campaign_id,e.adset_id,e.id from public.meta_entities e, t_ids where e.id=t_ids.ad_x;
-- E: solo trae ad_id (campaña y conjunto se derivan del catálogo)
insert into public.attribution(lead_id,ad_id) select 'dddddddd-0000-0000-0000-000000000005',ad_y from t_ids;

-- ---------- 3. Permisos por rol ----------
set role authenticated;
select set_config('request.jwt.claim.sub','aaaaaaaa-0000-0000-0000-000000000002',false);  -- ventas
select pg_temp.check((select count(*) from public.meta_ad_insights_daily)=0, '3a ventas NO ve inversión');
select pg_temp.check((select count(*) from public.meta_entities)>0, '3b ventas SÍ ve el catálogo de anuncios (para atribuir)');
select public.rv_set_lead_ad('dddddddd-0000-0000-0000-000000000002', (select ad_x from t_ids), 'medium');
select public.rv_set_lead_ad('dddddddd-0000-0000-0000-000000000002', (select ad_x from t_ids), 'low');  -- corrección: no duplica
do $$ begin perform public.rv_ads_funnel('2026-11-23','2026-11-29','campaign'); raise exception 'FALLÓ: ventas accedió al embudo';
exception when raise_exception then if sqlerrm like 'FALLÓ%' then raise; end if; raise notice 'OK  3c ventas no puede consultar costos del embudo'; end $$;
do $$ begin perform public.rv_set_lead_ad('dddddddd-0000-0000-0000-000000000002','123456789012345','medium'); raise exception 'FALLÓ: aceptó anuncio inexistente';
exception when raise_exception then if sqlerrm like 'FALLÓ%' then raise; end if; raise notice 'OK  3d rechaza anuncio que no está en el catálogo'; end $$;
do $$ begin perform public.rv_set_lead_ad('dddddddd-0000-0000-0000-000000000002',(select ad_x from t_ids),'high'); raise exception 'FALLÓ: manual con confianza alta';
exception when raise_exception then if sqlerrm like 'FALLÓ%' then raise; end if; raise notice 'OK  3e atribución manual no puede declararse "high"'; end $$;
select set_config('request.jwt.claim.sub','aaaaaaaa-0000-0000-0000-000000000003',false);  -- analista
select pg_temp.check((select count(*) from public.meta_ad_insights_daily)>0, '3f analista ve inversión');
select pg_temp.check((select count(*) from public.leads)=0, '3g analista NO ve datos personales de leads');
do $$ begin perform public.rv_set_lead_ad('dddddddd-0000-0000-0000-000000000004',(select ad_x from t_ids),'medium'); raise exception 'FALLÓ: analista atribuyó';
exception when raise_exception then if sqlerrm like 'FALLÓ%' then raise; end if; raise notice 'OK  3h analista no puede modificar atribuciones'; end $$;
reset role;
set role anon;
do $$ begin perform count(*) from public.meta_ad_insights_daily; raise exception 'FALLÓ: anon leyó';
exception when insufficient_privilege then raise notice 'OK  3i anon sin acceso'; end $$;
reset role;
select pg_temp.check((select count(*) from public.attribution where lead_id='dddddddd-0000-0000-0000-000000000002')=1, '3j la corrección manual reemplaza, no duplica');

-- Avance comercial ficticio (como postgres, simulando lo que hace el CRM)
update public.leads set status='qualified' where id='dddddddd-0000-0000-0000-000000000002';
update public.leads set status='lost', loss_reason='Precio' where id='dddddddd-0000-0000-0000-000000000002';
update public.leads set status='qualified' where id in ('dddddddd-0000-0000-0000-000000000001','dddddddd-0000-0000-0000-000000000005','dddddddd-0000-0000-0000-000000000003');
insert into public.quotes(lead_id,amount,currency,status,sent_at) values
 ('dddddddd-0000-0000-0000-000000000001',1200000,'ARS','accepted','2026-11-26 10:00-03'),
 ('dddddddd-0000-0000-0000-000000000005',1100,'USD','accepted','2026-11-28 10:00-03'),
 ('dddddddd-0000-0000-0000-000000000003',999999,'ARS','accepted','2026-11-28 10:00-03');
insert into public.rentals(lead_id,amount,currency,closed_at) values
 ('dddddddd-0000-0000-0000-000000000001',1000000,'ARS','2026-11-28 10:00-03'),
 ('dddddddd-0000-0000-0000-000000000005',1000,'USD','2026-11-29 10:00-03'),
 ('dddddddd-0000-0000-0000-000000000003',999999,'ARS','2026-11-29 10:00-03');
update public.leads set status='won' where id in ('dddddddd-0000-0000-0000-000000000001','dddddddd-0000-0000-0000-000000000005','dddddddd-0000-0000-0000-000000000003');

-- ---------- 4. Embudo (como analista) ----------
set role authenticated;
select set_config('request.jwt.claim.sub','aaaaaaaa-0000-0000-0000-000000000003',false);
create temp table t_acc as select * from public.rv_ads_funnel('2026-11-23','2026-11-29','account');
select pg_temp.check(spend = (select sum(spend) from public.meta_ad_insights_daily where date between '2026-11-23' and '2026-11-29'), '4a gasto total = suma de insights del período') from t_acc;
select pg_temp.check(leads=3 and qualified=3 and quoted=2 and rentals=2, '4b cohorte: 3 leads Meta (excluye prueba y no atribuido), 3 calificados (B perdió después), 2 presupuestados, 2 alquileres') from t_acc;
select pg_temp.check(cpl = round(spend/3,2) and cpql = round(spend/3,2) and cost_per_quote = round(spend/2,2) and cpa = round(spend/2,2), '4c CPL, CPQL, costo por presupuesto y CPA = gasto / denominador') from t_acc;
select pg_temp.check(close_rate = round(2/3::numeric,4) and qualification_rate = 1, '4d tasa de cierre 2/3 y de calificación 3/3') from t_acc;
select pg_temp.check(revenue_ars=1000000 and revenue_usd=1000, '4e ingresos separados por moneda; excluye el alquiler de prueba') from t_acc;
select pg_temp.check(roas_same_currency = round(1000000/spend,4), '4f ROAS misma moneda solo con ingresos ARS') from t_acc;
select pg_temp.check(roas_converted is null and fx_complete = false, '4g sin tipo de cambio cargado → ROAS convertido N/D (no cero)') from t_acc;
reset role;
insert into public.rv_fx_rates(rate_date,base_currency,quote_currency,rate,source) values ('2026-11-28','USD','ARS',1000,'TEST ficticio');
set role authenticated;
select set_config('request.jwt.claim.sub','aaaaaaaa-0000-0000-0000-000000000003',false);
select pg_temp.check(fx_complete and roas_converted = round(2000000/spend,4), '4h con tipo de cambio: ROAS convertido = (1.000.000 + 1.000×1.000) / gasto')
from public.rv_ads_funnel('2026-11-23','2026-11-29','account');
select pg_temp.check((select sum(leads) from public.rv_ads_funnel('2026-11-23','2026-11-29','ad'))=3
   and (select sum(spend) from public.rv_ads_funnel('2026-11-23','2026-11-29','ad')) = (select spend from t_acc),
   '4i por anuncio: suma de leads y gasto coincide con el total');
select pg_temp.check((select leads from public.rv_ads_funnel('2026-11-23','2026-11-29','ad') where entity_id=(select ad_x from t_ids))=2, '4j anuncio X: lead web + lead WhatsApp con atribución manual');
select pg_temp.check((select count(*) from public.rv_ads_funnel('2026-11-23','2026-11-29','campaign') where leads=0 and cpl is null)
   = (select count(*) from public.rv_ads_funnel('2026-11-23','2026-11-29','campaign') where leads=0), '4k sin leads → CPL N/D (NULL), nunca 0');
select pg_temp.check((select leads from public.rv_attribution_coverage('2026-11-23','2026-11-29') where method='sin_atribucion')=1, '4l cobertura: 1 oportunidad real sin atribución visible');
-- Cohorte por hora argentina: E (27/11 23:30 AR = 28/11 02:30 UTC) cuenta el 27/11.
select pg_temp.check((select leads from public.rv_ads_funnel('2026-11-27','2026-11-27','account'))=1, '4m la cohorte usa la fecha de Argentina, no UTC');
reset role;
\echo '=== TODAS LAS PRUEBAS PASARON ==='
