// Pruebas de rv-meta-sync sin red: Meta y Supabase simulados.
// Ejecutar:  node --experimental-strip-types --test supabase/functions/rv-meta-sync/lib.test.ts
// Variables opcionales: RV_FIXTURE (ruta a otro fixture), RV_PAYLOAD_OUT (guarda el payload para probarlo en Postgres).
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { budget, resolveWindow, runSync, safeEqual, transformInsights, type Env } from "./lib.ts";

const here = fileURLToPath(new URL(".", import.meta.url));
const fixturePath = process.env.RV_FIXTURE ?? here + "../../tests/fixtures/meta_synthetic.json";
const fx = JSON.parse(readFileSync(fixturePath, "utf8"));
const ACC: string = fx.account_id ?? fx.insights[0].account_id;
const EXPECTED_TOTAL = Math.round(fx.insights.reduce((s: number, r: any) => s + Number(r.spend), 0) * 100) / 100;
const TOKEN = "TEST_TOKEN_NO_REAL_123";

const env: Env = {
  META_ACCESS_TOKEN: TOKEN, META_AD_ACCOUNT_ID: ACC, META_API_VERSION: "v24.0", META_EXPECTED_CURRENCY: "ARS",
  SUPABASE_URL: "https://example.supabase.co", SUPABASE_SERVICE_ROLE_KEY: "service_test", RV_SYNC_SECRET: "s",
};
// 2026-12-01 02:50 UTC = 2026-11-30 23:50 en Buenos Aires → último día completo: 29/11.
const NOW = new Date("2026-12-01T02:50:00Z");

function mock(opts: { rate429Once?: boolean; account?: Record<string, string>; rows?: any[] } = {}) {
  const calls: { url: string; init?: RequestInit }[] = [];
  const rpc: { fn: string; p: any }[] = [];
  let failed429 = false;
  const rows = opts.rows ?? fx.insights;
  const ok = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status });
  const f = async (input: string | URL | Request, init?: RequestInit) => {
    const url = String(input);
    calls.push({ url, init });
    if (url.startsWith(env.SUPABASE_URL)) {
      const fn = url.split("/rpc/")[1];
      const p = JSON.parse(String(init?.body)).p;
      rpc.push({ fn, p });
      if (fn === "rv_meta_ingest") {
        const t = Math.round(p.insights.reduce((s: number, r: any) => s + r.spend, 0) * 100) / 100;
        return ok({ run_id: "00000000-0000-0000-0000-000000000001", rows_written: p.insights.length, rows_deleted: 0, entities_written: p.entities.length, spend_total: t });
      }
      return ok("00000000-0000-0000-0000-000000000002");
    }
    const u = new URL(url);
    if (opts.rate429Once && !failed429 && u.pathname.endsWith("/insights")) {
      failed429 = true;
      return ok({ error: { code: 17, message: "User request limit reached" } }, 400);
    }
    if (u.pathname.endsWith(`/act_${ACC}`)) return ok(opts.account ?? { account_id: ACC, name: "cuenta test", currency: "ARS", timezone_name: "America/Argentina/Buenos_Aires", account_status: 1 });
    if (u.pathname.endsWith("/insights")) {
      if (u.searchParams.get("after") === "P2") return ok({ data: rows.slice(100) });
      return ok({ data: rows.slice(0, 100), paging: { next: `https://graph.facebook.com/v24.0/act_${ACC}/insights?after=P2` } });
    }
    if (u.pathname.endsWith("/campaigns")) return ok({ data: fx.campaigns });
    if (u.pathname.endsWith("/adsets")) return ok({ data: fx.adsets });
    if (u.pathname.endsWith("/ads")) return ok({ data: fx.ads });
    return ok({ error: { code: 100, message: "ruta no simulada " + u.pathname } }, 400);
  };
  const deps = { fetch: f as typeof fetch, now: () => NOW, sleep: async () => {}, log: () => {} };
  return { calls, rpc, deps };
}

test("ventana por defecto: 10 días completos en hora de Argentina, sin el día en curso", () => {
  assert.deepEqual(resolveWindow({}, NOW, "America/Argentina/Buenos_Aires"), { from: "2026-11-20", to: "2026-11-29" });
  assert.deepEqual(resolveWindow({ date_from: "2026-11-23", date_to: "2026-11-29" }, NOW, "America/Argentina/Buenos_Aires"), { from: "2026-11-23", to: "2026-11-29" });
  assert.deepEqual(resolveWindow({ date_from: "2026-11-23", date_to: "2026-12-05" }, NOW, "America/Argentina/Buenos_Aires").to, "2026-11-29");
  assert.throws(() => resolveWindow({ date_from: "2026-01-01", date_to: "2026-11-29" }, NOW, "UTC"));
  assert.throws(() => resolveWindow({ date_from: "2026-11-30" }, NOW, "America/Argentina/Buenos_Aires"));
});

