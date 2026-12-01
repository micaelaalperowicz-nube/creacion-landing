-- =====================================================================
-- Rental Vial · Integración Meta Ads → CRM (1/2): almacenamiento y atribución
-- Rama: rental-vial/claude-integracion-meta
-- ESTADO: PREPARADA, NO APLICADA. Aplicar primero en un branch/staging de
-- Supabase y solo con autorización expresa.
-- Autor: Claude · 2026-12-01
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Funciones de rol (mismo patrón que rv_private.is_sales)
-- ---------------------------------------------------------------------
create function rv_private.is_admin() returns boolean language sql stable security definer set search_path='' as $$
  select exists(select 1 from public.team_members where user_id=(select auth.uid()) and active and role='admin')
$$;
-- Ver inversión y métricas de costo: admin y analyst (no sales, por decisión de diseño; ver CRM_HANDOFF.md).
create function rv_private.can_view_ads() returns boolean language sql stable security definer set search_path='' as $$
  select exists(select 1 from public.team_members where user_id=(select auth.uid()) and active and role in ('admin','analyst'))
$$;
-- Ver el catálogo de campañas/conjuntos/anuncios (nombres y estado, sin gasto): todo el equipo activo.
create function rv_private.is_team() returns boolean language sql stable security definer set search_path='' as $$
  select exists(select 1 from public.team_members where user_id=(select auth.uid()) and active and role in ('admin','sales','analyst'))
$$;
revoke all on function rv_private.is_admin() from public,anon;
revoke all on function rv_private.can_view_ads() from public,anon;
revoke all on function rv_private.is_team() from public,anon;
grant execute on function rv_private.is_admin() to authenticated;
grant execute on function rv_private.can_view_ads() to authenticated;
grant execute on function rv_private.is_team() to authenticated;

-- ---------------------------------------------------------------------
-- 2. Auditoría de sincronizaciones
-- ---------------------------------------------------------------------
create table public.meta_sync_runs(
  id uuid primary key default gen_random_uuid(),
  account_id text not null check (account_id ~ '^[0-9]{5,20}$'),
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  status text not null default 'running' check (status in ('running','success','error')),
  date_from date not null,
  date_to date not null,
  currency text check (currency ~ '^[A-Z]{3}$'),
  timezone_name text,
  api_version text,
  triggered_by text not null default 'manual' check (triggered_by in ('cron','manual','backfill','test')),
  rows_received integer,
  rows_written integer,
  rows_deleted integer,
  entities_written integer,
  error text check (char_length(error)<=4000),
  check (date_to>=date_from)
);
create index on public.meta_sync_runs(account_id, started_at desc);
comment on table public.meta_sync_runs is 'Una fila por ejecución de rv-meta-sync. Las ejecuciones fallidas se registran con rv_meta_log_failure.';

-- ---------------------------------------------------------------------
-- 3. Catálogo de objetos publicitarios (nombres, jerarquía, estado, presupuesto)
-- ---------------------------------------------------------------------
create table public.meta_entities(
  id text primary key check (id ~ '^[0-9]{5,25}$'),
  level text not null check (level in ('campaign','adset','ad')),
  account_id text not null check (account_id ~ '^[0-9]{5,20}$'),
  campaign_id text,
  adset_id text,
  name text not null check (char_length(name)<=500),
  status text,
  effective_status text,
  objective text,
  optimization_goal text,
  destination_type text,
  daily_budget numeric(16,2) check (daily_budget>=0),
  lifetime_budget numeric(16,2) check (lifetime_budget>=0),
  currency text check (currency ~ '^[A-Z]{3}$'),
  created_time timestamptz,
  updated_time timestamptz,
  first_seen_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  last_sync_run uuid references public.meta_sync_runs(id),
  check (
    (level='campaign' and campaign_id is null and adset_id is null) or
    (level='adset' and campaign_id is not null and adset_id is null) or
    (level='ad' and campaign_id is not null and adset_id is not null)
  )
);
create index on public.meta_entities(account_id, level);
create index on public.meta_entities(campaign_id);
create index on public.meta_entities(adset_id);
create index on public.meta_entities(last_sync_run);
comment on column public.meta_entities.daily_budget is 'En unidades de la moneda (Meta lo entrega en unidades mínimas; la Edge Function divide por el offset de la moneda).';

