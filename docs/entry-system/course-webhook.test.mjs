// Tests for the course branch of the Stripe webhook.  node --experimental-strip-types docs/entry-system/course-webhook.test.mjs
import assert from "node:assert";
import { createHmac } from "node:crypto";

const ENV = { STRIPE_WEBHOOK_SECRET: "whsec_t", STRIPE_SECRET_KEY: "sk_t", SUPABASE_URL: "https://x.supabase.co", SUPABASE_SERVICE_ROLE_KEY: "svc", RESEND_API_KEY: "re", MAIL_FROM: "YNEPF <a@b.c>", NOTIFY_TO: "team@ynepf.co.uk", SITE_URL: "https://www.ynepf.co.uk" };
let handler; globalThis.Deno = { serve: (h) => { handler = h; }, env: { get: (k) => ENV[k] } };
await import("../../supabase/functions/stripe-webhook/index.ts");
assert(handler, "the webhook registered its handler");

const json = (status, body) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
const BUNDLE = { registration: { id: "reg1", email: "ada@x.com", full_name: "Ada Lovelace", bp_number: "BP1", age_on_day: 36, amount_pence: 5000, refunded_pence: 5000 },
  course: { id: "ev1", name: "Referees course and exam", start_date: "2027-03-06", start_time: "10:00:00", end_time: "16:00:00", venue_name: "Hirst Welfare Centre", venue_address: "Hirst Road", whatsapp_url: "https://chat.whatsapp.com/abc", note: "Bring a pen." } };
function fake(o = {}) {
  const calls = [];
  const f = async (url, init = {}) => {
    const u = String(url), method = init.method || "GET", body = init.body && String(init.body).startsWith("{") ? JSON.parse(init.body) : init.body ?? null; calls.push({ url: u, method, body });
    if (u.includes("/rest/v1/stripe_events?id=eq.")) return method === "GET" ? json(200, o.seen ? [{ id: "x", processed_at: "t" }] : []) : new Response(null, { status: 204 });
    if (u.includes("/rest/v1/stripe_events")) return new Response(null, { status: 201 });
    if (u.includes("/rpc/course_paid")) return json(200, o.paid ?? { ok: true, already: false, ...BUNDLE });
    if (u.includes("/rpc/course_expired")) return json(200, null);
    if (u.includes("/rpc/course_refunded")) return json(200, o.refunded ?? { ok: false, error: "unknown" });
    if (u.includes("/rest/v1/course_registrations?event_id")) return json(200, [{ id: "a" }, { id: "b" }]);
    if (u.includes("/payment_intents/")) return json(200, { latest_charge: { receipt_url: "https://r/1", payment_method_details: { card: { brand: "visa", last4: "4242" } }, balance_transaction: { fee: 120 } } });
    if (u.includes("/rest/v1/payments") || u.includes("/rpc/confirm_entry_payment") || u.includes("/rest/v1/entries")) { calls.at(-1).entryPath = true; return json(200, []); }
    if (u.includes("api.resend.com")) return json(200, { id: "m" });
    if (u.includes("api.stripe.com/v1/refunds")) return json(200, { data: [] });
    throw new Error("unexpected call " + method + " " + u);
  };
  return { f, calls, of: (re) => calls.filter((c) => re.test(c.url)) };
}
async function send(event, o = {}) {
  const s = fake(o), real = globalThis.fetch; globalThis.fetch = s.f;
  try {
    const payload = JSON.stringify(event), t = Math.floor(Date.now() / 1000), sig = createHmac("sha256", ENV.STRIPE_WEBHOOK_SECRET).update(`${t}.${payload}`).digest("hex");
    const res = await handler(new Request("https://x/hook", { method: "POST", headers: { "stripe-signature": `t=${t},v1=${o.badSig ? "00" : sig}` }, body: payload }));
    return { res, s };
  } finally { globalThis.fetch = real; }
}
const paidEvent = (id = "evt_1") => ({ id, type: "checkout.session.completed", data: { object: { id: "cs_1", payment_status: "paid", payment_intent: "pi_1", metadata: { course_registration_id: "reg1" } } } });

