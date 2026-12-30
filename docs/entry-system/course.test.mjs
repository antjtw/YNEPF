// Tests for paid course registrations (section 30 of entry-system.sql).  node docs/entry-system/course.test.mjs
import { PGlite } from "../../node_modules/@electric-sql/pglite/dist/index.js";
import fs from "node:fs";
import assert from "node:assert";
const db = new PGlite();
await db.exec(`create role anon nologin; create role authenticated nologin; create role service_role nologin; create schema auth;
 create table auth.users (id uuid primary key default gen_random_uuid(), email text, email_confirmed_at timestamptz, raw_user_meta_data jsonb default '{}');
 create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('request.uid', true),'')::uuid $$;`);
for (const f of ["schema.sql", "entry-system.sql"]) await db.exec(fs.readFileSync(new URL("../../supabase/" + f, import.meta.url), "utf8"));
await db.exec(fs.readFileSync(new URL("../referee-course.sql", import.meta.url), "utf8"));   // the standalone patch can be run again on top, harmlessly
await db.exec(fs.readFileSync(new URL("../referee-course.sql", import.meta.url), "utf8"));
const q = async (sql, params) => (await db.query(sql, params)).rows;
const one = async (sql, params) => (await q(sql, params))[0];
const j = async (sql, params) => (await one(sql, params)).r;           // a function that returns jsonb, as { r }

const daysAhead = (n) => { const d = new Date(Date.now() + n * 864e5); return d.toISOString().slice(0, 10); };
const event = (await one(`insert into public.competitions (name, kind, start_date, start_time, venue_name, venue_address) values ('Referees course and exam', 'event', $1, '10:00', 'Hirst Welfare Centre', 'Hirst Road') returning id, slug`, [daysAhead(40)]));
const E = event.id, SLUG = event.slug;
const regs = () => q("select status, email, bp_number, full_name, age_on_day from public.course_registrations order by created_at");

// ---- the private link: only the entries team can make one
await assert.rejects(() => q("select public.course_link_new($1)", [E]), /forbidden/, "nobody signed in cannot make a link");
const uid = (await one(`insert into auth.users (email, email_confirmed_at) values ('team@x.com', now()) returning id`)).id;
await db.exec(`insert into public.editors (email, role) values ('team@x.com', 'entries')`);
await db.exec(`select set_config('request.uid', '${uid}', false)`);
const key1 = (await one("select public.course_link_new($1) k", [E])).k;
assert(/^[0-9a-f]{64}$/.test(key1), "a 64 character secret: " + key1);
assert.strictEqual((await one("select public.course_info($1, $2) r", [SLUG, "wrong"])).r.ok, false, "a wrong key looks like no course");
assert.strictEqual((await one("select public.course_info('nope', $1) r", [key1])).r.error, "not_found");
let info = (await one("select public.course_info($1, $2) r", [SLUG, key1])).r;
assert.strictEqual(info.ok, true); assert.strictEqual(info.open, false, "not open until it is switched on"); assert.strictEqual(info.price_pence, 5000, "£50 by default"); assert.strictEqual(info.name, "Referees course and exam");
const key2 = (await one("select public.course_link_new($1) k", [E])).k;
assert.notStrictEqual(key1, key2); assert.strictEqual((await one("select public.course_info($1, $2) r", [SLUG, key1])).r.ok, false, "a new link cancels the old one");
await db.exec(`select set_config('request.uid', '', false)`);
const KEY = key2;
await db.exec(`update public.course_settings set open = true, whatsapp_url = 'https://chat.whatsapp.com/abc', note = 'Bring a pen.' where event_id = '${E}'`);
assert.strictEqual((await one("select public.course_info($1, $2) r", [SLUG, KEY])).r.open, true);

