// Rental Vial · rv-meta-sync · lógica pura (sin APIs de Deno) para poder probarla con Node.
// Lee inversión diaria por anuncio desde Meta Marketing API y la entrega a public.rv_meta_ingest.
// Nunca estima ni completa gasto: si Meta no devuelve una fila, no existe.

export type Env = {
  META_ACCESS_TOKEN: string;
  META_AD_ACCOUNT_ID: string;          // 721952596884719 (sin "act_")
  META_API_VERSION: string;            // p.ej. "v24.0" — confirmar la versión vigente al configurar
  META_EXPECTED_CURRENCY?: string;     // por defecto "ARS"
  META_APP_SECRET?: string;            // opcional: activa appsecret_proof
  SUPABASE_URL: string;
  SUPABASE_SERVICE_ROLE_KEY: string;
  RV_SYNC_SECRET: string;
};

export type SyncInput = {
  date_from?: string;
  date_to?: string;
  lookback_days?: number;              // por defecto 10: cubre la ventana de 7 días de clic + margen
  triggered_by?: "cron" | "manual" | "backfill" | "test";
  dry_run?: boolean;
};

export type Deps = {
  fetch: typeof fetch;
  now: () => Date;
  sleep: (ms: number) => Promise<void>;
  hmacSha256Hex?: (key: string, msg: string) => Promise<string>;
  log?: (msg: string, extra?: Record<string, unknown>) => void;
};

const ISO = /^\d{4}-\d{2}-\d{2}$/;
const ID = /^[0-9]{5,25}$/;
const CONV = "onsite_conversion.messaging_conversation_started_7d";
const FIRST_REPLY = "onsite_conversion.messaging_first_reply";
const LINK_CLICK = "link_click";
// Monedas que Meta maneja sin decimales en presupuestos (offset 1). El resto usa offset 100.
const ZERO_DECIMAL = new Set(["CLP", "COP", "CRC", "HUF", "ISK", "IDR", "JPY", "KRW", "PYG", "TWD", "VND"]);
const RETRY_CODES = new Set([1, 2, 4, 17, 32, 341, 613, 80000, 80004]);

export class SyncError extends Error {
  status: number;
  constructor(message: string, status = 500) { super(message); this.status = status; }
}

// ---------- fechas ----------
export function todayInTz(now: Date, timeZone: string): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone, year: "numeric", month: "2-digit", day: "2-digit" }).format(now);
}
export function addDays(iso: string, n: number): string {
  const d = new Date(iso + "T00:00:00Z");
  d.setUTCDate(d.getUTCDate() + n);
  return d.toISOString().slice(0, 10);
}
export function daysBetween(a: string, b: string): number {
  return Math.round((Date.parse(b + "T00:00:00Z") - Date.parse(a + "T00:00:00Z")) / 86400000);
}
/** Ventana de días COMPLETOS en la zona de la cuenta. Nunca incluye el día en curso. */
export function resolveWindow(input: SyncInput, now: Date, timeZone: string): { from: string; to: string } {
  const yesterday = addDays(todayInTz(now, timeZone), -1);
  let to = input.date_to ?? yesterday;
  let from = input.date_from ?? addDays(to, -((input.lookback_days ?? 10) - 1));
  if (!ISO.test(from) || !ISO.test(to)) throw new SyncError("Fechas inválidas (YYYY-MM-DD)", 400);
  if (to > yesterday) to = yesterday;
  if (from > to) throw new SyncError("date_from posterior a date_to (o ventana sin días completos)", 400);
  if (daysBetween(from, to) > 92) throw new SyncError("Ventana máxima: 93 días por ejecución", 400);
  return { from, to };
}

// ---------- transformación ----------
type MetaAction = { action_type: string; value: string };
export type MetaInsightRow = {
  account_id: string; account_currency?: string;
  campaign_id: string; adset_id: string; ad_id: string;
  date_start: string; date_stop: string;
  spend?: string; impressions?: string; reach?: string;
  actions?: MetaAction[];
};

const num = (v: unknown): number => {
  const n = Number(v);
  return Number.isFinite(n) ? n : 0;
};
const actionValue = (actions: MetaAction[] | undefined, type: string): number =>
  Math.round(num(actions?.find((a) => a.action_type === type)?.value));

export function transformInsights(rows: MetaInsightRow[], accountId: string, currency: string) {
  const out = [];
  const seen = new Set<string>();
  for (const r of rows) {
    if (r.date_start !== r.date_stop) throw new SyncError(`Fila no diaria de Meta (${r.date_start}..${r.date_stop})`, 502);
    if (r.account_id !== accountId) throw new SyncError(`Fila de otra cuenta (${r.account_id})`, 502);
    if (r.account_currency && r.account_currency !== currency) throw new SyncError(`Moneda inesperada ${r.account_currency}`, 502);
    if (!ID.test(r.ad_id) || !ID.test(r.adset_id) || !ID.test(r.campaign_id)) throw new SyncError("Fila sin IDs válidos", 502);
    const key = r.ad_id + "|" + r.date_start;
    if (seen.has(key)) throw new SyncError(`Fila duplicada ${key}`, 502);
    seen.add(key);
    out.push({
      account_id: accountId,
      currency,
      date: r.date_start,
      campaign_id: r.campaign_id,
      adset_id: r.adset_id,
      ad_id: r.ad_id,
      spend: Math.round(num(r.spend) * 100) / 100,
      impressions: Math.round(num(r.impressions)),
      reach: r.reach == null ? null : Math.round(num(r.reach)),
      link_clicks: actionValue(r.actions, LINK_CLICK),
      conversations_started: actionValue(r.actions, CONV),
      new_messaging_contacts: actionValue(r.actions, FIRST_REPLY),
      actions: (r.actions ?? []).map((a) => ({ action_type: a.action_type, value: num(a.value) })),
      source: "meta_marketing_api",
    });
  }
  return out;
}