-- ---------------------------------------------------------------------
-- 4. Métricas diarias por anuncio (grano: cuenta + anuncio + día)
-- ---------------------------------------------------------------------
create table public.meta_ad_insights_daily(
  account_id text not null check (account_id ~ '^[0-9]{5,20}$'),
  date date not null,
  ad_id text not null check (ad_id ~ '^[0-9]{5,25}$'),
  adset_id text not null check (adset_id ~ '^[0-9]{5,25}$'),
  campaign_id text not null check (campaign_id ~ '^[0-9]{5,25}$'),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  spend numeric(16,2) not null check (spend>=0),
  impressions bigint not null default 0 check (impressions>=0),
  reach bigint check (reach>=0),
  link_clicks integer not null default 0 check (link_clicks>=0),
  conversations_started integer not null default 0 check (conversations_started>=0),
  new_messaging_contacts integer not null default 0 check (new_messaging_contacts>=0),
  actions jsonb not null default '[]'::jsonb check (jsonb_typeof(actions)='array'),
  source text not null default 'meta_marketing_api' check (source in ('meta_marketing_api','meta_mcp_manual')),
  sync_run_id uuid references public.meta_sync_runs(id),
  fetched_at timestamptz not null default now(),
  primary key (account_id, ad_id, date)
);
create index on public.meta_ad_insights_daily(account_id, date);
create index on public.meta_ad_insights_daily(campaign_id, date);
create index on public.meta_ad_insights_daily(adset_id, date);
create index on public.meta_ad_insights_daily(sync_run_id);
comment on table public.meta_ad_insights_daily is 'Fuente: Meta Marketing API, level=ad, time_increment=1, ventana de atribución por defecto de cada conjunto. Fecha en zona horaria de la cuenta. Nunca se carga gasto estimado.';
comment on column public.meta_ad_insights_daily.reach is 'Alcance diario del anuncio. NO es aditivo entre días ni entre anuncios.';
comment on column public.meta_ad_insights_daily.conversations_started is 'actions: onsite_conversion.messaging_conversation_started_7d. Métrica de Meta, no equivale a lead del CRM.';

-- ---------------------------------------------------------------------
-- 5. Tipos de cambio (opcional, carga manual de admin) para ROAS convertido
-- ---------------------------------------------------------------------
create table public.rv_fx_rates(
  rate_date date not null,
  base_currency text not null check (base_currency ~ '^[A-Z]{3}$'),
  quote_currency text not null check (quote_currency ~ '^[A-Z]{3}$'),
  rate numeric(18,6) not null check (rate>0),
  source text not null check (char_length(source) between 2 and 200),
  created_by uuid references public.team_members(id),
  created_at timestamptz not null default now(),
  primary key (rate_date, base_currency, quote_currency),
  check (base_currency<>quote_currency)
);
comment on table public.rv_fx_rates is '1 base_currency = rate quote_currency. Ej.: (2026-11-28, USD, ARS, 1050, BNA vendedor). Sin tasa, el ROAS convertido queda N/D.';

-- ---------------------------------------------------------------------
-- 6. Atribución: método y nivel de confianza
-- ---------------------------------------------------------------------
alter table public.attribution
  add column attribution_method text check (attribution_method in ('url_params','ctwa_referral','manual','unknown')),
  add column confidence text check (confidence in ('high','medium','low')),
  add column attributed_by uuid references public.team_members(id);
create index on public.attribution(campaign_id);
comment on column public.attribution.attribution_method is 'NULL en filas históricas: se deriva en rv_private.lead_ad_attribution (ctwa_clid → ctwa_referral; IDs → url_params).';

-- ---------------------------------------------------------------------
-- 7. Seguridad
-- ---------------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['meta_sync_runs','meta_entities','meta_ad_insights_daily','rv_fx_rates'] loop
    execute format('alter table public.%I enable row level security',t);
    execute format('revoke all on public.%I from public,anon,authenticated',t);
    execute format('grant select,insert,update,delete on public.%I to service_role',t);
    execute format('grant select on public.%I to authenticated',t);
  end loop;
end $$;
create policy rv_meta_entities_read on public.meta_entities for select to authenticated using (rv_private.is_team());
create policy rv_meta_insights_read on public.meta_ad_insights_daily for select to authenticated using (rv_private.can_view_ads());
create policy rv_meta_runs_read on public.meta_sync_runs for select to authenticated using (rv_private.can_view_ads());
create policy rv_fx_read on public.rv_fx_rates for select to authenticated using (rv_private.can_view_ads());
grant insert(rate_date,base_currency,quote_currency,rate,source,created_by), update(rate,source) on public.rv_fx_rates to authenticated;
create policy rv_fx_insert on public.rv_fx_rates for insert to authenticated with check (rv_private.is_admin() and exists(select 1 from public.team_members m where m.id=created_by and m.user_id=(select auth.uid())));
create policy rv_fx_update on public.rv_fx_rates for update to authenticated using (rv_private.is_admin()) with check (rv_private.is_admin());