// ---- registering
const reg = (o = {}, key = KEY) => one("select public.course_register($1, $2, $3::jsonb) r", [SLUG, key, JSON.stringify({ email: "Ada@Example.com", full_name: "ada lovelace", bp_number: "bp 12345", date_of_birth: "1990-05-01", membership_declared: "true", ...o })]).then((x) => x.r);
assert.strictEqual((await reg({}, "wrong")).error, "not_found", "no registering without the key");
for (const [bad, err] of [[{ full_name: "  " }, "invalid_name"], [{ email: "nope" }, "invalid_email"], [{ bp_number: "x" }, "invalid_bp_number"], [{ date_of_birth: "31/02/1990" }, "invalid_dob"], [{ date_of_birth: "" }, "invalid_dob"],
  [{ date_of_birth: daysAhead(5) }, "invalid_dob"], [{ membership_declared: "false" }, "membership_not_confirmed"], [{ membership_declared: undefined }, "membership_not_confirmed"]]) {
  assert.strictEqual((await reg(bad)).error, err, JSON.stringify(bad) + " -> " + err);
}
// 18 on the day of the exam: the day before the 18th birthday fails, the birthday itself passes
const exam = new Date(daysAhead(40) + "T00:00:00Z"), dobOn = (years, shiftDays = 0) => { const d = new Date(exam); d.setUTCFullYear(d.getUTCFullYear() - years); d.setUTCDate(d.getUTCDate() + shiftDays); return d.toISOString().slice(0, 10); };
let r = await reg({ date_of_birth: dobOn(18, 1), email: "young@x.com", bp_number: "BP777" });
assert.strictEqual(r.error, "under_18", "one day short of 18 on the exam day"); assert.strictEqual(r.eligible_from, dobOn(18, 1).replace(/^\d{4}/, (y) => String(+y + 18)), "and it says when they will be old enough");
r = await reg({ date_of_birth: dobOn(18), email: "eighteen@x.com", bp_number: "BP18" }); assert.strictEqual(r.ok, true, "exactly 18 on the day is allowed: " + JSON.stringify(r));
assert.strictEqual((await one("select age_on_day from public.course_registrations where email = 'eighteen@x.com'")).age_on_day, 18);
await db.exec(`delete from public.course_registrations`);
r = await reg(); assert.strictEqual(r.ok, true); assert.strictEqual(r.amount_pence, 5000); assert.strictEqual(r.name, "Ada Lovelace", "the name is tidied");
let row = (await regs())[0]; assert.deepStrictEqual([row.status, row.email, row.bp_number, row.full_name, row.age_on_day], ["pending", "ada@example.com", "BP12345", "Ada Lovelace", 36], "email lower case, membership number upper case with spaces removed");
const id1 = r.id;
// a second try by the same person replaces the unfinished first
r = await reg(); assert.strictEqual(r.ok, true); let all = await regs(); assert.deepStrictEqual(all.map((x) => x.status), ["expired", "pending"], "an unfinished attempt is expired, not duplicated");
const id2 = r.id;

// ---- paying
await db.query("select public.course_attach_session($1, 'cs_1')", [id2]);
let paid = (await one("select public.course_paid('cs_1', 'pi_1', 120, 'visa', '4242', 'https://r/1') r")).r;
assert.strictEqual(paid.ok, true); assert.strictEqual(paid.already, false);
assert.strictEqual(paid.course.whatsapp_url, "https://chat.whatsapp.com/abc", "the confirmation carries the WhatsApp link"); assert.strictEqual(paid.course.note, "Bring a pen."); assert.strictEqual(paid.registration.email, "ada@example.com");
assert.strictEqual((await one("select public.course_paid('cs_1', 'pi_1', 120, 'visa', '4242', 'https://r/1') r")).r.already, true, "a repeated Stripe message is a no-op");
assert.strictEqual((await one("select public.course_paid('cs_nope', '', 0, '', '', '') r")).r.error, "unknown");
const st = await one("select status, stripe_fee_pence, receipt_url, card_last4 from public.course_registrations where id = $1", [id2]); assert.deepStrictEqual([st.status, st.stripe_fee_pence, st.receipt_url, st.card_last4], ["paid", 120, "https://r/1", "4242"]);
assert.strictEqual((await reg()).error, "already_registered", "paid already: the same email cannot register again");
assert.strictEqual((await reg({ email: "other@x.com" })).error, "already_registered", "nor the same membership number under another email");

