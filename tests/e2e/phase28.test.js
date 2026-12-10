/* Phase 28 e2e: one-time 1-month purchase (card / PromptPay QR) — pricing page, return page, account page, reminder.
 * Run: node tests/e2e/phase7.test.js */
const { chromium } = require("playwright");
require("./demo-seed");
const http = require("http"), fs = require("fs"), path = require("path");
const ROOT = path.resolve(__dirname, "../..");
const MOCK = fs.readFileSync(path.join(__dirname, "mock-supabase.js"), "utf8");
const PORT = 8828, BASE = `http://localhost:${PORT}`;
const OUT = process.env.SHOT_DIR || "";
const TOKEN_KEY = "sb-yelkgtddtuugzoyzvqug-auth-token";
const server = http.createServer((req, res) => {
  const p = path.join(ROOT, decodeURIComponent(req.url.split("?")[0]));
  if (!p.startsWith(ROOT) || !fs.existsSync(p) || fs.statSync(p).isDirectory()) { res.writeHead(404); return res.end(); }
  const type = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".json": "application/json" }[path.extname(p)] || "application/octet-stream";
  res.writeHead(200, { "Content-Type": type + "; charset=utf-8" }); fs.createReadStream(p).pipe(res);
});
let pass = 0, fail = 0;
function ok(c, n) { if (c) { pass++; console.log("  ✓ " + n); } else { fail++; console.log("  ✗ " + n); } }

// fn: { checkout: {status, body} | "404", portal: {...} }
async function newPage(browser, fn = {}) {
  const ctx = await browser.newContext({ viewport: { width: 400, height: 860 }, serviceWorkers: "block" });
  const page = await ctx.newPage();
  page.fnCalls = [];
  page.on("pageerror", e => { if (!/fetch|Chart|XLSX/i.test(e.message)) console.log("    [pageerror]", e.message); });
  await page.route("**/*", r => {
    const u = r.request().url();
    if (u.includes("@supabase/supabase-js")) return r.fulfill({ contentType: "text/javascript", body: MOCK });
    const m = /\/functions\/v1\/(create-checkout|create-portal)/.exec(u);
    if (m) {
      page.fnCalls.push({ name: m[1], body: r.request().postData(), auth: r.request().headers()["authorization"] });
      const spec = fn[m[1] === "create-checkout" ? "checkout" : "portal"] || { status: 200, body: { url: `${BASE}/manifest.json?stripe=${m[1]}` } };
      if (spec === "404") return r.fulfill({ status: 404, body: "" });
      return r.fulfill({ status: spec.status, contentType: "application/json", body: JSON.stringify(spec.body) });
    }
    if (u.startsWith(BASE)) return r.continue();
    return r.abort();
  });
  return page;
}
async function seed(page, items, session) {
  await page.goto(`${BASE}/manifest.json`);
  await page.evaluate(({ items, session }) => { localStorage.clear(); sessionStorage.clear();
    Object.entries(items || {}).forEach(([k, v]) => localStorage.setItem(k, v)); Object.entries(session || {}).forEach(([k, v]) => sessionStorage.setItem(k, v)); }, { items, session });
}
const member = (email = "a@gmail.com", id = "u-real") => ({ [TOKEN_KEY]: JSON.stringify({ access_token: "at-" + email, refresh_token: "rt", user: { id, email, email_confirmed_at: "2026-01-01" } }), "__kfp_auth_user_v1": id });
async function openPricing(page, qs = "") { await page.goto(`${BASE}/pricing.html${qs}`); await page.waitForSelector("#plans .plan"); await page.waitForTimeout(1300); }
const txt = (page, sel) => page.textContent(sel).catch(() => "");
async function shot(page, name) { if (OUT) await page.screenshot({ path: path.join(OUT, name + ".png") }); }
async function openAccount(page, qs = "") {
  await page.goto(`${BASE}/account.html${qs}`);
  await page.waitForFunction(() => document.getElementById("planCard").getAttribute("aria-busy") === "false", null, { timeout: 8000 }).catch(() => {});
  await page.waitForTimeout(600);
}
const iso = (days) => new Date(Date.now() + days * 86400000).toISOString();
const body = (c) => JSON.parse(c.body);