type MetaObj = Record<string, string | undefined>;
export function budget(v: string | undefined, currency: string): number | null {
  if (v == null || v === "" || v === "0") return null;
  const offset = ZERO_DECIMAL.has(currency) ? 1 : 100;
  return Math.round((num(v) / offset) * 100) / 100;
}
export function transformEntities(campaigns: MetaObj[], adsets: MetaObj[], ads: MetaObj[], currency: string) {
  const base = (o: MetaObj) => ({
    id: o.id, name: o.name ?? "(sin nombre)", status: o.status ?? null, effective_status: o.effective_status ?? null,
    created_time: o.created_time ?? null, updated_time: o.updated_time ?? null,
  });
  return [
    ...campaigns.map((c) => ({ ...base(c), level: "campaign", campaign_id: null, adset_id: null, objective: c.objective ?? null,
      optimization_goal: null, destination_type: null, daily_budget: budget(c.daily_budget, currency), lifetime_budget: budget(c.lifetime_budget, currency) })),
    ...adsets.map((s) => ({ ...base(s), level: "adset", campaign_id: s.campaign_id, adset_id: null, objective: null,
      optimization_goal: s.optimization_goal ?? null, destination_type: s.destination_type ?? null,
      daily_budget: budget(s.daily_budget, currency), lifetime_budget: budget(s.lifetime_budget, currency) })),
    ...ads.map((a) => ({ ...base(a), level: "ad", campaign_id: a.campaign_id, adset_id: a.adset_id, objective: null,
      optimization_goal: null, destination_type: null, daily_budget: null, lifetime_budget: null })),
  ].filter((e) => e.id && ID.test(e.id));
}

// ---------- Meta Graph API ----------
const ALL_STATUSES = ["ACTIVE", "PAUSED", "DELETED", "ARCHIVED", "IN_PROCESS", "WITH_ISSUES", "CAMPAIGN_PAUSED",
  "ADSET_PAUSED", "DISAPPROVED", "PENDING_REVIEW", "PREAPPROVED", "PENDING_BILLING_INFO"];

async function graphGet(env: Env, deps: Deps, path: string, params: Record<string, string>): Promise<any> {
  const url = new URL(`https://graph.facebook.com/${env.META_API_VERSION}/${path}`);
  for (const [k, v] of Object.entries(params)) url.searchParams.set(k, v);
  if (env.META_APP_SECRET && deps.hmacSha256Hex) {
    url.searchParams.set("appsecret_proof", await deps.hmacSha256Hex(env.META_APP_SECRET, env.META_ACCESS_TOKEN));
  }
  return graphFetch(env, deps, url.toString());
}

async function graphFetch(env: Env, deps: Deps, url: string): Promise<any> {
  for (let attempt = 1; ; attempt++) {
    // El token viaja en el header, nunca en la URL (evita que quede en logs).
    const res = await deps.fetch(url, { headers: { Authorization: `Bearer ${env.META_ACCESS_TOKEN}` } });
    const body = await res.json().catch(() => ({}));
    if (res.ok && !body.error) return body;
    const code = body?.error?.code;
    const retryable = res.status === 429 || res.status >= 500 || RETRY_CODES.has(code);
    if (!retryable || attempt >= 4) {
      const msg = body?.error?.message ?? `HTTP ${res.status}`;
      throw new SyncError(`Meta API: ${String(msg).slice(0, 300)} (code ${code ?? "-"})`, code === 190 ? 401 : 502);
    }
    deps.log?.("meta_retry", { attempt, status: res.status, code });
    await deps.sleep(2000 * 2 ** (attempt - 1));
  }
}

async function graphAll(env: Env, deps: Deps, path: string, params: Record<string, string>): Promise<any[]> {
  const out: any[] = [];
  let page = await graphGet(env, deps, path, params);
  for (let i = 0; i < 200; i++) {
    out.push(...(page.data ?? []));
    const next: string | undefined = page.paging?.next;
    if (!next) return out;
    page = await graphFetch(env, deps, next);
  }
  throw new SyncError("Paginación de Meta excedió 200 páginas", 502);
}

