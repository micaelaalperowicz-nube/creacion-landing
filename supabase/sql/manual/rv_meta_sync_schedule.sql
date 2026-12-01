-- =====================================================================
-- Rental Vial · Programación diaria de rv-meta-sync (pg_cron + pg_net + Vault)
-- MANUAL: NO es una migración. Ejecutar solo con autorización, después de:
--   1) aplicar 20261201120000 y 20261201120100,
--   2) desplegar la Edge Function rv-meta-sync (verify_jwt=false),
--   3) cargar los secrets de la función (META_ACCESS_TOKEN, RV_SYNC_SECRET, etc.),
--   4) probar una ejecución manual con dry_run=true y luego sin dry_run.
-- Los valores secretos se cargan en Vault desde el SQL Editor del dashboard por la responsable;
-- nunca se escriben en este archivo, en GitHub ni en el chat.
-- =====================================================================

create extension if not exists pg_cron;
create extension if not exists pg_net;

-- Paso manual en el dashboard (reemplazar <...> ahí, NO acá):
--   select vault.create_secret('<mismo valor que RV_SYNC_SECRET>', 'rv_sync_secret');
--   select vault.create_secret('https://zsnedogmalmxeeoldrsb.supabase.co/functions/v1/rv-meta-sync', 'rv_meta_sync_url');

-- Todos los días 06:15 hora Argentina (09:15 UTC), ventana móvil de 10 días completos.
select cron.schedule(
  'rv-meta-sync-daily',
  '15 9 * * *',
  $$
  select net.http_post(
    url := (select decrypted_secret from vault.decrypted_secrets where name='rv_meta_sync_url'),
    headers := jsonb_build_object(
      'Content-Type','application/json',
      'x-rv-sync-secret',(select decrypted_secret from vault.decrypted_secrets where name='rv_sync_secret')
    ),
    body := '{"triggered_by":"cron","lookback_days":10}'::jsonb,
    timeout_milliseconds := 120000
  );
  $$
);

-- Verificación posterior:
--   select * from cron.job where jobname='rv-meta-sync-daily';
--   select status, date_from, date_to, rows_written, rows_deleted, error from public.meta_sync_runs order by started_at desc limit 5;
-- Desactivar:
--   select cron.unschedule('rv-meta-sync-daily');
