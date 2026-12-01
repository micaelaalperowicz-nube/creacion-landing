-- =====================================================================
-- Rental Vial · Integración Meta Ads → CRM (2/2): embudo y costos
-- ESTADO: PREPARADA, NO APLICADA. Requiere 20261201120000_rv_meta_ads_insights.
-- =====================================================================
-- Definiciones (ver crm/CRM_HANDOFF.md §Métricas):
--   Cohorte       = oportunidades NO de prueba cuyo ingreso (created_at, hora AR) cae en [p_from, p_to].
--   Gasto         = suma de meta_ad_insights_daily.spend con fecha en [p_from, p_to] (zona de la cuenta).
--   Lead          = oportunidad de la cohorte atribuida a una campaña de la cuenta.
--   Calificado    = estado actual o histórico en qualified/quoted/followup/won.
--   Presupuestado = presupuesto sent/accepted o estado actual/histórico en quoted/followup/won.
--   Alquiler      = estado actual 'won' (importes de rentals; acordado ≠ cobrado).
--   CPL = gasto/leads · CPQL = gasto/calificados · Costo por presupuesto = gasto/presupuestados
--   CPA (costo por alquiler / CAC) = gasto/alquileres · Tasa de cierre = alquileres/leads
--   ROAS misma moneda = ingresos en la moneda del gasto / gasto (otras monedas se excluyen y se informan aparte)
--   ROAS convertido   = ingresos convertidos con rv_fx_rates a la fecha de cierre / gasto; NULL si falta alguna tasa.
--   Denominador 0 o gasto inexistente → NULL (N/D). Nunca 0.
-- Limitación: un alquiler concretado por un cliente existente se cuenta igual; no distingue cliente nuevo de repetido.

-- Atribución resuelta: una fila por oportunidad atribuida a Meta.
-- Prioridad: ctwa_referral > url_params > manual; dentro del mismo método, la primera registrada.
create view rv_private.lead_ad_attribution as
with a as (
  select at.*,
    coalesce(at.attribution_method,
      case when at.ctwa_clid is not null then 'ctwa_referral'
           when coalesce(at.ad_id,at.adset_id,at.campaign_id) is not null then 'url_params'
           else 'unknown' end) as method
  from public.attribution at
), r as (
  select a.lead_id, a.created_at, a.method,
    a.ad_id,
    coalesce(a.adset_id, ead.adset_id) as adset_id,
    coalesce(a.campaign_id, ead.campaign_id, eas.campaign_id) as campaign_id,
    coalesce(a.confidence, case a.method when 'manual' then 'medium' else 'high' end) as confidence
  from a
  left join public.meta_entities ead on ead.id=a.ad_id and ead.level='ad'
  left join public.meta_entities eas on eas.id=a.adset_id and eas.level='adset'
  where a.method<>'unknown'
)
select distinct on (lead_id) lead_id, method, confidence, ad_id, adset_id, campaign_id
from r
where campaign_id is not null
order by lead_id, case method when 'ctwa_referral' then 1 when 'url_params' then 2 else 3 end, created_at;
revoke all on rv_private.lead_ad_attribution from public,anon,authenticated;