-- ---------------------------------------------------------------------
-- 8. Ingesta atómica e idempotente (solo service_role / Edge Function)
--    Reemplaza la ventana [date_from, date_to] completa: inserta/actualiza lo
--    recibido y borra filas de la ventana que Meta ya no informa.
-- ---------------------------------------------------------------------
create function public.rv_meta_ingest(p jsonb) returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  v_acc text := p->>'account_id';
  v_cur text := p->>'currency';
  v_from date := (p->>'date_from')::date;
  v_to date := (p->>'date_to')::date;
  v_run uuid;
  v_recv int; v_ins int; v_del int; v_ent int;
begin
  if v_acc is null or v_acc !~ '^[0-9]{5,20}$' or v_cur is null or v_cur !~ '^[A-Z]{3}$'
     or v_from is null or v_to is null or v_to<v_from or v_to-v_from>92
     or jsonb_typeof(p->'insights') is distinct from 'array'
     or jsonb_typeof(coalesce(p->'entities','[]'::jsonb)) is distinct from 'array'
     or coalesce(p->>'triggered_by','manual') not in ('cron','manual','backfill','test') then
    raise exception 'rv_meta_ingest: parámetros inválidos' using errcode='22023';
  end if;
  if exists(
    select 1 from jsonb_array_elements(p->'insights') e
    where e->>'account_id' is distinct from v_acc
       or e->>'currency' is distinct from v_cur
       or (e->>'date') is null or (e->>'date')::date not between v_from and v_to
       or coalesce(e->>'ad_id','') !~ '^[0-9]{5,25}$'
       or coalesce(e->>'adset_id','') !~ '^[0-9]{5,25}$'
       or coalesce(e->>'campaign_id','') !~ '^[0-9]{5,25}$'
       or (e->>'spend') is null or (e->>'spend')::numeric<0
  ) then
    raise exception 'rv_meta_ingest: fila de insights inválida (cuenta, moneda, fecha, IDs o gasto)' using errcode='22023';
  end if;
  if (select count(*) from (select e->>'ad_id', e->>'date' from jsonb_array_elements(p->'insights') e group by 1,2 having count(*)>1) d)>0 then
    raise exception 'rv_meta_ingest: filas duplicadas anuncio/fecha' using errcode='22023';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('rv_meta_ingest:'||v_acc,0));

  insert into public.meta_sync_runs(account_id,date_from,date_to,currency,timezone_name,api_version,triggered_by,rows_received)
  values(v_acc,v_from,v_to,v_cur,left(p->>'timezone_name',100),left(p->>'api_version',20),coalesce(p->>'triggered_by','manual'),jsonb_array_length(p->'insights'))
  returning id into v_run;

  insert into public.meta_entities(id,level,account_id,campaign_id,adset_id,name,status,effective_status,objective,optimization_goal,destination_type,daily_budget,lifetime_budget,currency,created_time,updated_time,last_sync_run)
  select x.id, x.level, v_acc, x.campaign_id, x.adset_id, left(x.name,500), x.status, x.effective_status, x.objective, x.optimization_goal, x.destination_type, x.daily_budget, x.lifetime_budget, v_cur, x.created_time, x.updated_time, v_run
  from jsonb_to_recordset(coalesce(p->'entities','[]'::jsonb)) as x(id text, level text, campaign_id text, adset_id text, name text, status text, effective_status text, objective text, optimization_goal text, destination_type text, daily_budget numeric, lifetime_budget numeric, created_time timestamptz, updated_time timestamptz)
  on conflict (id) do update set
    level=excluded.level, campaign_id=excluded.campaign_id, adset_id=excluded.adset_id, name=excluded.name,
    status=excluded.status, effective_status=excluded.effective_status, objective=excluded.objective,
    optimization_goal=excluded.optimization_goal, destination_type=excluded.destination_type,
    daily_budget=excluded.daily_budget, lifetime_budget=excluded.lifetime_budget, currency=excluded.currency,
    created_time=excluded.created_time, updated_time=excluded.updated_time,
    last_seen_at=now(), last_sync_run=excluded.last_sync_run
  where public.meta_entities.account_id=v_acc;
  get diagnostics v_ent = row_count;

  delete from public.meta_ad_insights_daily d
  where d.account_id=v_acc and d.date between v_from and v_to
    and not exists(select 1 from jsonb_array_elements(p->'insights') e where e->>'ad_id'=d.ad_id and (e->>'date')::date=d.date);
  get diagnostics v_del = row_count;

  insert into public.meta_ad_insights_daily(account_id,date,ad_id,adset_id,campaign_id,currency,spend,impressions,reach,link_clicks,conversations_started,new_messaging_contacts,actions,source,sync_run_id,fetched_at)
  select v_acc, x.date, x.ad_id, x.adset_id, x.campaign_id, v_cur, round(x.spend,2), coalesce(x.impressions,0), x.reach,
         coalesce(x.link_clicks,0), coalesce(x.conversations_started,0), coalesce(x.new_messaging_contacts,0),
         coalesce(x.actions,'[]'::jsonb), coalesce(x.source,'meta_marketing_api'), v_run, now()
  from jsonb_to_recordset(p->'insights') as x(date date, ad_id text, adset_id text, campaign_id text, spend numeric, impressions bigint, reach bigint, link_clicks integer, conversations_started integer, new_messaging_contacts integer, actions jsonb, source text)
  on conflict (account_id,ad_id,date) do update set
    adset_id=excluded.adset_id, campaign_id=excluded.campaign_id, currency=excluded.currency, spend=excluded.spend,
    impressions=excluded.impressions, reach=excluded.reach, link_clicks=excluded.link_clicks,
    conversations_started=excluded.conversations_started, new_messaging_contacts=excluded.new_messaging_contacts,
    actions=excluded.actions, source=excluded.source, sync_run_id=excluded.sync_run_id, fetched_at=excluded.fetched_at;
  get diagnostics v_ins = row_count;

  update public.meta_sync_runs set status='success', finished_at=now(), rows_written=v_ins, rows_deleted=v_del, entities_written=v_ent where id=v_run;

  return jsonb_build_object('run_id',v_run,'rows_received',jsonb_array_length(p->'insights'),'rows_written',v_ins,'rows_deleted',v_del,'entities_written',v_ent,
    'spend_total',(select coalesce(sum(spend),0) from public.meta_ad_insights_daily where account_id=v_acc and date between v_from and v_to));
