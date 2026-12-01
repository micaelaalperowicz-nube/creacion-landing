# CRM Rental Vial · Handoff de la integración Meta Ads → CRM

**Rama:** `rental-vial/claude-integracion-meta` (creada desde `rental-vial/crm-panel` @ `7b5d951`)
**Responsable de esta línea de trabajo:** Claude · **Última actualización:** 2026-12-01 (ART)
**Lectores:** la responsable de publicidad, ChatGPT y cualquier asistente que continúe el trabajo.

> ⚠️ **El repositorio es público.** Este archivo no contiene importes de inversión, datos de clientes, tokens ni claves. Los informes con cifras quedan en el Project privado de Claude ("RENTAL VIAL – Marketing, Meta ads e Inteligencia Comercial").

---

## 0. Reglas vigentes (no negociables)

- Trabajar **solo** en esta rama. No tocar `main`, `rental-vial/crm-panel`, `rental-vial/cotizacion-crm` ni ramas de otros clientes.
- **Supabase en modo lectura.** Las migraciones de esta rama **no están aplicadas** y no se aplican sin autorización expresa (primero en branch/staging).
- No modificar campañas, presupuestos, anuncios, la landing publicada ni WhatsApp. **Los anuncios de manipulador activos quedan como están** hasta que se revise su rendimiento.
- No exponer secretos. Los tokens se cargan directamente en el proveedor (Supabase secrets / Vault), nunca en código, chat ni documentos.
- Excluir registros `is_test` de toda métrica. No inventar gasto, IDs ni atribuciones: si falta un dato, el resultado es N/D (`NULL`), nunca 0.
- Antes de tocar archivos de esta rama, revisar `git log` por si otro asistente hizo cambios.

## 1. Estado actual (resumen)

| Componente | Estado |
|---|---|
| Esquema real de Supabase (`zsnedogmalmxeeoldrsb`) | Leído. 9 migraciones aplicadas, ahora **versionadas en `supabase/migrations/`** (copia literal) |
| Fidelidad de la copia | **Verificada por hash** contra producción: columnas, funciones, restricciones y políticas idénticas |
| Migración tablas Meta + atribución (`20261201120000`) | Escrita y probada localmente · **NO aplicada** |
| Migración embudo/costos (`20261201120100`) | Escrita y probada localmente · **NO aplicada** |
| Edge Function `rv-meta-sync` | Escrita y probada con Meta/Supabase simulados · **NO desplegada** |
| Programación diaria (pg_cron) | Script manual en `supabase/sql/manual/` · **NO ejecutado** (pg_cron y pg_net no están instalados) |
| UI del CRM (`crm/app.js`) | **Sin cambios todavía** (fase 2) |
| Token de Meta para automatizar | **Pendiente** (acción de la responsable; ver §7) |

## 2. Archivos de esta rama

```
supabase/migrations/2026113017*_…, 20261201014*_…   ← BASELINE: copia literal de lo aplicado. NO re-ejecutar.
supabase/migrations/20261201120000_rv_meta_ads_insights.sql   ← NUEVA (no aplicada)
supabase/migrations/20261201120100_rv_ads_funnel_metrics.sql  ← NUEVA (no aplicada)
supabase/functions/rv-meta-sync/index.ts      ← entrada Deno (Edge Function)
supabase/functions/rv-meta-sync/lib.ts        ← lógica pura (probada con Node)
supabase/functions/rv-meta-sync/lib.test.ts   ← 9 pruebas (node:test)
supabase/tests/00_local_supabase_stubs.sql    ← simula roles/auth de Supabase SOLO en local
supabase/tests/10_meta_ingest_funnel_test.sql ← 33 verificaciones SQL
supabase/tests/fixtures/meta_synthetic.json   ← datos SINTÉTICOS (IDs/importes ficticios)
supabase/tests/run_local.sh                   ← corre todo
supabase/sql/manual/rv_meta_sync_schedule.sql ← programación diaria (manual, con autorización)
crm/CRM_HANDOFF.md                            ← este archivo
```

