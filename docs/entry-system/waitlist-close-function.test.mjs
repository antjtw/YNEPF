// Tests for the "waiting list closed" step of the waitlist function.  node --experimental-strip-types docs/entry-system/waitlist-close-function.test.mjs
import assert from "node:assert";
const ENV = { SUPABASE_URL: "https://x.supabase.co", SUPABASE_ANON_KEY: "anon", SUPABASE_SERVICE_ROLE_KEY: "svc", RESEND_API_KEY: "re", MAIL_FROM: "YNEPF <a@b.c>", NOTIFY_TO: "team@ynepf.co.uk", SITE_URL: "https://www.ynepf.co.uk", CRON_SECRET: "s3", ALLOWED_ORIGIN: "*" };
let handler; globalThis.Deno = { serve: (h) => { handler = h; }, env: { get: (k) => ENV[k] } };
const m = await import("../../supabase/functions/waitlist/index.ts");
assert(handler, "handler registered");
const json = (s, b) => new Response(JSON.stringify(b), { status: s, headers: { "content-type": "application/json" } });
const C = "44444444-4444-4444-4444-444444444444";
const PEOPLE = [{ waiting_id: "w1", email: "ann@x.com", name: "Ann Lifter", had_offer: true }, { waiting_id: "w2", email: "bea@x.com", name: "Bea", had_offer: false }, { waiting_id: "w3", email: "cat@x.com", name: "Cat", had_offer: false }];
function fake(o = {}) {
  const calls = [];
  const f = async (url, init = {}) => {
    const u = String(url), body = init.body && String(init.body).startsWith("{") ? JSON.parse(init.body) : null; calls.push({ url: u, body });
    if (u.includes("/rpc/waitlist_competitions")) return json(200, [C]);
    if (u.includes("/rpc/waitlist_close_pending")) return json(200, o.pending ?? [C]);
    if (u.includes("/rpc/waitlist_close_info")) return json(200, o.info ?? { people: PEOPLE, open_now: [{ name: "April Open", slug: "april-open", date: "2027-04-10", closes: "2027-03-20T12:00:00Z", url: "/enter?c=april-open" }, { name: "External Meet", slug: "ext", date: "2027-05-01", closes: null, url: "https://other.example/enter" }], next_opening: { name: "June Classic", slug: "june-classic", date: "2027-06-12", opens: "2027-04-01T09:00:00Z" } });
    if (u.includes("/rpc/waitlist_close_apply")) return json(200, 1);
    if (u.includes("/rpc/waitlist_sweep") || u.includes("/rpc/waitlist_candidates")) return json(200, []);
    if (u.includes("/rest/v1/competitions?id=eq.")) return json(200, [{ id: C, name: "March Open", slug: "march-open", start_date: "2027-03-13", entry_opens: null }]);
    if (u.includes("api.resend.com")) return o.mail ? o.mail(body) : json(200, { id: "m" });
    return json(200, []);
  };
  return { f, calls, of: (re) => calls.filter((c) => re.test(c.url)) };
}
async function run(o = {}, body = { action: "run", competition_id: C }) {
  const s = fake(o), real = globalThis.fetch; globalThis.fetch = s.f;
  try { const res = await handler(new Request("https://x/waitlist", { method: "POST", headers: { "x-cron-secret": "s3", "content-type": "application/json" }, body: JSON.stringify(body) })); return { res, out: await res.json(), s }; } finally { globalThis.fetch = real; }
}

let r = await run();
assert.strictEqual(r.res.status, 200); assert.strictEqual(r.out.waitlistClosed, 3);
const mails = r.s.of(/resend/).map((c) => c.body);
assert.deepStrictEqual(mails.map((x) => x.to), [["ann@x.com"], ["bea@x.com"], ["cat@x.com"], ["team@ynepf.co.uk"]].map((x) => x), "each person is emailed on their own, then the team");
const ann = mails[0], bea = mails[1], both = (x) => x.html + x.text;
assert.strictEqual(ann.subject, "Entries have closed: March Open");
for (const needle of ["Sorry, a place did not come up this time", "Hi Ann Lifter", "March Open", "13 March 2027", "April Open", "https://www.ynepf.co.uk/enter?c=april-open", "20 March 2027", "https://other.example/enter", "June Classic", "12 June 2027", "1 April 2027", "See the calendar"]) assert(both(ann).includes(needle), "the email says: " + needle);
assert(both(ann).includes("cancelled now that entries have closed"), "a person who held an offer is told it is cancelled"); assert(!both(bea).includes("cancelled now that entries have closed"), "others are not told about an offer they never had");
assert(!/&lt;a |<a class="lnk" href="[^"]*" target="_blank" style="[^"]*">[^<]*<\/a>, 10/.test(ann.text) && !ann.html.includes("&lt;a"), "links are real links, not shown as code");
assert(!/gone to the next person|join the waiting list again/i.test(both(ann)), "no wrong wording");
assert.deepStrictEqual(r.s.of(/waitlist_close_apply/)[0].body, { c: C, ids: ["w1", "w2", "w3"] });
const note = mails[3]; assert.strictEqual(note.subject, "Waiting list closed: March Open"); assert(both(note).includes("3 people") && both(note).includes("1 pending offer was cancelled") && both(note).includes(`/admin/#competitions/${C}/waiting`), "the team note: " + note.text.slice(0, 200));
// a failed email: that person is not closed, and is tried again next time
let n = 0; r = await run({ mail: (b) => (b.to[0] === "bea@x.com" ? json(422, { message: "bad" }) : json(200, {})) });
assert.deepStrictEqual(r.s.of(/waitlist_close_apply/)[0].body.ids, ["w1", "w3"], "only the people who were told are closed"); assert.strictEqual(r.out.failed, 1); assert(both(r.s.of(/resend/).at(-1).body).includes("1 could not be emailed and will be tried again"));
// nothing to do
r = await run({ pending: [] }); assert.deepStrictEqual([r.s.of(/resend/).length, r.s.of(/close_apply/).length, r.out.waitlistClosed], [0, 0, 0], "no closed lists: no emails");
r = await run({ info: { people: [], open_now: [], next_opening: null } }); assert.strictEqual(r.s.of(/resend/).length, 0, "nobody to tell: no emails, no team note");
// nothing else open and nothing coming up: still a clear email
r = await run({ info: { people: [PEOPLE[1]], open_now: [], next_opening: null } }); const lone = r.s.of(/resend/)[0].body; assert(both(lone).includes("We will announce more competitions on the calendar soon.") && both(lone).includes("See the calendar"));
// not for the wrong competition
r = await run({ pending: ["99999999-9999-9999-9999-999999999999"] }); assert.strictEqual(r.s.of(/resend/).length, 0, "asked about one competition, only that one is processed");
// the cron (no competition) does it too
r = await run({}, { action: "run" }); assert.strictEqual(r.out.waitlistClosed, 3, "the scheduled check does it as well");
// a visitor cannot trigger it
{ const s = fake(), real = globalThis.fetch; globalThis.fetch = s.f; try { const res = await handler(new Request("https://x/waitlist", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ action: "run" }) })); assert.strictEqual(res.status, 401); assert.strictEqual(s.of(/close_info/).length, 0); } finally { globalThis.fetch = real; } }
console.log("PASS waiting list close-out function: emails, cancel, failures retried, cron, locked");