(async () => {
  await new Promise(r => server.listen(PORT, r));
  const browser = await chromium.launch();
  try {
    console.log("O1 switch to 'buy once': month + THB, QR/card info, green buttons");
    let page = await newPage(browser);
    await seed(page, member(), { "__mock_plan_u-real": "free" });
    await openPricing(page);
    ok(await page.isVisible("#segMode") && !(await page.isVisible("#onceInfo")), "mode switch shown, info hidden by default");
    await page.click('#segCurrency [data-v="KRW"]');
    await page.click('#segMode [data-v="once"]'); await page.waitForTimeout(200);
    ok(!(await page.isVisible("#segInterval")) && !(await page.isVisible("#segCurrency")), "interval + currency switches step aside");
    const info = await txt(page, "#onceInfo");
    ok(await page.isVisible("#onceInfo") && info.includes("30 วัน") && info.includes("QR พร้อมเพย์") && info.includes("บัตร"), "info: 30 days, QR PromptPay + card");
    ok((await txt(page, "#premium .cta")).includes("ซื้อ 1 เดือน · ฿199") && (await txt(page, "#plus .cta")).includes("฿129"), "same price as monthly, in baht (KRW ignored)");
    ok((await txt(page, "#premium .price")).includes("/ 30 วัน") && (await txt(page, "#premium .sub")).includes("ไม่ต่ออายุอัตโนมัติ"), "price per 30 days, no auto-renew");
    ok(await page.$eval("#premium .cta", e => e.classList.contains("once")), "green one-time button");
    await shot(page, "p28-once-mobile");
    await Promise.all([page.waitForURL(/stripe=create-checkout/), page.click("#premium .cta")]);
    let c = page.fnCalls.find(x => x.name === "create-checkout");
    ok(c && body(c).plan === "premium" && body(c).interval === "month" && body(c).currency === "THB" && body(c).purchase === "onetime", "sends purchase: onetime (month, THB)");

    console.log("O2 add-on once");
    page = await newPage(browser);
    await seed(page, member(), { "__mock_plan_u-real": "free" });
    await openPricing(page, "?buy=once");
    ok(await page.$eval('#segMode [data-v="once"]', e => e.classList.contains("on")), "?buy=once opens in one-time mode");
    ok((await txt(page, "#addon_gold .cta")).includes("ซื้อ 1 เดือน") && (await txt(page, "#addon_gold .ap")).includes("/ 30 วัน"), "add-on: buy 1 month");
    await Promise.all([page.waitForURL(/stripe=create-checkout/), page.click("#addon_gold .cta")]);
    c = page.fnCalls.find(x => x.name === "create-checkout");
    ok(c && body(c).plan === "addon_gold" && body(c).purchase === "onetime", "add-on one-time request");

    console.log("O3 holder of a one-time Premium: 'buy another month'; add-on bought once: 'buy another month'");
    page = await newPage(browser);
    await seed(page, member(), { "__mock_plan_u-real": "plus", "__mock_source": "onetime",
      "__mock_addons": JSON.stringify([{ id: "addon_gold", name: "พอร์ตทอง", status: "granted", valid_until: iso(10) }]) });
    await openPricing(page, "?buy=once");
    ok((await txt(page, "#plus .cta")).includes("ซื้อต่ออีก 1 เดือน") && (await txt(page, "#plus .sub")).includes("ต่อจากวันหมดอายุเดิม"), "plus: buy another month (chains)");
    ok((await txt(page, "#premium .cta")).includes("ซื้อ 1 เดือน"), "premium: buy 1 month");
    ok((await txt(page, "#addon_gold .cta")).includes("ซื้อต่ออีก 1 เดือน"), "add-on held once: buy another month");
    await page.click('#segMode [data-v="sub"]'); await page.waitForTimeout(200);
    ok(await page.isVisible("#segInterval") && !(await page.isVisible("#onceInfo")) && !(await txt(page, "#premium .cta")).includes("ซื้อ 1 เดือน"), "back to auto-renew: old buttons");

    console.log("O4 server refusals explained");
    page = await newPage(browser, { checkout: { status: 409, body: { error: "already_subscribed", plan: "premium", status: "active" } } });
    await seed(page, member(), { "__mock_plan_u-real": "premium" });
    await openPricing(page, "?buy=once");
    await page.click("#plus .cta"); await page.waitForTimeout(500);
    ok((await txt(page, "#coStatus")).includes("ต่ออายุอัตโนมัติ") && (await txt(page, "#coStatus")).includes("ยกเลิกการต่ออายุก่อน"), "renewing subscription → cancel auto-renew first");
    page = await newPage(browser, { checkout: { status: 409, body: { error: "too_far_ahead", until: iso(200) } } });
    await seed(page, member(), { "__mock_plan_u-real": "premium", "__mock_source": "onetime" });
    await openPricing(page, "?buy=once");
    await page.click("#premium .cta"); await page.waitForTimeout(500);
    ok((await txt(page, "#coStatus")).includes("6 เดือน"), "too far ahead → up to ~6 months");

    console.log("O5 back from Stripe: waits for the webhook (own payment row), then 'valid until'");
    page = await newPage(browser);
    await seed(page, member(), { "__mock_plan_u-real": "free" });
    await openPricing(page, "?checkout=success&once=1&session_id=cs_test_ABC");
    ok((await txt(page, "#coStatus")).includes("กำลังเปิดสิทธิ์"), "waiting while the webhook is not in");
    await page.evaluate(() => sessionStorage.setItem("__mock_payments_u-real", JSON.stringify([
      { id: "p1", created_at: new Date().toISOString(), plan_id: "premium", period_end: "2027-01-09T08:00:00Z", provider_checkout_session_id: "cs_test_ABC",
        status: "paid", currency: "THB", amount_paid_minor: 19900, amount_due_minor: 19900, amount_refunded_minor: 0, purchase_kind: "onetime", payment_method_type: "promptpay" }])));
    await page.waitForFunction(() => /ชำระเงินสำเร็จ/.test(document.getElementById("coStatus").textContent), null, { timeout: 8000 }).catch(() => {});
    const done = await txt(page, "#coStatus");
    ok(done.includes("ชำระเงินสำเร็จ") && done.includes("Finance Premium") && done.includes("ใช้ได้ถึง") && done.includes("2570"), "success: plan + valid until (Thai date)");
    ok(await page.$eval('#segMode [data-v="once"]', e => e.classList.contains("on")), "page stays in one-time mode");
    page = await newPage(browser);
    await seed(page, member(), { "__mock_plan_u-real": "free" });
    await openPricing(page, "?checkout=cancel&once=1");
    ok((await txt(page, "#coStatus")).includes("ไม่มีการตัดเงิน"), "cancel → nothing charged");

    console.log("O6 subscription checkout unchanged");
    page = await newPage(browser);
    await seed(page, member(), { "__mock_plan_u-real": "free" });
    await openPricing(page);
    await Promise.all([page.waitForURL(/stripe=create-checkout/), page.click("#plus .cta")]);
    c = page.fnCalls.find(x => x.name === "create-checkout");
    ok(c && !("purchase" in body(c)) && (await txt(page, "body")) !== null, "no purchase field for a subscription");

    console.log("O7 account page: one-time Premium (two months chained), add-on once, receipt row");
    page = await newPage(browser);
    const billing = { subscription: null, has_customer: true, open_invoice: null, addons: [],
      grants: [{ plan_id: "premium", reason: "onetime", starts_at: iso(-5), expires_at: iso(25) },
               { plan_id: "premium", reason: "onetime", starts_at: iso(25), expires_at: iso(55) },
               { plan_id: "addon_gold", reason: "onetime", starts_at: iso(-1), expires_at: iso(29) }] };
    await seed(page, member(), { "__mock_plan_u-real": "premium", "__mock_source": "onetime", "__mock_valid_until": iso(25),
      "__mock_billing_u-real": JSON.stringify(billing),
      "__mock_payments_u-real": JSON.stringify([{ id: "p1", created_at: iso(-5), paid_at: iso(-5), plan_id: "premium", billing_interval: null, currency: "THB",
        amount_due_minor: 19900, amount_paid_minor: 19900, amount_refunded_minor: 0, status: "paid", period_start: iso(-5), period_end: iso(25),
        hosted_invoice_url: "https://pay.stripe.com/receipts/x", purchase_kind: "onetime", payment_method_type: "promptpay" }]) });
    await openAccount(page);
    ok((await txt(page, "#planBody")).includes("ซื้อครั้งเดียว · ไม่ต่ออายุ") && (await txt(page, "#planPrice")).includes("ไม่มีการตัดเงินซ้ำ"), "plan card: one-time, no further charges");
    const exp = await txt(page, "#factExpiry");
    ok(/เหลือ 5[45] วัน/.test(exp), "expiry = end of the chained second month (" + exp.replace(/\s+/g, " ").slice(0, 60) + ")");
    ok(await page.isVisible("#alertOnce") && (await page.getAttribute("#buyOnceLink", "href")) === "pricing.html?buy=once#premium", "buy another month → pricing in one-time mode");
    ok((await txt(page, "#addonOnceList")).includes("ซื้อครั้งเดียว") && (await txt(page, "#addonOnceList")).includes("ใช้ได้ถึง"), "add-on bought once listed");
    const hist = await txt(page, "#payList");
    ok(hist.includes("ซื้อครั้งเดียว 30 วัน (QR พร้อมเพย์)") && hist.includes("ใบเสร็จ"), "history: one-time via PromptPay + receipt link");
    await shot(page, "p28-account");

    console.log("O8 reminder 3 days before the end (once a day); none when another month is already bought");
    page = await newPage(browser);
    await seed(page, member(), { "__mock_plan_u-real": "premium", "__mock_source": "onetime", "__mock_valid_until": iso(2),
      "__mock_billing_u-real": JSON.stringify({ subscription: null, addons: [], has_customer: true, grants: [{ plan_id: "premium", reason: "onetime", starts_at: iso(-28), expires_at: iso(2) }] }) });
    await page.goto(`${BASE}/index.html`);
    await page.waitForSelector(".kfn-remind.in", { timeout: 8000 }).catch(() => {});
    const rt = await txt(page, ".kfn-remind");
    ok(rt.includes("Finance Premium") && rt.includes("จะหมดอายุใน 2 วัน"), "toast: ends in 2 days");
    ok((await page.getAttribute(".kfn-rgo", "href")) === "pricing.html?buy=once#premium", "toast → buy another month");
    await shot(page, "p28-remind");
    await page.click(".kfn-rx"); await page.waitForTimeout(400);
    await page.reload(); await page.waitForTimeout(3500);
    ok(!(await page.$(".kfn-remind")), "not again the same day");
    page = await newPage(browser);
    await seed(page, member(), { "__mock_plan_u-real": "premium", "__mock_source": "onetime", "__mock_valid_until": iso(2),
      "__mock_billing_u-real": JSON.stringify({ subscription: null, addons: [], has_customer: true, grants: [
        { plan_id: "premium", reason: "onetime", starts_at: iso(-28), expires_at: iso(2) }, { plan_id: "premium", reason: "onetime", starts_at: iso(2), expires_at: iso(32) }] }) });
    await page.goto(`${BASE}/index.html`); await page.waitForTimeout(3500);
    ok(!(await page.$(".kfn-remind")), "next month already bought → no reminder");
    page = await newPage(browser);
    await seed(page, member(), { "__mock_plan_u-real": "premium", "__mock_valid_until": iso(2) });
    await page.goto(`${BASE}/index.html`); await page.waitForTimeout(3500);
    ok(!(await page.$(".kfn-remind")), "auto-renewing subscription → no reminder");

    console.log("O9 desktop layout");
    page = await newPage(browser);
    await page.setViewportSize({ width: 1280, height: 900 });
    await seed(page, member(), { "__mock_plan_u-real": "free" });
    await openPricing(page, "?buy=once");
    const boxes = await page.$$eval("#plans .plan", els => els.map(e => e.getBoundingClientRect().top));
    ok(boxes.length === 3 && Math.abs(boxes[0] - boxes[2]) < 2, "three cards side by side");
    ok(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), "no horizontal scroll");
    await shot(page, "p28-once-desktop");
  } catch (e) { fail++; console.log("  ✗ crashed:", e.message); }
  await browser.close(); server.close();
  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