// ---- places
await db.exec(`update public.course_settings set capacity = 2 where event_id = '${E}'`);
info = (await one("select public.course_info($1, $2) r", [SLUG, KEY])).r; assert.deepStrictEqual([info.full, info.places_left], [false, 1]);
r = await reg({ email: "bo@x.com", bp_number: "BP2", full_name: "Bo Two" }); assert.strictEqual(r.ok, true, "a pending attempt holds a place");
assert.strictEqual((await reg({ email: "cy@x.com", bp_number: "BP3" })).error, "full", "no more than the places");
await db.query("select public.course_attach_session($1, 'cs_2')", [r.id]); await db.query("select public.course_expired('cs_2')");
assert.strictEqual((await reg({ email: "cy@x.com", bp_number: "BP3" })).ok, true, "an expired attempt gives its place back");
await db.exec(`update public.course_settings set capacity = null where event_id = '${E}'`);
// paid after the page expired it: still counts as paid
assert.strictEqual((await one("select public.course_paid('cs_2', 'pi_2', 100, 'visa', '1111', '') r")).r.ok, true, "money that arrives for an expired attempt is still recorded");

// ---- refunds
const mr = (await one("select public.course_mark_refunded($1, 5000, 'Sam', 'Cannot make it') r", [id2])).r;
assert.strictEqual(mr.ok, true); assert.strictEqual(mr.registration.status, "refunded"); assert.strictEqual(mr.registration.refunded_pence, 5000); assert.strictEqual(mr.course.name, "Referees course and exam");
assert.strictEqual((await one("select public.course_mark_refunded($1, 5000, 'Sam', '') r", [id2])).r.error, "not_paid", "no second refund");
assert.strictEqual((await one("select public.course_refunded('pi_1', 5000) r")).r.newly, false, "Stripe telling us about our own refund is not news");
assert.strictEqual((await one("select public.course_refunded('pi_nope', 5000) r")).r.error, "unknown");
let dash = (await one("select public.course_refunded('pi_2', 100) r")).r; assert.deepStrictEqual([dash.ok, dash.newly, dash.partial], [true, false, true], "a part refund does not end the registration");
dash = (await one("select public.course_refunded('pi_2', 5000) r")).r; assert.strictEqual(dash.newly, true, "a full refund made in the Stripe dashboard is news"); assert.strictEqual(dash.registration.status, "refunded");
assert.strictEqual((await one("select refunded_by from public.course_registrations where stripe_payment_intent = 'pi_2'")).refunded_by, "Stripe dashboard");
assert.strictEqual((await reg({ email: "ada@example.com", bp_number: "BP12345" })).ok, true, "after a refund the person can register again");

// ---- closed, and past
await db.exec(`update public.course_settings set open = false where event_id = '${E}'`);
assert.strictEqual((await reg({ email: "new@x.com", bp_number: "BP9" })).error, "closed", "switched off");
await db.exec(`update public.course_settings set open = true where event_id = '${E}'; update public.competitions set start_date = '${daysAhead(-2)}' where id = '${E}'`);
assert.strictEqual((await reg({ email: "new@x.com", bp_number: "BP9" })).error, "closed", "after the exam date"); assert.strictEqual((await one("select public.course_info($1, $2) r", [SLUG, KEY])).r.past, true);
await db.exec(`update public.competitions set start_date = '${daysAhead(40)}' where id = '${E}'`);

// ---- who can see and change what
await db.exec(`set role anon`); await assert.rejects(() => q("select * from public.course_registrations"), /permission denied/, "visitors cannot read registrations"); await assert.rejects(() => q("select public.course_register('a','b','{}')"), /permission denied/, "nor call the registering function directly");
await db.exec(`reset role; select set_config('request.uid', '${uid}', false); set role authenticated`);
assert((await q("select * from public.course_registrations")).length > 0, "the entries team can read them");
await assert.rejects(() => q("update public.course_registrations set status = 'paid'"), /permission denied/, "but cannot edit the money side");
assert.strictEqual((await q("update public.course_registrations set membership_checked = true where id = $1 returning id", [id1])).length, 1, "they can tick that membership has been checked");
await assert.rejects(() => q("select public.course_paid('x', '', 0, '', '', '')"), /permission denied/, "and cannot mark things paid");
await db.exec(`reset role; select set_config('request.uid', '', false)`);
console.log("PASS course registrations: link, rules, payment, places, refunds, access");