test("presupuestos: unidades mínimas de Meta → moneda", () => {
  assert.equal(budget("585000", "ARS"), 5850);
  assert.equal(budget("234192", "ARS"), 2341.92);
  assert.equal(budget("3646", "COP"), 3646);
  assert.equal(budget(undefined, "ARS"), null);
});

test("transformInsights rechaza filas de otra cuenta, no diarias o duplicadas", () => {
  const r = fx.insights[0];
  assert.throws(() => transformInsights([{ ...r, account_id: "999999999" }], ACC, "ARS"));
  assert.throws(() => transformInsights([{ ...r, date_stop: "2026-12-31" }], ACC, "ARS"));
  assert.throws(() => transformInsights([r, r], ACC, "ARS"));
  assert.throws(() => transformInsights([{ ...r, account_currency: "USD" }], ACC, "ARS"));
});

test("sincronización completa: pagina, convierte, envía a rv_meta_ingest y verifica el total", async () => {
  const m = mock();
  const out: any = await runSync(env, m.deps, { date_from: "2026-11-23", date_to: "2026-11-29", triggered_by: "test" });
  assert.equal(out.ok, true);
  assert.equal(out.spend_total, EXPECTED_TOTAL);
  const ingest = m.rpc.find((r) => r.fn === "rv_meta_ingest")!.p;
  assert.equal(ingest.insights.length, fx.insights.length);
  assert.equal(ingest.account_id, ACC);
  assert.equal(ingest.currency, "ARS");
  assert.ok(ingest.insights.every((r: any) => r.date >= "2026-11-23" && r.date <= "2026-11-29"));
  const adset = ingest.entities.find((e: any) => e.level === "adset" && e.daily_budget === 5850);
  assert.ok(adset, "presupuesto 585000 → 5850");
  // Seguridad: el token nunca aparece en una URL y viaja en el header.
  assert.ok(m.calls.every((c) => !c.url.includes(TOKEN)));
  assert.ok(m.calls.filter((c) => c.url.includes("graph.facebook.com")).every((c) => (c.init?.headers as any)?.Authorization === `Bearer ${TOKEN}`));
  if (process.env.RV_PAYLOAD_OUT) writeFileSync(process.env.RV_PAYLOAD_OUT, JSON.stringify(ingest));
});

test("reintenta ante límite de uso de Meta (code 17)", async () => {
  const m = mock({ rate429Once: true });
  const out: any = await runSync(env, m.deps, { date_from: "2026-11-23", date_to: "2026-11-29" });
  assert.equal(out.spend_total, EXPECTED_TOTAL);
});

test("aborta si la API devuelve otra cuenta o moneda, sin escribir datos", async () => {
  const m1 = mock({ account: { account_id: "222222222222", currency: "ARS", timezone_name: "UTC" } });
  await assert.rejects(runSync(env, m1.deps, {}));
  assert.equal(m1.rpc.length, 0);
  const m2 = mock({ account: { account_id: ACC, currency: "USD", timezone_name: "UTC" } });
  await assert.rejects(runSync(env, m2.deps, {}));
  assert.equal(m2.rpc.length, 0);
});

test("dry_run no escribe en Supabase", async () => {
  const m = mock();
  const out: any = await runSync(env, m.deps, { date_from: "2026-11-23", date_to: "2026-11-29", dry_run: true });
  assert.equal(out.dry_run, true);
  assert.equal(out.spend_total, EXPECTED_TOTAL);
  assert.equal(m.rpc.length, 0);
});

test("un error de Meta a mitad de la lectura registra el fallo y no ingesta", async () => {
  const bad = [...fx.insights];
  bad[120] = { ...bad[120], ad_id: "no-numerico" };
  const m = mock({ rows: bad });
  await assert.rejects(runSync(env, m.deps, { date_from: "2026-11-23", date_to: "2026-11-29" }));
  assert.deepEqual(m.rpc.map((r) => r.fn), ["rv_meta_log_failure"]);
});

test("safeEqual", () => {
  assert.equal(safeEqual("abc", "abc"), true);
  assert.equal(safeEqual("abc", "abd"), false);
  assert.equal(safeEqual("abc", "ab"), false);
});
