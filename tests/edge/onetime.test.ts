/* Phase 28: one-time 1-month purchase (card / PromptPay) — billing.ts with a FAKE Stripe
 *   - a FAKE Stripe (in-memory, same object shapes as API 2024-06-20, signs webhooks like Stripe)
 *   - the REAL Postgres test database (migrations applied by tests/run-sql-tests.sh)
 * Run: PGHOST=… PGPORT=… PGUSER=postgres npx tsx tests/edge/billing.test.ts
 */
import { execFileSync } from "node:child_process";
import { createHmac, timingSafeEqual } from "node:crypto";
import { createCheckout, HANDLED_EVENTS, processWebhook, type Deps } from "../../supabase/functions/_shared/billing.ts";

// deno-lint-ignore no-explicit-any
type Any = any;
const DB = process.env.KFP_TEST_DB || "kfp_test";
let pass = 0, fail = 0;
function ok(c: unknown, n: string) { if (c) { pass++; console.log("  ✓ " + n); } else { fail++; console.log("  ✗ " + n); } }

/* ------------------------------------------------------------ Postgres */
function sql(q: string, asService = false): string {
  return execFileSync("psql", ["-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-d", DB, "-c",
    (asService ? "select set_config('request.jwt.claims','{\"role\":\"service_role\"}',false); set role service_role; " : "") + q],
    { env: process.env, stdio: ["ignore", "pipe", "pipe"] }).toString().trim().split("\n").pop() || "";
}
const lit = (s: unknown) => s === null || s === undefined ? "null" : "'" + String(s).replace(/'/g, "''") + "'";
const jlit = (o: unknown) => "$kfp$" + JSON.stringify(o) + "$kfp$::jsonb";
// Same contract as supabase.rpc(): named args → our SQL functions (service_role)
const rpcCalls: string[] = [];
const rpc = async (fn: string, a: Record<string, unknown>) => {
  rpcCalls.push(fn);
  let call: string;
  if (fn === "kfp_rate_hit") call = `public.kfp_rate_hit(${lit(a.p_key)}, ${Number(a.p_max)}, ${Number(a.p_window_seconds)})`;
  else if (fn === "kfp_claim_webhook_event") call = `public.kfp_claim_webhook_event(${lit(a.p_event_id)}, ${lit(a.p_type)}, ${jlit(a.p_payload)}, ${lit(a.p_provider ?? "stripe")})`;
  else if (fn === "kfp_admin_role") call = `public.kfp_admin_role(${lit(a.p_uid)}::uuid)`;
  else if (fn === "kfp_finish_webhook_event") call = `public.kfp_finish_webhook_event(${lit(a.p_event_id)}, ${lit(a.p_status)}, ${lit(a.p_error)})`;
  else call = `public.${fn}(${jlit(a.p)})`;
  let out: string;
  try { out = sql(`select coalesce(to_json(${call})::text, 'null')`, true); }
  catch (e) { throw new Error(`${fn}: ${String((e as Any).stderr || e).split("\n").find((l: string) => /ERROR/.test(l)) || e}`); }
  return out ? JSON.parse(out) : null;
};

/* ------------------------------------------------------------ fake Stripe */
const SECRET = "whsec_test_kfp";
function sign(payload: string, t = Math.floor(Date.now() / 1000), secret = SECRET) {
  return `t=${t},v1=${createHmac("sha256", secret).update(`${t}.${payload}`).digest("hex")}`;
}
// Mirrors stripe.webhooks.constructEventAsync (HMAC-SHA256 over "t.payload", 300 s tolerance).
async function verify(raw: string, header: string) {
  const parts = Object.fromEntries(header.split(",").map((p) => p.split("=") as [string, string]));
  const t = Number(parts.t), v1 = parts.v1 || "";
  if (!t || !v1) throw new Error("bad header");
  if (Math.abs(Date.now() / 1000 - t) > 300) throw new Error("timestamp outside tolerance");
  const expect = createHmac("sha256", SECRET).update(`${t}.${raw}`).digest("hex");
  if (expect.length !== v1.length || !timingSafeEqual(Buffer.from(expect), Buffer.from(v1))) throw new Error("signature mismatch");
  return JSON.parse(raw);
}
class NotFound extends Error { statusCode = 404; code = "resource_missing"; }
const clone = <T>(x: T): T => JSON.parse(JSON.stringify(x));
const now = () => Math.floor(Date.now() / 1000);
let seq = 0; const RUN = Date.now().toString(36); const id = (p: string) => `${p}_${RUN}${++seq}`;

const S = {
  customers: new Map<string, Any>(), products: new Map<string, Any>(), prices: new Map<string, Any>(),
  subs: new Map<string, Any>(), invoices: new Map<string, Any>(), charges: new Map<string, Any>(), refunds: [] as Any[],
  calls: [] as Any[],
};
const SESS = new Map<string, Any>(), PIS = new Map<string, Any>();
const stripe = {
  customers: { create: async (p: Any, o: Any) => { S.calls.push(["customers.create", p, o]); const c = { id: id("cus"), ...p }; S.customers.set(c.id, c); return c; } },
  products: {
    retrieve: async (pid: string) => { S.calls.push(["products.retrieve", pid]); if (!S.products.has(pid)) throw new NotFound(); return S.products.get(pid); },
    create: async (p: Any, o: Any) => { S.calls.push(["products.create", p, o]); S.products.set(p.id, p); return p; },
  },
  prices: { create: async (p: Any, o: Any) => { S.calls.push(["prices.create", p, o]); const pr = { id: id("price"), ...p }; S.prices.set(pr.id, pr); return pr; } },
  checkout: { sessions: {
    create: async (p: Any, o: Any) => {
      S.calls.push(["checkout.sessions.create", p, o]); const sid = id("cs_test");
      SESS.set(sid, { id: sid, object: "checkout.session", mode: p.mode, customer: p.customer, client_reference_id: p.client_reference_id,
        metadata: clone(p.metadata), currency: p.line_items?.[0]?.price_data?.currency ?? "thb", amount_total: p.line_items?.[0]?.price_data?.unit_amount ?? null,
        payment_status: "unpaid", status: "open", payment_intent: null, customer_details: { email: "buyer@x.com" } });
      return { id: sid, url: `https://checkout.stripe.com/c/pay/${sid}` }; },
    retrieve: async (sid: string, p: Any) => {
      S.calls.push(["checkout.sessions.retrieve", sid, p]);
      if (!SESS.has(sid)) throw new NotFound();
      const s = clone(SESS.get(sid));
      if (s.payment_intent && p?.expand?.includes("payment_intent.latest_charge")) s.payment_intent = clone(PIS.get(s.payment_intent));
      return s; } } },
  billingPortal: { sessions: { create: async (p: Any) => { S.calls.push(["billingPortal.sessions.create", p]); return { url: `https://billing.stripe.com/p/session/${id("bps")}` }; } } },
  subscriptions: {
    retrieve: async (sid: string) => { if (!S.subs.has(sid)) throw new NotFound(); return clone(S.subs.get(sid)); },
    update: async (sid: string, p: Any, o: Any) => {
      S.calls.push(["subscriptions.update", sid, p, o]);
      if (!S.subs.has(sid)) throw new NotFound();
      const sub = S.subs.get(sid); Object.assign(sub, p); return clone(sub); },
    cancel: async (sid: string, p: Any) => {
      S.calls.push(["subscriptions.cancel", sid, p]);
      if (!S.subs.has(sid)) throw new NotFound();
      const sub = S.subs.get(sid); Object.assign(sub, { status: "canceled", canceled_at: now(), ended_at: now() }); return clone(sub); },
  },
  invoices: { retrieve: async (iid: string, p: Any) => {
    if (!S.invoices.has(iid)) throw new NotFound();
    const inv = clone(S.invoices.get(iid));
    if (p?.expand?.includes("payment_intent") && typeof inv.payment_intent === "string") inv.payment_intent = clone(inv._pi);
    delete inv._pi; return inv; } },
  charges: { retrieve: async (cid: string) => { if (!S.charges.has(cid)) throw new NotFound(); return clone(S.charges.get(cid)); } },
  refunds: { list: async (p: Any) => ({ data: S.refunds.filter((r) => r.charge === p.charge).map(clone) }) },
};
function makeSub(customer: string, priceId: string, status = "active", extra: Any = {}) {
  const pr = S.prices.get(priceId) ?? { id: priceId, currency: "thb", unit_amount: 12900, recurring: { interval: "month" }, metadata: {} };
  const s = { id: id("sub"), object: "subscription", customer, status, currency: pr.currency, cancel_at_period_end: false,
    current_period_start: now(), current_period_end: now() + 30 * 86400, trial_end: null, canceled_at: null, ended_at: null,
    latest_invoice: null, metadata: {}, items: { data: [{ id: id("si"), price: clone(pr) }] }, ...extra };
  S.subs.set(s.id, s); return s;
}
function makeInvoice(sub: Any, status: string, extra: Any = {}) {
  const pr = sub.items.data[0].price, pi = id("pi"), ch = id("ch");
  const inv = { id: id("in"), object: "invoice", customer: sub.customer, subscription: sub.id, currency: pr.currency, status,
    amount_due: pr.unit_amount, amount_paid: status === "paid" ? pr.unit_amount : 0, charge: status === "paid" ? ch : null,
    payment_intent: pi, _pi: { id: pi, latest_charge: ch, last_payment_error: null },
    hosted_invoice_url: `https://invoice.stripe.com/i/${pi}`, invoice_pdf: `https://pay.stripe.com/invoice/${pi}/pdf`,
    status_transitions: { paid_at: status === "paid" ? now() : null }, subscription_details: { metadata: sub.metadata },
    lines: { data: [{ price: clone(pr), subscription: sub.id, period: { start: sub.current_period_start, end: sub.current_period_end } }] }, ...extra };
  S.invoices.set(inv.id, inv);
  if (status === "paid") S.charges.set(ch, { id: ch, currency: pr.currency, amount: pr.unit_amount, amount_refunded: 0, payment_intent: pi, invoice: inv.id });
  return inv;
}
const evt = (type: string, object: Any, eid = id("evt")) => ({ id: eid, object: "event", type, created: now(), livemode: false, data: { object } });
const deps: Deps & { verify: typeof verify } = { stripe, rpc, siteUrl: "https://app.example.com/", verify, now: () => Date.now() };
async function deliver(event: Any, opt: { sig?: string | null; raw?: string } = {}) {
  const raw = opt.raw ?? JSON.stringify(event);
  return processWebhook(raw, opt.sig === undefined ? sign(raw) : opt.sig, deps);
}
const plan = (u: string) => sql(`select plan_id from public.kfp_effective_plan('${u}')`);
const one = (q: string) => sql(q);

// Customer pays on Stripe's page (card or PromptPay QR) → Stripe marks the session paid.
function pay(sid: string, method = "promptpay") {
  const s = SESS.get(sid), pi = id("pi"), ch = id("ch");
  PIS.set(pi, { id: pi, object: "payment_intent", payment_method_types: [method], metadata: s.metadata,
    latest_charge: { id: ch, object: "charge", created: now(), receipt_url: `https://pay.stripe.com/receipts/${ch}`, payment_method_details: { type: method } } });
  S.charges.set(ch, { id: ch, currency: s.currency, amount: s.amount_total, amount_refunded: 0, payment_intent: pi, invoice: null });
  Object.assign(s, { payment_status: "paid", status: "complete", payment_intent: pi });
  return { pi, ch };
}
const lastSession = () => [...S.calls].reverse().find((c) => c[0] === "checkout.sessions.create");

const U = { a: "f2800000-0000-0000-0000-000000000001", b: "f2800000-0000-0000-0000-000000000002", c: "f2800000-0000-0000-0000-000000000003",
            d: "f2800000-0000-0000-0000-000000000004" };
sql(`delete from auth.users where id::text like 'f2800000-%'`);
sql(`delete from public.rate_limits where key ~ '^checkout:f2800000-'`);
sql(`insert into auth.users (id, email, email_confirmed_at) values
  ('${U.a}','once.a.p28@x.com',now()), ('${U.b}','once.b.p28@x.com',now()), ('${U.c}','once.c.p28@x.com',now()), ('${U.d}','once.d.p28@x.com',now())`);

(async () => {
  console.log("O1 validation: one-time is month + THB only");
  let r = await createCheckout({ userId: U.a, plan: "premium", interval: "year", currency: "THB", purchase: "onetime" }, deps);
  ok(r.status === 400, "year → 400");
  r = await createCheckout({ userId: U.a, plan: "premium", interval: "month", currency: "KRW", purchase: "onetime" }, deps);
  ok(r.status === 400, "KRW → 400 (PromptPay is THB only)");
  r = await createCheckout({ userId: U.a, plan: "premium", interval: "month", currency: "THB", purchase: "weekly" }, deps);
  ok(r.status === 400, "unknown purchase type → 400");
  ok(HANDLED_EVENTS.includes("checkout.session.async_payment_succeeded"), "async payment event handled");

  console.log("O2 Checkout session: payment mode, card + PromptPay, DB price, no Stripe Price created");
  S.calls.length = 0;
  r = await createCheckout({ userId: U.a, plan: "premium", interval: "month", currency: "THB", purchase: "onetime" }, deps);
  ok(r.status === 200 && String(r.body.url).startsWith("https://checkout.stripe.com/"), "200 + Checkout URL");
  const dbAmount = Number(one(`select amount_minor from public.plan_prices where active and plan_id='premium' and billing_interval='month' and currency='THB'`));
  let cs = lastSession()![1];
  ok(cs.mode === "payment" && JSON.stringify(cs.payment_method_types) === '["card","promptpay"]', "payment mode, card + PromptPay");
  ok(cs.line_items[0].price_data.unit_amount === dbAmount && cs.line_items[0].price_data.currency === "thb" && cs.line_items[0].price_data.product === "kfp_premium",
     `same price as monthly (${dbAmount} satang), product kfp_premium`);
  ok(!S.calls.some((c) => c[0] === "prices.create"), "no recurring Stripe Price needed");
  ok(cs.metadata.purchase === "onetime" && cs.metadata.user_id === U.a && cs.payment_intent_data.metadata.plan_id === "premium" && !cs.subscription_data, "metadata on session + payment, no subscription");
  ok(cs.success_url.includes("checkout=success&once=1") && cs.cancel_url.includes("once=1"), "return URLs marked once");
  const sidA = [...SESS.keys()].pop()!;

  console.log("O3 webhook: unpaid session gives nothing; paid → 30 days of Premium");
  let res = await deliver(evt("checkout.session.completed", { id: sidA, mode: "payment" }));
  ok(res.status === 200 && plan(U.a) === "free", "unpaid (QR not scanned yet) → still Free");
  pay(sidA, "promptpay");
  res = await deliver(evt("checkout.session.completed", { id: sidA, mode: "payment" }));
  ok(res.status === 200 && plan(U.a) === "premium", "paid → Premium");
  ok(one(`select source from public.kfp_effective_plan('${U.a}')`) === "onetime", "source: one-time");
  ok(one(`select payment_method_type || ':' || purchase_kind || ':' || status || ':' || amount_paid_minor from public.payments where provider_checkout_session_id='${sidA}'`) === `promptpay:onetime:paid:${dbAmount}`, "payment row: PromptPay, one-time, paid");
  ok(one(`select (hosted_invoice_url like 'https://pay.stripe.com/receipts/%')::text from public.payments where provider_checkout_session_id='${sidA}'`) === "true", "Stripe receipt link stored");
  res = await deliver(evt("checkout.session.async_payment_succeeded", { id: sidA, mode: "payment" }));
  ok(res.status === 200 && one(`select count(*) from public.payments where user_id='${U.a}'`) === "1", "the same session again (other event) → no second month");

  console.log("O4 buying again early chains after the current end");
  r = await createCheckout({ userId: U.a, plan: "premium", interval: "month", currency: "THB", purchase: "onetime" }, { ...deps, now: () => Date.now() + 120000 });
  const sidA2 = [...SESS.keys()].pop()!;
  pay(sidA2, "card");
  await deliver(evt("checkout.session.completed", { id: sidA2, mode: "payment" }));
  ok(one(`select round(extract(epoch from max(expires_at) - now()) / 86400)::int from public.user_entitlements where user_id='${U.a}' and reason='onetime' and revoked_at is null`) === "60", "60 days held");

  console.log("O5 cap: more than 6 months ahead is refused");
  sql(`update public.user_entitlements set expires_at = now() + interval '200 days' where user_id='${U.a}' and reason='onetime' and starts_at > now()`);
  r = await createCheckout({ userId: U.a, plan: "premium", interval: "month", currency: "THB", purchase: "onetime" }, { ...deps, now: () => Date.now() + 240000 });
  ok(r.status === 409 && r.body.error === "too_far_ahead", "409 too_far_ahead");
  r = await createCheckout({ userId: U.a, plan: "plus", interval: "month", currency: "THB", purchase: "onetime" }, { ...deps, now: () => Date.now() + 240000 });
  ok(r.status === 409 && r.body.error === "too_far_ahead", "Plus too (Premium time counts)");

  console.log("O6 auto-renewing subscription already covers it → refused; cancelled one → allowed");
  const subB = makeSub("cus_b28", "price_b28", "active", { metadata: { user_id: U.b, plan_id: "premium" } });
  subB.items.data[0].price.metadata = { kfp_plan: "premium" };
  sql(`insert into public.billing_customers (user_id, provider, provider_customer_id) values ('${U.b}','stripe','cus_b28')`);
  await deliver(evt("customer.subscription.created", { id: subB.id }));
  ok(plan(U.b) === "premium", "B subscribes to Premium");
  r = await createCheckout({ userId: U.b, plan: "plus", interval: "month", currency: "THB", purchase: "onetime" }, deps);
  ok(r.status === 409 && r.body.error === "already_subscribed", "Plus once while Premium renews → 409");
  r = await createCheckout({ userId: U.b, plan: "premium", interval: "month", currency: "THB", purchase: "onetime" }, deps);
  ok(r.status === 409, "Premium once while Premium renews → 409");
  subB.cancel_at_period_end = true;
  await deliver(evt("customer.subscription.updated", { id: subB.id }));
  r = await createCheckout({ userId: U.b, plan: "premium", interval: "month", currency: "THB", purchase: "onetime" }, deps);
  ok(r.status === 200, "cancelled (ends at period end) → may buy one month to continue");
  const sidB = [...SESS.keys()].pop()!; pay(sidB, "promptpay");
  await deliver(evt("checkout.session.completed", { id: sidB, mode: "payment" }));
  ok(one(`select (abs(extract(epoch from starts_at - to_timestamp(${subB.current_period_end}))) < 2)::text from public.user_entitlements where user_id='${U.b}' and reason='onetime'`) === "true",
     "one-time month starts when the paid period ends");

  console.log("O7 add-on once; included add-on refused");
  r = await createCheckout({ userId: U.c, plan: "addon_gold", interval: "month", currency: "THB", purchase: "onetime" }, deps);
  ok(r.status === 200 && lastSession()![1].line_items[0].price_data.product === "kfp_addon_gold", "add-on checkout");
  const sidC = [...SESS.keys()].pop()!; pay(sidC, "card");
  await deliver(evt("checkout.session.completed", { id: sidC, mode: "payment" }));
  ok(one(`select count(*) from public.kfp_active_addons('${U.c}') where addon_id='addon_gold' and source='onetime'`) === "1", "gold add-on active for 30 days");
  r = await createCheckout({ userId: U.a, plan: "addon_gold", interval: "month", currency: "THB", purchase: "onetime" }, deps);
  ok(r.status === 409 && r.body.error === "addon_included", "Premium member: gold already included → 409");

  console.log("O8 refund in Stripe → access taken back");
  r = await createCheckout({ userId: U.d, plan: "plus", interval: "month", currency: "THB", purchase: "onetime" }, deps);
  const sidD = [...SESS.keys()].pop()!; const { ch } = pay(sidD, "promptpay");
  await deliver(evt("checkout.session.completed", { id: sidD, mode: "payment" }));
  ok(plan(U.d) === "plus", "D has Plus");
  const charge = S.charges.get(ch); charge.amount_refunded = charge.amount;
  S.refunds.push({ id: id("re"), charge: ch, amount: charge.amount, status: "succeeded", reason: "requested_by_customer" });
  res = await deliver(evt("charge.refunded", { id: ch }));
  ok(res.status === 200 && plan(U.d) === "free", "full refund → back to Free");

  console.log("O9 a subscription checkout is unchanged");
  S.calls.length = 0;
  r = await createCheckout({ userId: U.c, plan: "plus", interval: "month", currency: "THB" }, deps);
  cs = lastSession()![1];
  ok(r.status === 200 && cs.mode === "subscription" && !cs.payment_method_types, "no purchase field → subscription as before");

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