## 3. Esquema propuesto (migración `20261201120000`)

| Objeto | Grano / propósito | Quién lee |
|---|---|---|
| `meta_ad_insights_daily` | **cuenta + anuncio + día** (PK). Gasto, moneda, impresiones, alcance diario, clics en el enlace, conversaciones iniciadas, nuevos contactos, `actions` crudas, `sync_run_id` | admin, analyst |
| `meta_entities` | Catálogo de campañas, conjuntos y anuncios: jerarquía, nombre, estado, objetivo, presupuesto (convertido de unidades mínimas) | admin, sales, analyst |
| `meta_sync_runs` | Auditoría de cada sincronización (ventana, filas recibidas/escritas/borradas, error) | admin, analyst |
| `rv_fx_rates` | Tipos de cambio cargados por admin (opcional) para ROAS convertido | admin, analyst (escribe admin) |
| `attribution` (+3 columnas) | `attribution_method` (url_params · ctwa_referral · manual · unknown), `confidence` (high · medium · low), `attributed_by` | sin cambios de permisos |
| `rv_meta_ingest(jsonb)` | Ingesta **atómica e idempotente**: reemplaza la ventana completa (upsert + borra lo que Meta ya no informa). Valida cuenta, moneda, fechas, IDs y duplicados. Solo `service_role` | — |
| `rv_meta_log_failure(jsonb)` | Registra corridas fallidas. Solo `service_role` | — |
| `rv_set_lead_ad(lead, ad_id, confianza)` | Atribución manual por ventas/admin desde el CRM; deriva campaña y conjunto del catálogo; una por oportunidad (corregible) | admin, sales |

**Decisión:** ventas **no** ve inversión ni costos; sí ve el catálogo de anuncios para poder atribuir. El rol `analyst` ve inversión y el embudo **agregado**, pero no datos personales de leads. Se cambia fácil si se decide otra cosa.

## 4. Relación campaign_id / adset_id / ad_id ↔ oportunidades

Una oportunidad puede tener varias filas en `attribution`. La vista privada `rv_private.lead_ad_attribution` elige **una** por oportunidad:

| Prioridad | Método | Origen | Confianza | Estado |
|---|---|---|---|---|
| 1 | `ctwa_referral` | Webhook de WhatsApp Cloud API: `referral.source_id` = **ad_id** + `ctwa_clid` | high | Requiere coexistencia de WhatsApp (pendiente de evaluación y aprobación) |
| 2 | `url_params` | Formulario web: `campaign_id`, `adset_id`, `ad_id` en la URL del anuncio (`{{campaign.id}}`, `{{adset.id}}`, `{{ad.id}}`) | high | Ya captura la landing de prueba. **Hoy ningún anuncio activo lleva a la landing** |
| 3 | `manual` | Carlos/Emi eligen el anuncio en el CRM (`rv_set_lead_ad`) | medium / low | Disponible al aplicar la migración; falta UI (fase 2) |

- Si llega solo `ad_id`, campaña y conjunto se **derivan del catálogo** sincronizado (no se infieren de nombres ni UTM).
- Solo `utm_campaign` (texto) **no** alcanza para atribuir a un ID: queda sin atribución a Meta.
- Las oportunidades sin atribución se cuentan aparte (`rv_attribution_coverage`) para que un CPL bajo no se lea como bueno cuando falta cobertura.

## 5. Métricas (función `rv_ads_funnel(desde, hasta, nivel)`, migración `20261201120100`)

Niveles: `account`, `campaign`, `adset`, `ad`. Acceso: admin y analyst. Fechas: zona `America/Argentina/Buenos_Aires` (igual que la cuenta publicitaria).