end $$;
revoke all on function public.rv_meta_ingest(jsonb) from public,anon,authenticated;
grant execute on function public.rv_meta_ingest(jsonb) to service_role;

create function public.rv_meta_log_failure(p jsonb) returns uuid language plpgsql security invoker set search_path='' as $$
declare v_run uuid; begin
  insert into public.meta_sync_runs(account_id,date_from,date_to,status,finished_at,api_version,triggered_by,error)
  values(p->>'account_id',(p->>'date_from')::date,(p->>'date_to')::date,'error',now(),left(p->>'api_version',20),coalesce(p->>'triggered_by','manual'),left(p->>'error',4000))
  returning id into v_run;
  return v_run;
end $$;
revoke all on function public.rv_meta_log_failure(jsonb) from public,anon,authenticated;
grant execute on function public.rv_meta_log_failure(jsonb) to service_role;

-- ---------------------------------------------------------------------
-- 9. Atribución manual por el equipo comercial (WhatsApp sin webhook)
--    Una atribución manual por oportunidad; se reemplaza si se corrige.
-- ---------------------------------------------------------------------
create function public.rv_set_lead_ad(p_lead uuid, p_ad_id text, p_confidence text default 'medium') returns uuid
language plpgsql security definer set search_path='' as $$
declare v_actor uuid; v_ad record; v_id uuid; begin
  select id into v_actor from public.team_members where user_id=(select auth.uid()) and active and role in ('admin','sales');
  if v_actor is null then raise exception 'No autorizado'; end if;
  if p_confidence not in ('medium','low') then raise exception 'Confianza inválida: la atribución manual solo puede ser medium o low'; end if;
  if not exists(select 1 from public.leads where id=p_lead) then raise exception 'Oportunidad inexistente'; end if;
  select id, adset_id, campaign_id into v_ad from public.meta_entities where id=p_ad_id and level='ad';
  if v_ad.id is null then raise exception 'Anuncio inexistente en el catálogo sincronizado'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('rv_set_lead_ad:'||p_lead::text,0));
  update public.attribution set ad_id=v_ad.id, adset_id=v_ad.adset_id, campaign_id=v_ad.campaign_id, confidence=p_confidence, attributed_by=v_actor
   where lead_id=p_lead and attribution_method='manual' returning id into v_id;
  if v_id is null then
    insert into public.attribution(lead_id,ad_id,adset_id,campaign_id,attribution_method,confidence,attributed_by)
    values(p_lead,v_ad.id,v_ad.adset_id,v_ad.campaign_id,'manual',p_confidence,v_actor) returning id into v_id;
  end if;
  return v_id;
end $$;
revoke all on function public.rv_set_lead_ad(uuid,text,text) from public,anon;
grant execute on function public.rv_set_lead_ad(uuid,text,text) to authenticated;
