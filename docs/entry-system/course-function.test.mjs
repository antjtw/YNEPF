// Tests for the course function.  node --experimental-strip-types docs/entry-system/course-function.test.mjs
import assert from "node:assert";
const cf = await import("../../supabase/functions/course/index.ts");

const ENV = { SUPABASE_URL: "https://x.supabase.co", SUPABASE_ANON_KEY: "anon-key", SUPABASE_SERVICE_ROLE_KEY: "service-key", ALLOWED_ORIGIN: "https://www.ynepf.co.uk",
  SITE_URL: "https://www.ynepf.co.uk", STRIPE_SECRET_KEY: "sk_test", RESEND_API_KEY: "re_key", MAIL_FROM: "YNEPF <a@b.c>", NOTIFY_TO: "entries@ynepf.co.uk" };
const env = (o = {}) => ({ get: (k) => ({ ...ENV, ...o })[k] });
const json = (status, body) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
const COURSE = { id: "ev1", name: "Referees course and exam", slug: "referees-course", start_date: "2027-03-06", start_time: "10:00:00", end_time: "16:00:00", venue_name: "Hirst Welfare Centre", venue_address: "Hirst Road", course_settings: { open: true, price_pence: 5000, link_key: "k".repeat(64), note: "Bring a pen." } };

function fake(o = {}) {
  const calls = [];
  const f = async (url, init = {}) => {
    const u = String(url), method = init.method || "GET", body = init.body ? (String(init.body).startsWith("{") || String(init.body).startsWith("[") ? JSON.parse(init.body) : String(init.body)) : null; calls.push({ url: u, method, body, headers: init.headers || {} });
    if (u.endsWith("/rpc/is_entries")) return json(200, o.entries ?? true);
    if (u.endsWith("/auth/v1/user")) return json(200, { email: "sam@ynepf.co.uk" });
    if (u.includes("/rpc/course_info")) return json(200, o.info ?? { ok: true, name: COURSE.name, price_pence: 5000 });
    if (u.includes("/rpc/course_register")) return json(200, o.register ?? { ok: true, id: "reg1", amount_pence: 5000, name: "Ada Lovelace", email: "ada@x.com", course: COURSE.name, slug: COURSE.slug });
    if (u.includes("/rpc/course_attach_session")) return json(200, null);
    if (u.includes("/rpc/course_invited")) return json(200, null);
    if (u.includes("/rpc/course_mark_refunded")) return json(200, o.mark ?? { ok: true, registration: { email: "ada@x.com", full_name: "Ada Lovelace" }, course: { id: "ev1", name: COURSE.name } });
    if (u.includes("/rest/v1/competitions?")) return json(200, o.course === null ? [] : [o.course ?? COURSE]);
    if (u.includes("/rest/v1/course_registrations?id=eq.reg1") && method === "PATCH") return new Response(null, { status: 204 });
    if (u.includes("/rest/v1/course_registrations?id=eq.")) return json(200, o.regRows ?? [{ id: "reg1", event_id: "ev1", status: "paid", amount_pence: 5000, refunded_pence: 0, stripe_payment_intent: "pi_1" }]);
    if (u.endsWith("/v1/checkout/sessions")) return o.stripe ? o.stripe() : json(200, { id: "cs_1", url: "https://checkout.stripe.com/c/cs_1" });
    if (u.endsWith("/v1/refunds")) return o.refund ? o.refund() : json(200, { id: "re_1" });
    if (u.includes("api.resend.com")) return o.mail ? o.mail(JSON.parse(init.body)) : json(200, { id: "m1" });
    throw new Error("unexpected call " + method + " " + u);
  };
  return { f, calls, of: (re) => calls.filter((c) => re.test(c.url)) };
}
const post = (body, o = {}) => new Request("https://x.supabase.co/functions/v1/course", { method: "POST", headers: { origin: "https://www.ynepf.co.uk", "x-forwarded-for": o.ip ?? "1.2.3.4", ...(o.auth === null ? {} : { authorization: o.auth ?? "Bearer user-jwt" }) }, body: JSON.stringify(body) });
const run = async (body, o = {}, e = {}) => { const s = fake(o); const res = await cf.handle(post(body, o), env(e), s.f, 0); return { res, s, body: await res.json().catch(() => null) }; };

// ---- small helpers
assert.deepStrictEqual(cf.parseEmails("Ada@x.com, bo@y.co.uk;\n cy@z.org  ada@x.com <di@w.com>"), { emails: ["ada@x.com", "bo@y.co.uk", "cy@z.org", "di@w.com"], bad: [] }, "any separators, lower case, no repeats");
assert.deepStrictEqual(cf.parseEmails("ok@x.com nope, a@b").bad, ["nope,", "a@b"].map((s) => s.replace(/,$/, "")), "the ones that are not addresses are reported");
assert.strictEqual(cf.courseLink("https://www.ynepf.co.uk/", "ref course", "abc"), "https://www.ynepf.co.uk/course?c=ref%20course&k=abc");
assert.strictEqual(cf.allowTry("t", 2, 0), true); assert.strictEqual(cf.allowTry("t", 2, 1), true); assert.strictEqual(cf.allowTry("t", 2, 2), false, "a third try in the hour is refused"); assert.strictEqual(cf.allowTry("t", 2, 3.6e6 + 5), true, "and allowed again later");
assert.strictEqual(cf.courseTimes("10:00:00", "16:00:00"), "10am to 4pm"); assert.strictEqual(cf.courseTimes("09:30:00", null), "9:30am"); assert.strictEqual(cf.courseTimes(null, null), "");

