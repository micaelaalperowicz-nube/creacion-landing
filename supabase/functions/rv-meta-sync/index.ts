// Rental Vial · Edge Function rv-meta-sync (Deno / Supabase Edge Runtime)
// ESTADO: preparada, NO desplegada.
// Desplegar con verify_jwt=false: la autenticación es el header x-rv-sync-secret (RV_SYNC_SECRET).
//
// POST body (todo opcional):
//   { "date_from":"YYYY-MM-DD", "date_to":"YYYY-MM-DD", "lookback_days":10,
//     "triggered_by":"cron|manual|backfill|test", "dry_run":true }
import { checkEnv, runSync, safeEqual, SyncError, type Env, type SyncInput } from "./lib.ts";

async function hmacSha256Hex(key: string, msg: string): Promise<string> {
  const k = await crypto.subtle.importKey("raw", new TextEncoder().encode(key), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("HMAC", k, new TextEncoder().encode(msg));
  return [...new Uint8Array(sig)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method !== "POST") return json(405, { error: "Método no permitido" });
  const env: Partial<Env> = {
    META_ACCESS_TOKEN: Deno.env.get("META_ACCESS_TOKEN"),
    META_AD_ACCOUNT_ID: Deno.env.get("META_AD_ACCOUNT_ID"),
    META_API_VERSION: Deno.env.get("META_API_VERSION"),
    META_EXPECTED_CURRENCY: Deno.env.get("META_EXPECTED_CURRENCY") ?? "ARS",
    META_APP_SECRET: Deno.env.get("META_APP_SECRET") ?? undefined,
    SUPABASE_URL: Deno.env.get("SUPABASE_URL"),
    SUPABASE_SERVICE_ROLE_KEY: Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),
    RV_SYNC_SECRET: Deno.env.get("RV_SYNC_SECRET"),
  };
  try {
    checkEnv(env);
    const provided = req.headers.get("x-rv-sync-secret") ?? "";
    if (!safeEqual(provided, env.RV_SYNC_SECRET)) return json(401, { error: "No autorizado" });
    let input: SyncInput = {};
    try { input = await req.json(); } catch { input = {}; }
    const out = await runSync(env, {
      fetch,
      now: () => new Date(),
      sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
      hmacSha256Hex,
      log: (msg, extra) => console.log(JSON.stringify({ msg, ...extra })),
    }, input);
    console.log(JSON.stringify({ msg: "rv_meta_sync_ok", ...out, entities: undefined }));
    return json(200, out);
  } catch (e) {
    const status = e instanceof SyncError ? e.status : 500;
    const message = e instanceof Error ? e.message : String(e);
    console.error(JSON.stringify({ msg: "rv_meta_sync_error", status, message }));
    return json(status, { error: message });
  }
});