// ---------- ejecución ----------
export function checkEnv(env: Partial<Env>): asserts env is Env {
  for (const k of ["META_ACCESS_TOKEN", "META_AD_ACCOUNT_ID", "META_API_VERSION", "SUPABASE_URL", "SUPABASE_SERVICE_ROLE_KEY", "RV_SYNC_SECRET"] as const) {
    if (!env[k]) throw new SyncError(`Falta configurar el secret ${k}`, 500);
  }
  if (!ID.test(env.META_AD_ACCOUNT_ID!)) throw new SyncError("META_AD_ACCOUNT_ID inválido (solo dígitos, sin act_)", 500);
  if (!/^v\d+\.\d+$/.test(env.META_API_VERSION!)) throw new SyncError("META_API_VERSION inválida (formato vNN.N)", 500);
}

export function safeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let r = 0;
  for (let i = 0; i < a.length; i++) r |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return r === 0;
}

export async function runSync(env: Env, deps: Deps, input: SyncInput) {
  const acc = env.META_AD_ACCOUNT_ID;
  const expectedCurrency = env.META_EXPECTED_CURRENCY ?? "ARS";
  const triggered_by = input.triggered_by ?? "manual";
  if (!["cron", "manual", "backfill", "test"].includes(triggered_by)) throw new SyncError("triggered_by inválido", 400);

  // 1. Verificar la cuenta antes de leer nada más.
  const account = await graphGet(env, deps, `act_${acc}`, { fields: "account_id,name,currency,timezone_name,account_status" });
  if (account.account_id !== acc) throw new SyncError(`La API devolvió otra cuenta (${account.account_id})`, 502);
  if (account.currency !== expectedCurrency) throw new SyncError(`Moneda de la cuenta ${account.currency} ≠ esperada ${expectedCurrency}`, 502);
  const tz: string = account.timezone_name || "America/Argentina/Buenos_Aires";

  const { from, to } = resolveWindow(input, deps.now(), tz);
  const window = { date_from: from, date_to: to };

  try {
    // 2. Insights diarios por anuncio.
    const rows = await graphAll(env, deps, `act_${acc}/insights`, {
      level: "ad",
      time_increment: "1",
      time_range: JSON.stringify({ since: from, until: to }),
      fields: "account_id,account_currency,campaign_id,adset_id,ad_id,date_start,date_stop,spend,impressions,reach,actions",
      use_unified_attribution_setting: "true",
      limit: "500",
    });
    const insights = transformInsights(rows, acc, account.currency);

    // 3. Catálogo (incluye pausados y archivados para no perder nombres históricos).
    const filt = JSON.stringify([{ field: "effective_status", operator: "IN", value: ALL_STATUSES }]);
    const [campaigns, adsets, ads] = await Promise.all([
      graphAll(env, deps, `act_${acc}/campaigns`, { fields: "id,name,status,effective_status,objective,daily_budget,lifetime_budget,created_time,updated_time", filtering: filt, limit: "500" }),
      graphAll(env, deps, `act_${acc}/adsets`, { fields: "id,name,campaign_id,status,effective_status,optimization_goal,destination_type,daily_budget,lifetime_budget,created_time,updated_time", filtering: filt, limit: "500" }),
      graphAll(env, deps, `act_${acc}/ads`, { fields: "id,name,campaign_id,adset_id,status,effective_status,created_time,updated_time", filtering: filt, limit: "500" }),
    ]);
    const entities = transformEntities(campaigns, adsets, ads, account.currency);

    const payload = {
      account_id: acc, currency: account.currency, timezone_name: tz, ...window,
      api_version: env.META_API_VERSION, triggered_by, entities, insights,
    };
    const spend_total = Math.round(insights.reduce((s, r) => s + r.spend, 0) * 100) / 100;
    if (input.dry_run) {
      return { dry_run: true, account: { id: acc, name: account.name, currency: account.currency, timezone: tz }, ...window,
        rows: insights.length, entities: entities.length, spend_total };
    }

    // 4. Escritura atómica en Supabase (service_role, solo servidor).
    const result = await rpc(env, deps, "rv_meta_ingest", payload);
    const dbTotal = Math.round(Number(result.spend_total) * 100) / 100;
    if (dbTotal !== spend_total) throw new SyncError(`Verificación fallida: Meta ${spend_total} ≠ base ${dbTotal}`, 500);
    return { ok: true, account: { id: acc, name: account.name, currency: account.currency, timezone: tz }, ...window, spend_total, ...result };
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    try {
      await rpc(env, deps, "rv_meta_log_failure", { account_id: acc, ...window, api_version: env.META_API_VERSION, triggered_by, error: msg });
    } catch { /* registrar el fallo es best-effort */ }
    throw e;
  }
}

async function rpc(env: Env, deps: Deps, fn: string, p: unknown): Promise<any> {
  const res = await deps.fetch(`${env.SUPABASE_URL.replace(/\/$/, "")}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: {
      apikey: env.SUPABASE_SERVICE_ROLE_KEY,
      Authorization: `Bearer ${env.SUPABASE_SERVICE_ROLE_KEY}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ p }),
  });
  const body = await res.json().catch(() => null);
  if (!res.ok) throw new SyncError(`Supabase ${fn}: ${JSON.stringify(body)?.slice(0, 300)}`, 502);
  return body;
}