// ---- info and register are open to people with the link, not to others
let r = await run({ action: "info", slug: "referees-course", key: "k" }, { auth: null });
assert.strictEqual(r.res.status, 200); assert.strictEqual(r.body.ok, true); assert.deepStrictEqual(r.s.of(/course_info/)[0].body, { p_slug: "referees-course", p_key: "k" }, "the key is checked in the database");
r = await run({ action: "info", slug: "x", key: "bad" }, { auth: null, info: { ok: false, error: "not_found" } }); assert.strictEqual(r.res.status, 404, "a wrong key looks like no course");
r = await run({ action: "info", slug: "x", key: "k" }, {}, { ALLOWED_ORIGIN: "https://other.example" }); assert.strictEqual(r.res.status, 403, "only from the website");
assert.strictEqual((await cf.handle(new Request("https://x/y", { method: "GET" }), env(), fake().f, 0)).status, 405);
assert.strictEqual((await cf.handle(new Request("https://x/y", { method: "OPTIONS", headers: {} }), env(), fake().f, 0)).status, 204);

const form = { action: "register", slug: "referees-course", key: "k", email: "Ada@X.com", full_name: "Ada Lovelace", bp_number: "BP1", date_of_birth: "1990-05-01", membership_declared: true };
r = await run(form, { auth: null, ip: "9.9.9.1" });
assert.strictEqual(r.body.ok, true); assert.strictEqual(r.body.url, "https://checkout.stripe.com/c/cs_1");
const rg = r.s.of(/course_register/)[0].body; assert.strictEqual(rg.p.membership_declared, "true"); assert.strictEqual(rg.p.email, "ada@x.com");
const st = r.s.of(/checkout\/sessions/)[0]; assert(st.body.includes("unit_amount%5D=5000") || st.body.includes("unit_amount]=5000") || /unit_amount.*5000/.test(decodeURIComponent(st.body)), "£50 comes from the database, never from the page");
assert(decodeURIComponent(st.body).includes("metadata[course_registration_id]=reg1")); assert.strictEqual(st.headers["idempotency-key"], "course-reg1");
assert(decodeURIComponent(st.body).includes("success_url=https://www.ynepf.co.uk/course?c=referees-course&done=1")); assert.deepStrictEqual(r.s.of(/course_attach_session/)[0].body, { p_id: "reg1", p_session: "cs_1" });
// the body price cannot be set by the visitor
r = await run({ ...form, amount_pence: 1, price_pence: 1 }, { auth: null, ip: "9.9.9.2" }); assert(!/unit_amount%5D=1&|unit_amount\]=1&/.test(r.s.of(/checkout\/sessions/)[0].body));
// a rule says no: the words come back, no Stripe call
r = await run(form, { auth: null, ip: "9.9.9.3", register: { ok: false, error: "under_18", eligible_from: "2028-01-01", exam_date: "2027-03-06" } });
assert.deepStrictEqual([r.res.status, r.body.error, r.body.eligible_from, r.s.of(/checkout\/sessions/).length], [200, "under_18", "2028-01-01", 0]);
r = await run(form, { auth: null, ip: "9.9.9.4", register: { ok: false, error: "not_found" } }); assert.strictEqual(r.res.status, 404);
// Stripe down: the attempt is marked failed and the person is told
r = await run(form, { auth: null, ip: "9.9.9.5", stripe: () => json(500, { error: { message: "down" } }) }); assert.deepStrictEqual([r.res.status, r.body.error], [502, "payment_unavailable"]);
assert.strictEqual(r.s.calls.filter((c) => c.method === "PATCH" && c.body?.status === "failed").length, 1, "the pending registration is marked failed so the place is free");
// slow down: the same address too often
let last; for (let i = 0; i < 7; i++) last = await run({ ...form, email: "spam@x.com" }, { auth: null, ip: "8.8.8." + i }); assert.deepStrictEqual([last.res.status, last.body.error], [429, "slow_down"], "an address is limited to 6 tries an hour");

// ---- the entries team only
for (const a of ["send_invites", "refund"]) {
  r = await run({ action: a }, { auth: null }); assert.strictEqual(r.res.status, 401, a + " with no login");
  r = await run({ action: a }, { auth: "Bearer anon-key" }); assert.strictEqual(r.res.status, 401, a + " with only the public key");
  r = await run({ action: a }, { entries: false }); assert.strictEqual(r.res.status, 401, a + " by someone who is not on the team");
}