create function public.rv_ads_funnel(p_from date, p_to date, p_level text default 'campaign', p_account text default null)
returns table(
  level text, entity_id text, entity_name text, effective_status text,
  spend_currency text, spend numeric, impressions bigint, link_clicks bigint, meta_conversations bigint,
  leads bigint, qualified bigint, quoted bigint, rentals bigint,
  revenue_ars numeric, revenue_usd numeric, revenue_other_currencies boolean,
  cpl numeric, cpql numeric, cost_per_quote numeric, cpa numeric,
  qualification_rate numeric, close_rate numeric,
  roas_same_currency numeric, roas_converted numeric, fx_complete boolean
) language plpgsql stable security definer set search_path='' as $$
#variable_conflict use_column
declare v_cur text; v_ncur int;
begin
  if not rv_private.can_view_ads() then raise exception 'No autorizado'; end if;
  if p_from is null or p_to is null or p_to<p_from or p_to-p_from>366 then raise exception 'Período inválido'; end if;
  if p_level not in ('account','campaign','adset','ad') then raise exception 'Nivel inválido'; end if;

  select count(distinct i.currency), min(i.currency) into v_ncur, v_cur
  from public.meta_ad_insights_daily i
  where i.date between p_from and p_to and (p_account is null or i.account_id=p_account);
  if v_ncur>1 then raise exception 'El período mezcla cuentas con distintas monedas; filtrá por p_account'; end if;

  return query
  with
  camp as (
    select e.id from public.meta_entities e
    where e.level='campaign' and (p_account is null or e.account_id=p_account)
  ),
  cohort as (
    select l.id, l.status, a.ad_id, a.adset_id, a.campaign_id
    from public.leads l
    join rv_private.lead_ad_attribution a on a.lead_id=l.id
    where not l.is_test
      and (l.created_at at time zone 'America/Argentina/Buenos_Aires')::date between p_from and p_to
      and a.campaign_id in (select id from camp)
  ),
  flags as (
    select c.*,
      (c.status in ('qualified','quoted','followup','won')
        or exists(select 1 from public.status_history h where h.lead_id=c.id and h.new_status in ('qualified','quoted','followup','won'))) as is_qualified,
      (c.status in ('quoted','followup','won')
        or exists(select 1 from public.quotes q where q.lead_id=c.id and q.status in ('sent','accepted'))
        or exists(select 1 from public.status_history h where h.lead_id=c.id and h.new_status in ('quoted','followup','won'))) as is_quoted,
      (c.status='won') as is_won,
      case when c.status='won' then r.amount end as amount,
      case when c.status='won' then r.currency end as currency,
      case when c.status='won' and r.amount is not null then
        case when r.currency=v_cur then r.amount
             else r.amount * (select fx.rate from public.rv_fx_rates fx
                              where fx.base_currency=r.currency and fx.quote_currency=v_cur
                                and fx.rate_date<=(r.closed_at at time zone 'America/Argentina/Buenos_Aires')::date
                              order by fx.rate_date desc limit 1)
        end
      end as amount_converted
    from cohort c
    left join public.rentals r on r.lead_id=c.id
  ),
  lead_agg as (
    select
      coalesce(case p_level when 'account' then 'account' when 'campaign' then f.campaign_id when 'adset' then f.adset_id else f.ad_id end, '') as k,
      count(*)::bigint as leads,
      count(*) filter (where f.is_qualified)::bigint as qualified,
      count(*) filter (where f.is_quoted)::bigint as quoted,
      count(*) filter (where f.is_won)::bigint as rentals,
      coalesce(sum(f.amount) filter (where f.currency='ARS'),0) as revenue_ars,
      coalesce(sum(f.amount) filter (where f.currency='USD'),0) as revenue_usd,
      bool_or(f.currency is not null and f.currency not in ('ARS','USD')) as other_cur,
      coalesce(sum(f.amount) filter (where f.currency=v_cur),0) as revenue_same,
      sum(f.amount_converted) as revenue_conv,
      bool_and(not f.is_won or f.amount is null or f.amount_converted is not null) as fx_ok
    from flags f
    group by 1
  ),
  spend_agg as (
    select
      coalesce(case p_level when 'account' then 'account' when 'campaign' then i.campaign_id when 'adset' then i.adset_id else i.ad_id end, '') as k,
      sum(i.spend) as spend, sum(i.impressions)::bigint as impressions,
      sum(i.link_clicks)::bigint as link_clicks, sum(i.conversations_started)::bigint as convs
    from public.meta_ad_insights_daily i
    where i.date between p_from and p_to and (p_account is null or i.account_id=p_account)
    group by 1
  ),
  j as (
    select nullif(coalesce(s.k, la.k),'') as k, s.spend, s.impressions, s.link_clicks, s.convs,
      coalesce(la.leads,0) as leads, coalesce(la.qualified,0) as qualified, coalesce(la.quoted,0) as quoted,
      coalesce(la.rentals,0) as rentals, coalesce(la.revenue_ars,0) as revenue_ars, coalesce(la.revenue_usd,0) as revenue_usd,
      coalesce(la.other_cur,false) as other_cur, coalesce(la.revenue_same,0) as revenue_same,
      la.revenue_conv, coalesce(la.fx_ok,true) as fx_ok
    from spend_agg s full join lead_agg la on la.k = s.k  -- '' = atribuido solo a un nivel superior
  )
  select
    p_level,
    j.k,
    case when p_level='account' then 'Total cuenta'
         when j.k is null then '(atribuido solo a un nivel superior)'
         else coalesce(e.name, '(sin nombre sincronizado)') end,
    e.effective_status,
    v_cur,
    round(j.spend,2), j.impressions, j.link_clicks, j.convs,
    j.leads, j.qualified, j.quoted, j.rentals,
    round(j.revenue_ars,2), round(j.revenue_usd,2), j.other_cur,
    round(j.spend/nullif(j.leads,0),2),
    round(j.spend/nullif(j.qualified,0),2),
    round(j.spend/nullif(j.quoted,0),2),
    round(j.spend/nullif(j.rentals,0),2),
    round(j.qualified::numeric/nullif(j.leads,0),4),
    round(j.rentals::numeric/nullif(j.leads,0),4),
    round(j.revenue_same/nullif(j.spend,0),4),
    case when j.fx_ok then round(coalesce(j.revenue_conv,0)/nullif(j.spend,0),4) end,
    j.fx_ok
  from j
  left join public.meta_entities e on e.id=j.k
  order by j.spend desc nulls last, j.leads desc;
end $$;
revoke all on function public.rv_ads_funnel(date,date,text,text) from public,anon;
grant execute on function public.rv_ads_funnel(date,date,text,text) to authenticated;

-- Cobertura de atribución de la cohorte (para no leer un CPL bajo como bueno cuando falta atribución).
create function public.rv_attribution_coverage(p_from date, p_to date)
returns table(source text, method text, leads bigint) language plpgsql stable security definer set search_path='' as $$
begin
  if not rv_private.can_view_ads() then raise exception 'No autorizado'; end if;
  if p_from is null or p_to is null or p_to<p_from or p_to-p_from>366 then raise exception 'Período inválido'; end if;
  return query
  select l.source, coalesce(a.method,'sin_atribucion'), count(*)::bigint
  from public.leads l
  left join rv_private.lead_ad_attribution a on a.lead_id=l.id
  where not l.is_test and (l.created_at at time zone 'America/Argentina/Buenos_Aires')::date between p_from and p_to
  group by 1,2 order by 3 desc;
end $$;
revoke all on function public.rv_attribution_coverage(date,date) from public,anon;
grant execute on function public.rv_attribution_coverage(date,date) to authenticated;
