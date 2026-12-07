/* Phase 27 e2e: free trial — pricing banner, 2-step follow pop-up, one per person/device, admin switch + tick.
 * (harness from phase 26: work record — saved default hours, OT "ไม่มี" + 1–8, ±0.5, night-shift premium, payslip formulas.
 * (was: Phase 24 e2e: Guided tour ("วิธีใช้งานเว็บไซต์") — welcome, spotlight, controls, keyboard, interactive steps,
 * pop-up steps without saving, page changes, resume, help centre, fallbacks, resize, locked plans, no data changes.
 * Run: node tests/e2e/phase24.test.js   (SHOT_DIR=… for screenshots) */
const { chromium } = require("playwright");
const http = require("http"), fs = require("fs"), path = require("path");
const ROOT = path.resolve(__dirname, "../..");
const MOCK = fs.readFileSync(path.join(__dirname, "mock-supabase.js"), "utf8");
const PORT = 8827, BASE = `http://localhost:${PORT}`;
const TOKEN_KEY = "sb-yelkgtddtuugzoyzvqug-auth-token";
const SHOTS = process.env.SHOT_DIR || "/tmp/kfp-shots"; fs.mkdirSync(SHOTS, { recursive: true });
const TYPES = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".json": "application/json", ".svg": "image/svg+xml", ".png": "image/png", ".ico": "image/x-icon" };
const server = http.createServer((req, res) => {
  const p = path.join(ROOT, decodeURIComponent(req.url.split("?")[0]));
  if (!p.startsWith(ROOT) || !fs.existsSync(p) || fs.statSync(p).isDirectory()) { res.writeHead(404); return res.end(); }
  res.writeHead(200, { "Content-Type": (TYPES[path.extname(p)] || "application/octet-stream") + "; charset=utf-8" }); fs.createReadStream(p).pipe(res);
});
let pass = 0, fail = 0;
function ok(c, n) { if (c) { pass++; console.log("  ✓ " + n); } else { fail++; console.log("  ✗ " + n); } }
async function newPage(browser, viewport = { width: 390, height: 844 }) {
  const ctx = await browser.newContext({ viewport, serviceWorkers: "block" });
  const page = await ctx.newPage();
  page.errors = [];
  page.on("pageerror", e => { page.errors.push(e.message); console.log("    [pageerror]", e.message); });
  page.on("dialog", d => { page.errors.push("native dialog: " + d.message()); d.dismiss(); });
  await page.route("**/*", r => {
    const u = r.request().url();
    if (u.includes("@supabase/supabase-js")) return r.fulfill({ contentType: "text/javascript", body: MOCK });
    if (u.startsWith(BASE)) return r.continue();
    return r.abort();
  });
  return page;
}
const member = () => ({ [TOKEN_KEY]: JSON.stringify({ access_token: "at-a@gmail.com", refresh_token: "rt", expires_at: 9999999999, user: { id: "u-real", email: "a@gmail.com", email_confirmed_at: "2026-01-01" } }), "__kfp_auth_user_v1": "u-real" });
async function seed(page, items, session) {
  await page.goto(`${BASE}/manifest.json`);
  await page.evaluate(({ items, session }) => { localStorage.clear(); sessionStorage.clear(); sessionStorage.setItem("kfp_demo", "1");
    Object.entries(items || {}).forEach(([k, v]) => localStorage.setItem(k, v)); Object.entries(session || {}).forEach(([k, v]) => sessionStorage.setItem(k, v)); }, { items, session });
}
const settle = (page, ms = 900) => page.waitForTimeout(ms);
const vis = (page, sel) => page.isVisible(sel).catch(() => false);
const txt = (page, sel) => page.textContent(sel).catch(() => "");
const count = page => txt(page, "#ktCount");
const title = page => txt(page, "#ktTitle");
// ready = not busy and the spring animation of the spotlight has finished
async function stepReady(page) { await page.waitForFunction(() => { const r = document.querySelector(".kt-root"); return r && !r.classList.contains("busy"); }, null, { timeout: 8000 }).catch(() => {}); await settle(page, 700); }
async function next(page) { await page.click(".kt-tip .kt-next"); await stepReady(page); }
// spotlight hugs the element: spot = element rect + padding (8 px)
async function spotOn(page, sel) {
  return page.evaluate(sel => {
    const els = [...document.querySelectorAll(sel)].filter(e => e.getBoundingClientRect().width);
    const spot = document.querySelector(".kt-spot"); if (!els.length || !spot) return false;
    const r = els[0].getBoundingClientRect(), s = spot.getBoundingClientRect();
    return Math.abs(s.left - (r.left - 8)) < 3 && Math.abs(s.top - (r.top - 8)) < 3 && Math.abs(s.width - (r.width + 16)) < 3;
  }, sel);
}
async function tipInside(page) {
  return page.evaluate(() => {
    const t = document.querySelector(".kt-tip").getBoundingClientRect(), bar = document.querySelector(".pn .pn-bar");
    const navTop = bar && bar.getBoundingClientRect().height ? bar.getBoundingClientRect().top : innerHeight;
    return t.left >= 0 && t.right <= innerWidth + 0.5 && t.top >= 0 && t.bottom <= navTop + 1;
  });
}