// ---- invitations
const inv = { action: "send_invites", event_id: "ev1", emails: "Ada@x.com bo@y.com ada@x.com" };
r = await run(inv); assert.deepStrictEqual([r.res.status, r.body.sent, r.body.failed], [200, 2, []]);
const mails = r.s.of(/resend/); assert.strictEqual(mails.length, 2, "one email each, deduplicated");
assert.deepStrictEqual(mails.map((m) => m.body.to), [["ada@x.com"], ["bo@y.com"]], "each person is the only recipient: nobody sees anyone else's address");
const m0 = mails[0].body; assert(m0.html.includes("/course?c=referees-course&amp;k=" + "k".repeat(64)) || m0.html.includes("/course?c=referees-course&k=" + "k".repeat(64)), "the private link is in the email");
for (const needle of ["6 March 2027", "10am to 4pm", "Hirst Welfare Centre", "£50", "IPF Technical Rules", "powerlifting.sport/rules/codes/info/technical-rules", "laptop or a suitable tablet", "A phone will not be suitable", "18 or over", "two years", "Bring a pen."]) assert(m0.text.includes(needle) || m0.html.includes(needle), "the invitation says: " + needle);
assert(!/chat\.whatsapp/.test(m0.html + m0.text), "no WhatsApp link until they have paid");
assert.deepStrictEqual(r.s.of(/course_invited/)[0].body, { p_event: "ev1", p_n: 2 });
r = await run({ ...inv, emails: "ok@x.com, nope" }); assert.deepStrictEqual([r.res.status, r.body.error, r.body.bad], [400, "bad_emails", ["nope"]]); assert.strictEqual(r.s.of(/resend/).length, 0, "nothing is sent if any address is wrong");
r = await run({ ...inv, emails: "" }); assert.strictEqual(r.body.error, "no_emails");
r = await run({ ...inv, emails: Array.from({ length: 151 }, (_, i) => `p${i}@x.com`).join(" ") }); assert.strictEqual(r.body.error, "too_many");
r = await run(inv, { course: { ...COURSE, course_settings: { ...COURSE.course_settings, link_key: "" } } }); assert.deepStrictEqual([r.res.status, r.body.error], [409, "no_link"]);
r = await run(inv, { course: { ...COURSE, course_settings: { ...COURSE.course_settings, open: false } } }); assert.deepStrictEqual([r.res.status, r.body.error], [409, "not_open"]);
r = await run(inv, { course: null }); assert.strictEqual(r.body.error, "no_course");
let n = 0; r = await run(inv, { mail: () => (++n === 1 ? json(422, { message: "bad" }) : json(200, {})) }); assert.deepStrictEqual([r.body.sent, r.body.failed], [1, ["ada@x.com"]], "one failing address is reported and the rest still go");

// ---- refunds
r = await run({ action: "refund", registration_id: "reg1", reason: "Cannot make it" });
assert.deepStrictEqual([r.res.status, r.body.ok, r.body.recorded], [200, true, true]);
const rf = r.s.of(/v1\/refunds/)[0]; assert(rf.body.includes("payment_intent=pi_1") && rf.body.includes("amount=5000"), "the whole amount left, from the database"); assert.strictEqual(rf.headers["idempotency-key"], "course-refund-reg1", "a double click cannot refund twice");
assert.deepStrictEqual(r.s.of(/course_mark_refunded/)[0].body, { p_id: "reg1", p_pence: 5000, p_by: "sam@ynepf.co.uk", p_reason: "Cannot make it" }, "who did it is recorded");
assert.deepStrictEqual(r.s.of(/resend/).map((m) => m.body.to), [["ada@x.com"], ["entries@ynepf.co.uk"]], "the person and the team are told");
r = await run({ action: "refund", registration_id: "reg1", notify: false }); assert.deepStrictEqual(r.s.of(/resend/).map((m) => m.body.to), [["entries@ynepf.co.uk"]], "the person's email can be turned off");
r = await run({ action: "refund", registration_id: "reg1" }, { regRows: [{ id: "reg1", status: "refunded", amount_pence: 5000, refunded_pence: 5000, stripe_payment_intent: "pi_1" }] }); assert.deepStrictEqual([r.res.status, r.body.error], [409, "not_paid"]);
r = await run({ action: "refund", registration_id: "reg1" }, { regRows: [] }); assert.strictEqual(r.res.status, 404);
r = await run({ action: "refund", registration_id: "reg1" }, { refund: () => json(400, { error: { message: "Charge already refunded" } }) }); assert.deepStrictEqual([r.res.status, r.body.error, r.body.message], [502, "stripe_failed", "Charge already refunded"]); assert.strictEqual(r.s.of(/course_mark_refunded/).length, 0, "nothing is recorded if Stripe refused");
assert.strictEqual((await run({ action: "wat" })).res.status, 400);
console.log("PASS course function: open and team actions, invitations, payment, refunds");