| Métrica | Fórmula | Notas |
|---|---|---|
| Cohorte | Oportunidades **no prueba** con `created_at` (hora AR) en el período, atribuidas a una campaña de la cuenta | Un cierre posterior se atribuye a la cohorte de ingreso |
| Gasto | Σ `spend` de `meta_ad_insights_daily` en el período | Fuente única: Meta Marketing API |
| CPL | gasto / leads atribuidos | |
| CPQL | gasto / calificados | Calificado = estado actual **o histórico** en qualified/quoted/followup/won (un perdido después de calificar cuenta) |
| Costo por presupuesto | gasto / presupuestados | Presupuesto sent/accepted o estado quoted/followup/won (actual o histórico) |
| CPA (costo por alquiler) | gasto / alquileres | Alquiler = estado actual `won`. **No distingue cliente nuevo de repetido** (CAC estricto pendiente) |
| Tasa de cierre | alquileres / leads de la cohorte | |
| ROAS misma moneda | ingresos en la moneda del gasto (ARS) / gasto | Ingresos USD se informan aparte (`revenue_usd`), no se suman |
| ROAS convertido | (ARS + USD × tipo de cambio de `rv_fx_rates` a la fecha de cierre) / gasto | Si falta **una** tasa → `NULL` y `fx_complete=false` |
| Denominador 0 o sin gasto | `NULL` (N/D) | Nunca 0 |

Ingresos = importe **acordado** del alquiler (≠ cobrado, ≠ margen).

## 6. Sincronización Meta → Supabase (`rv-meta-sync`)

1. Verifica la cuenta en la API (`account_id` exacto y moneda esperada ARS); si no coincide, aborta sin escribir.
2. Lee insights `level=ad`, `time_increment=1`, `use_unified_attribution_setting=true`, ventana de **días completos** en la zona de la cuenta (por defecto los últimos 10, para recoger correcciones de la ventana de 7 días de clic).
3. Lee el catálogo de campañas, conjuntos y anuncios, incluidos pausados y archivados.
4. Llama a `rv_meta_ingest` (transacción única) y **verifica** que el total guardado sea igual al recibido.
5. Si falla, registra la corrida en `meta_sync_runs` con el error.
- El token viaja en el header `Authorization`, nunca en la URL. Reintentos con espera ante límites de uso (códigos 4, 17, 32, 613, 80004, HTTP 429 o 5xx).
- La invocación requiere el header `x-rv-sync-secret` (desplegar con `verify_jwt=false`). Con `dry_run:true` lee Meta y devuelve totales sin escribir.

**Secrets de la función** (se cargan en Supabase → Edge Functions → Secrets, por la responsable):
`META_ACCESS_TOKEN`, `META_AD_ACCOUNT_ID=721952596884719`, `META_API_VERSION` (confirmar la versión vigente de la Graph API), `META_EXPECTED_CURRENCY=ARS`, `RV_SYNC_SECRET` (aleatorio), opcional `META_APP_SECRET` (activa `appsecret_proof`). `SUPABASE_URL` y `SUPABASE_SERVICE_ROLE_KEY` los provee Supabase.

## 7. ¿Alcanza la conexión MCP de Claude con Meta? → Para automatizar, **no**

- El conector MCP de Meta funciona **dentro de una conversación con Claude**, con la autorización de la usuaria. Sirvió para auditar y validar (solo lectura), pero su credencial no se puede exportar ni usar desde Supabase, y no corre sola.
- Para la sincronización diaria hace falta un **token independiente**: un **usuario del sistema** del Business Manager `rentalvialok`, con una app que tenga Marketing API, permiso **`ads_read`** únicamente, y acceso **solo** a la cuenta `721952596884719`. Token sin vencimiento o con renovación planificada.
- Alternativa provisoria (no recomendada para producción): una tarea programada de Claude que lea Meta por MCP y escriba en Supabase. Depende de la sesión, requiere darle escritura en Supabase y es menos auditable.

## 8. Pruebas realizadas (2026-12-01, todas en local; nada en Supabase)