const calls = (page, name) => page.evaluate(n => JSON.parse(sessionStorage.getItem("__mock_calls") || "[]").filter(c => !n || c.name === n), name);
const other = () => ({ [TOKEN_KEY]: JSON.stringify({ access_token: "at-b@gmail.com", refresh_token: "rt", expires_at: 9999999999, user: { id: "u-other", email: "b@gmail.com", email_confirmed_at: "2026-01-01" } }), "__kfp_auth_user_v1": "u-other" });
const ROW = (i) => `[data-user="00000000-0000-4000-8000-${String(i).padStart(12, "0")}"]`;
async function pricing(page) { await page.goto(`${BASE}/pricing.html`); await settle(page, 1800); }
// follow links open TikTok / Facebook in a new tab: close those tabs right away (no network here)
function closePopups(page) { page.context().on("page", p => p.close().catch(() => {})); }

(async () => {
  await new Promise(r => server.listen(PORT, r));
  const browser = await chromium.launch();

  console.log("T1 guest sees the offer; tapping it asks to sign up");
  let page = await newPage(browser);
  await seed(page, {}, {});
  await pricing(page);
  ok(await vis(page, "#trialBox .ktr-cta"), "banner shown to a guest");
  ok(/ทดลองใช้ Premium ฟรี 7 วัน/.test(await txt(page, "#trialBox")), "says 7 days");
  ok(await page.evaluate(() => { const t = document.getElementById("trialBox"), g = document.getElementById("plans"); return t.compareDocumentPosition(g) & Node.DOCUMENT_POSITION_FOLLOWING && document.querySelector("#plans .plan").id === "free"; }), "sits right above the Free card");
  await page.click("#trialBtn"); await settle(page, 600);
  ok(await vis(page, "#kfpAuthRoot .kfp-auth-panel, #kfpAuthRoot [role=dialog]") || (await txt(page, "#kfpAuthRoot")).includes("ทดลองใช้ Premium"), "sign-up opens with the trial message");
  ok(!(await vis(page, ".ktr-ov")), "no pop-up for a guest");
  await page.screenshot({ path: path.join(SHOTS, "p27_banner.png") });
  await page.close();

  console.log("T2 free member: 2 steps → Premium + celebration");
  page = await newPage(browser); closePopups(page);
  await seed(page, member(), { "__mock_plan_u-real": "free" });
  await pricing(page);
  ok(await vis(page, "#trialBox .ktr-cta"), "banner for a free member");
  await page.screenshot({ path: path.join(SHOTS, "p27_banner_member.png") });
  await page.click("#trialBtn"); await settle(page, 500);
  ok(await vis(page, ".ktr-ov.in"), "pop-up open");
  ok(/กดติดตามทั้ง 2 ช่องทาง/.test(await txt(page, ".ktr-sub")) && /0 \/ 2/.test(await txt(page, ".ktr-msg")), "explains: follow both · 0/2");
  ok(await page.getAttribute('.ktr-step[data-step="tiktok"]', "href") === "https://www.tiktok.com/@jao.oxx?_r=1&_t=ZS-9C1C94MFbuy", "TikTok link");
  ok(await page.getAttribute('.ktr-step[data-step="facebook"]', "href") === "https://www.facebook.com/share/1ESvxwSku2/?mibextid=wwXIfr", "Facebook link");
  ok(await page.getAttribute('.ktr-step[data-step="tiktok"]', "target") === "_blank", "opens outside (app / new tab)");
  await page.screenshot({ path: path.join(SHOTS, "p27_popup0.png") });
  await page.click('.ktr-step[data-step="tiktok"]'); await settle(page, 1300);
  ok(await page.evaluate(() => document.querySelector('.ktr-step[data-step="tiktok"]').classList.contains("done")), "TikTok ticked");
  ok(await page.evaluate(() => getComputedStyle(document.querySelector('.ktr-step[data-step="tiktok"] .ktr-ok')).backgroundColor) === "rgb(61, 220, 151)", "green tick under the logo");
  ok(/1 \/ 2/.test(await txt(page, ".ktr-msg")) && !(await calls(page, "rpc:claim_trial")).length, "1/2 · not claimed yet");
  await page.screenshot({ path: path.join(SHOTS, "p27_popup1.png") });
  // steps survive a reload (back from the TikTok app)
  await pricing(page); await page.click("#trialBtn"); await settle(page, 500);
  ok(await page.evaluate(() => document.querySelector('.ktr-step[data-step="tiktok"]').classList.contains("done")), "tick kept after reload");
  await page.click('.ktr-step[data-step="facebook"]'); await settle(page, 2200);
  const cl = (await calls(page, "rpc:claim_trial"))[0];
  ok(cl && cl.args.p_steps.tiktok && cl.args.p_steps.facebook && /^[A-Za-z0-9_-]{16,64}$/.test(cl.args.p_device) && /^[a-f0-9]{32}$/.test(cl.args.p_fp), "claim_trial(device id, fingerprint, both steps)");
  ok(!(await vis(page, ".ktr-ov")), "pop-up closed");
  ok(await vis(page, ".kfn-ov.trial"), "celebration pop-up");
  ok(/ปลดล็อก Premium ฟรีแล้ว/.test(await txt(page, ".kfn-ov #kfnTitle")) && /FREE TRIAL/.test(await txt(page, ".kfn-eyebrow")) && /ใช้ได้ถึง/.test(await txt(page, ".kfn-until")), "says Premium unlocked, until when");
  await page.screenshot({ path: path.join(SHOTS, "p27_congrats.png") });
  await page.click(".kfn-go"); await settle(page, 700);
  ok(!(await vis(page, "#trialBox .ktr-cta")), "banner gone after claiming");
  ok(await page.evaluate(() => window.kfpPlan.info().plan) === "premium", "plan is Premium now");
  const dev1 = cl.args.p_device;

  console.log("T3 another account on the same phone: no button, ticked automatically");
  await page.evaluate(o => { Object.entries(o).forEach(([k, v]) => localStorage.setItem(k, v)); sessionStorage.setItem("__mock_plan_u-other", "free"); sessionStorage.removeItem("__mock_calls"); }, other());
  await pricing(page);
  const off1 = (await calls(page, "rpc:get_trial_offer")).pop();
  ok(off1 && off1.args.p_device === dev1, "same device id sent for the new account (" + (off1 && off1.args.p_device) + ")");
  ok(!(await vis(page, "#trialBox .ktr-cta")), "no banner");
  ok(await page.evaluate(() => JSON.parse(sessionStorage.getItem("__mock_trial_used") || "{}")["u-other"] === "device_match"), "new account ticked (device match)");
  // signed out on this phone: still hidden
  await page.evaluate(() => { Object.keys(localStorage).filter(k => k.startsWith("sb-") || k === "__kfp_auth_user_v1").forEach(k => localStorage.removeItem(k)); });
  await pricing(page);
  ok(!(await vis(page, "#trialBox .ktr-cta")), "guest on this phone: no banner");
  ok(page.errors.length === 0, "no page errors" + (page.errors.length ? ": " + page.errors.join(" | ") : ""));
  await page.close();

  console.log("T4 off / paying member: no banner");
  page = await newPage(browser);
  await seed(page, member(), { "__mock_plan_u-real": "free", "__mock_trial_days": "0" });
  await pricing(page);
  ok(!(await vis(page, "#trialBox .ktr-cta")), "switched off → hidden");
  await seed(page, member(), { "__mock_plan_u-real": "plus" });
  await pricing(page);
  ok(!(await vis(page, "#trialBox .ktr-cta")), "Plus member → hidden");
  await page.close();

  console.log("T5 error → message + retry button; retry works");
  page = await newPage(browser); closePopups(page);
  await seed(page, member(), { "__mock_plan_u-real": "free", "__mock_trial_fail": "rate_limited" });
  await pricing(page);
  await page.click("#trialBtn"); await settle(page, 400);
  await page.click('.ktr-step[data-step="tiktok"]'); await page.click('.ktr-step[data-step="facebook"]'); await settle(page, 1800);
  ok(/ลองหลายครั้งเกินไป/.test(await txt(page, ".ktr-msg")) && await vis(page, ".ktr-retry"), "friendly error + retry");
  await page.evaluate(() => sessionStorage.removeItem("__mock_trial_fail"));
  await page.click(".ktr-retry"); await settle(page, 1800);
  ok(await vis(page, ".kfn-ov.trial"), "retry → unlocked");
  await page.close();

  console.log("T6 device used (server says so) → final message, banner removed");
  page = await newPage(browser); closePopups(page);
  await seed(page, member(), { "__mock_plan_u-real": "free", "__mock_trial_fail": "device_used" });
  await pricing(page);
  await page.click("#trialBtn"); await settle(page, 400);
  await page.click('.ktr-step[data-step="tiktok"]'); await page.click('.ktr-step[data-step="facebook"]'); await settle(page, 1800);
  ok(/อุปกรณ์นี้เคยใช้สิทธิ์/.test(await txt(page, ".ktr-msg")) && !(await vis(page, ".ktr-retry")), "says device already used, no retry");
  await page.keyboard.press("Escape"); await settle(page, 400);
  ok(!(await vis(page, ".ktr-ov")) && !(await vis(page, "#trialBox .ktr-cta")), "closed with Esc; banner gone");
  await page.close();

  console.log("T7 admin: switch off / 7 / 30 on the prices tab");
  page = await newPage(browser);
  await seed(page, member(), { "__mock_admin_role": "admin" });
  await page.goto(`${BASE}/admin.html#prices`); await settle(page, 1500);
  ok(await vis(page, "#trialCard"), "trial card on the prices tab");
  ok(await page.evaluate(() => document.querySelector("#trialBody").compareDocumentPosition(document.querySelector("#priceBody")) & Node.DOCUMENT_POSITION_FOLLOWING), "above the price list");
  ok(/ฟรี 7 วัน/.test(await txt(page, '.tc-seg button[aria-checked="true"]')), "7 days selected");
  await page.screenshot({ path: path.join(SHOTS, "p27_admin_prices.png") });
  await page.click('[data-trial-days="30"]'); await settle(page, 300);
  ok(await vis(page, "#cf") && (await page.inputValue("#cfReason")).length >= 3, "confirm with a ready reason");
  await page.click("#cfOk"); await settle(page, 900);
  ok((await calls(page, "rpc:admin_set_trial_setting")).pop().args.p_days === 30, "admin_set_trial_setting(30)");
  ok(/ฟรี 30 วัน/.test(await txt(page, '.tc-seg button[aria-checked="true"]')), "30 days now selected");
  await page.click('[data-trial-days="0"]'); await settle(page, 300); await page.click("#cfOk"); await settle(page, 900);
  ok(/ปิด/.test(await txt(page, '.tc-seg button[aria-checked="true"]')), "switched off");

  console.log("T8 admin: tick / un-tick a member");
  await page.goto(`${BASE}/admin.html#users`); await settle(page, 1300);
  await page.click(ROW(4)); await settle(page, 800);
  ok(/ยังไม่ได้รับสิทธิ์ทดลองฟรี/.test(await txt(page, '#userActs [data-act="trial_used"]')), "button: not received yet");
  ok(/ทดลองใช้ฟรี/.test(await txt(page, "#drBody .kv")), "status row in account info");
  await page.click('#userActs [data-act="trial_used"]'); await settle(page, 300);
  ok((await page.inputValue("#cfReason")) === "เคยให้สิทธิ์ทดลองไปแล้วก่อนหน้านี้", "one tap: reason pre-filled");
  await page.click("#cfOk"); await settle(page, 1000);
  let su = (await calls(page, "rpc:admin_set_trial_used")).pop();
  ok(su && su.args.p_used === true && su.args.p_user === "00000000-0000-4000-8000-000000000004", "admin_set_trial_used(true)");
  ok(/ได้รับสิทธิ์ทดลองฟรีแล้ว/.test(await txt(page, '#userActs [data-act="trial_used"]')) && await page.evaluate(() => document.querySelector('#userActs [data-act="trial_used"]').classList.contains("on")), "button ticked (green)");
  await page.screenshot({ path: path.join(SHOTS, "p27_admin_user.png") });
  await page.click('#userActs [data-act="trial_used"]'); await settle(page, 300);
  ok(/ให้ทดลองฟรีได้อีกครั้ง/.test(await txt(page, "#cfTitle")), "un-tick explains: may claim once more");
  await page.click("#cfOk"); await settle(page, 1000);
  su = (await calls(page, "rpc:admin_set_trial_used")).pop();
  ok(su.args.p_used === false && /ยังไม่ได้รับ/.test(await txt(page, '#userActs [data-act="trial_used"]')), "un-ticked");
  ok(page.errors.length === 0, "no page errors" + (page.errors.length ? ": " + page.errors.join(" | ") : ""));
  await page.close();

  console.log("T9 viewer sees the switch but cannot change it");
  page = await newPage(browser);
  await seed(page, member(), { "__mock_admin_role": "viewer" });
  await page.goto(`${BASE}/admin.html#prices`); await settle(page, 1500);
  ok(await page.evaluate(() => [...document.querySelectorAll(".tc-seg button")].every(b => b.disabled)), "switch read-only");
  await page.close();

  console.log("T10 desktop layout");
  page = await newPage(browser, { width: 1280, height: 860 });
  await seed(page, member(), { "__mock_plan_u-real": "free" });
  await pricing(page);
  await page.click("#trialBtn"); await settle(page, 500);
  ok(await page.evaluate(() => { const c = document.querySelector(".ktr-card").getBoundingClientRect(); return c.width <= 440 && c.top >= 0 && c.bottom <= innerHeight; }), "pop-up centred, fits");
  await page.screenshot({ path: path.join(SHOTS, "p27_desktop.png") });
  await page.close();

  await browser.close(); server.close();
  console.log(`Phase 27 e2e: ${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch(e => { console.error(e); process.exit(1); });