// paid: confirmation to the person (with the WhatsApp link) and a note to the team
let r = await send(paidEvent()); assert.strictEqual(r.res.status, 200);
assert.deepStrictEqual(r.s.of(/course_paid/)[0].body, { p_session: "cs_1", p_pi: "pi_1", p_fee: 120, p_brand: "visa", p_last4: "4242", p_receipt: "https://r/1" });
const mails = r.s.of(/resend/); assert.deepStrictEqual(mails.map((m) => m.body.to), [["ada@x.com"], ["team@ynepf.co.uk"]]);
const [toPerson, toTeam] = mails.map((m) => m.body);
for (const needle of ["https://chat.whatsapp.com/abc", "6 March 2027", "10am to 4pm", "Hirst Welfare Centre", "£50", "IPF Technical Rules", "powerlifting.sport/rules/codes/info/technical-rules", "laptop or a suitable tablet", "Bring a pen.", "https://r/1"]) assert((toPerson.html + toPerson.text).includes(needle), "the confirmation has: " + needle);
for (const needle of ["Ada Lovelace", "BP1", "ada@x.com", "36", "membership"]) assert((toTeam.html + toTeam.text).includes(needle), "the team email has: " + needle);
assert(!r.s.calls.some((c) => c.entryPath), "a course payment never touches the competition entry tables");
// the same message again, or a repeat of the payment: nothing is sent twice
r = await send(paidEvent("evt_2"), { paid: { ok: true, already: true } }); assert.deepStrictEqual([r.res.status, r.s.of(/resend/).length], [200, 0], "already paid: no second email");
r = await send(paidEvent("evt_3"), { seen: true }); assert.deepStrictEqual([await r.res.text(), r.s.of(/course_paid/).length], ["already done", 0], "a repeated Stripe delivery is ignored");
r = await send(paidEvent("evt_4"), { paid: { ok: false, error: "unknown" } }); assert.deepStrictEqual([r.res.status, r.s.of(/resend/).length], [200, 0], "an unknown registration sends nothing, and Stripe is told it is fine");
// not paid yet (a delayed payment method): nothing happens
const unpaid = paidEvent("evt_5"); unpaid.data.object.payment_status = "unpaid"; r = await send(unpaid); assert.strictEqual(r.s.of(/course_paid/).length, 0);
// expired
r = await send({ id: "evt_6", type: "checkout.session.expired", data: { object: { id: "cs_1", metadata: { course_registration_id: "reg1" } } } }); assert.deepStrictEqual([r.s.of(/course_expired/)[0].body, r.s.of(/resend/).length], [{ p_session: "cs_1" }, 0]);
// refunds: made in the Stripe dashboard -> the person and the team are told; ours (already recorded) -> nothing more
const refund = (id) => ({ id, type: "charge.refunded", data: { object: { payment_intent: "pi_1", amount_refunded: 5000 } } });
r = await send(refund("evt_7"), { refunded: { ok: true, newly: true, ...BUNDLE } }); assert.deepStrictEqual(r.s.of(/course_refunded/)[0].body, { p_pi: "pi_1", p_total: 5000 });
assert.deepStrictEqual(r.s.of(/resend/).map((m) => m.body.to), [["ada@x.com"], ["team@ynepf.co.uk"]]); assert((r.s.of(/resend/)[1].body.html).includes("Stripe dashboard"));
r = await send(refund("evt_8"), { refunded: { ok: true, newly: false } }); assert.strictEqual(r.s.of(/resend/).length, 0, "our own refund is not announced twice");
// a refund that is not a course payment carries on to the competition code exactly as before
r = await send(refund("evt_9")); assert.deepStrictEqual([r.res.status, r.s.of(/rest\/v1\/payments\?stripe_payment_intent/).length], [200, 1], "competition refunds still take the old path");
// a forged message is refused
r = await send(paidEvent("evt_10"), { badSig: true }); assert.deepStrictEqual([r.res.status, r.s.of(/course_paid/).length], [400, 0]);
console.log("PASS course webhook: paid, repeated, expired, refunded, forged");