- **Fidelidad del baseline**: hash de columnas, 6 funciones, 64 restricciones y políticas → **idéntico** a producción.
- **Edge Function** (`lib.test.ts`, 9/9): ventana de días completos en hora AR, conversión de presupuestos, rechazo de filas de otra cuenta/moneda/no diarias/duplicadas, paginación, reintento ante límite, aborto sin escritura si la cuenta o moneda no coinciden, `dry_run`, token nunca en URL, registro de fallo.
- **SQL** (`10_meta_ingest_funnel_test.sql`, 33/33): ingesta, idempotencia, borrado de filas que Meta deja de informar, rechazo de datos inválidos sin alterar lo guardado, permisos por rol (ventas, analista, anon), atribución manual, embudo completo con 5 oportunidades ficticias (incluye prueba excluida, lead sin atribución, cierre en USD con y sin tipo de cambio y corte de cohorte por hora AR).
- **Validación con datos reales** (23–29/11/2026, leídos por MCP en solo lectura; **no se suben al repo**): 154 filas anuncio-día; el total y los subtotales por las 2 campañas y los 7 conjuntos, más las conversaciones, coinciden **al centavo** con lo informado por Meta.
- Cómo repetirlas: `PGHOST=… PGPORT=… PGUSER=… bash supabase/tests/run_local.sh`.

## 9. Hallazgos del esquema existente (no corregidos; requieren decisión)

1. Desde `rv_commercial_workflow`, la política `rv_team_update` ya no exige `not is_test`: ventas puede editar registros de prueba (antes no). Bajo riesgo, pero conviene restaurarlo.
2. El rol `analyst` existe pero no tiene permiso de lectura sobre ninguna tabla comercial. Con esta rama podría ver inversión y el embudo agregado.
3. `public.rv_track_status()` quedó sin uso (el trigger usa `rv_private.track_status`). Se puede eliminar.
4. `attribution` admite varias filas por oportunidad (no hay restricción única). Se resuelve con la vista de prioridad (§4), pero el CRM actual muestra todas.
5. `rv_submit_quote` no guarda `fbc`, `fbp` ni `ctwa_clid` aunque existan las columnas, y la landing no los envía. Necesarios para CAPI.
6. `pg_cron` y `pg_net` no están instalados: hacen falta para la programación diaria.
7. El CRM carga un máximo de 500 oportunidades y calcula en el navegador. El embudo nuevo calcula en la base, sin ese límite.

## 10. Pendientes y próximos pasos

| # | Tarea | Responsable | Bloqueo |
|---|---|---|---|
| P1 | Crear usuario del sistema + token `ads_read` (cuenta 721952596884719) y cargarlo como secret en Supabase | Responsable de publicidad | — |
| P2 | Autorizar la aplicación de `20261201120000` y `20261201120100` en un **branch de Supabase** (staging) | Responsable | — |
| P3 | Desplegar `rv-meta-sync` en staging, ejecutar `dry_run` y luego una ingesta de 30 días; comparar contra Ads Manager | Claude | P1, P2 |
| P4 | Fase 2 del CRM (`crm/app.js`): panel de inversión y embudo por campaña/anuncio con N/D explícito, y selector "anuncio de origen" (`rv_set_lead_ad`) | Claude | P2 |
| P5 | Programación diaria (`supabase/sql/manual/rv_meta_sync_schedule.sql`) | Claude, con autorización | P3 |
| P6 | Landing: capturar y persistir `_fbc`/`_fbp`; ampliar `rv_submit_quote` | Por definir | Autorización (rama cotizacion-crm) |
| P7 | Evaluar coexistencia de WhatsApp (sin migrar ni desconectar el número) para `ctwa_referral` | Por definir | Aprobación expresa |
| P8 | Decidir sobre los hallazgos §9 (1 a 3) | Responsable | — |
| P9 | Revisar el rendimiento de los anuncios de manipulador activos y decidir | Responsable + Claude | No modificar hasta decisión |

## 11. Registro de commits

| Fecha | Commit | Autor | Descripción |
|---|---|---|---|
| 2026-11-30 | `7b5d951` | (base) | Punto de partida: `rental-vial/crm-panel` |
| 2026-12-01 | _ver `git log`_ | Claude | Baseline de migraciones + integración Meta (migraciones, Edge Function, pruebas, handoff) |
