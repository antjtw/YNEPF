// Tests for closing the waiting list when entries close.  node docs/entry-system/waitlist-close.test.mjs
import { PGlite } from "../../node_modules/@electric-sql/pglite/dist/index.js";
import fs from "node:fs";
import assert from "node:assert";
const db = new PGlite();
await db.exec(`create role anon nologin; create role authenticated nologin; create role service_role nologin; create schema auth;
 create table auth.users (id uuid primary key default gen_random_uuid(), email text, email_confirmed_at timestamptz, raw_user_meta_data jsonb default '{}');
 create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('request.uid', true),'')::uuid $$;`);
for (const f of ["schema.sql", "entry-system.sql"]) await db.exec(fs.readFileSync(new URL("../../supabase/" + f, import.meta.url), "utf8"));
await db.exec(fs.readFileSync(new URL("../waitlist-close-out.sql", import.meta.url), "utf8"));       // the standalone patch runs again on top, harmlessly
const q = async (sql, params) => (await db.query(sql, params)).rows;
const one = async (sql, params) => (await q(sql, params))[0];
const day = (n) => new Date(Date.now() + n * 864e5).toISOString().slice(0, 10);
const ts = (n) => new Date(Date.now() + n * 864e5).toISOString();

const C = "44444444-4444-4444-4444-444444444444", O1 = "55555555-5555-5555-5555-555555555551", O2 = "55555555-5555-5555-5555-555555555552", O3 = "55555555-5555-5555-5555-555555555553", O4 = "55555555-5555-5555-5555-555555555554";
await db.exec(`insert into public.competitions (id,name,start_date,capacity,published,slug,entry_method,entry_opens,entry_closes,kind) values
 ('${C}','March Open','${day(21)}',1,true,'march-open','yne','${ts(-30)}','${ts(-1)}','competition'),
 ('${O1}','April Open','${day(60)}',50,true,'april-open','yne','${ts(-5)}','${ts(20)}','competition'),
 ('${O2}','May Full','${day(90)}',1,true,'may-full','yne','${ts(-5)}','${ts(40)}','competition'),
 ('${O3}','June Classic','${day(120)}',50,true,'june-classic','yne','${ts(10)}','${ts(60)}','competition'),
 ('${O4}','Aug Classic','${day(200)}',50,true,'aug-classic','yne','${ts(50)}','${ts(90)}','competition');
 insert into public.entry_settings (competition_id) select id from public.competitions;
 insert into public.waiting_list (competition_id,email,full_name,status,joined_at) values
  ('${C}','a@x.com','Ann','offered',now()-interval '5 days'),('${C}','b@x.com','Bea','waiting',now()-interval '4 days'),('${C}','c@x.com','Cat','waiting',now()-interval '3 days'),
  ('${C}','old@x.com','Old','lapsed',now()-interval '9 days'),('${C}','in@x.com','Yes','entered',now()-interval '8 days');
 insert into public.offers (waiting_id, token_hash, expires_at) select id, 'h1', now() + interval '1 day' from public.waiting_list where email = 'a@x.com';
 insert into public.entries (competition_id, status, source, email, full_name, date_of_birth, sex, price_pence) select '${O2}','paid','web','p@x.com','P','1990-01-01','M',6000 where false;`).catch(() => {});
// May Full needs to be full: one paid entry
await db.exec(`update public.competitions set capacity = 0 where id = '${O2}'`);

// ---- it notices the competition to deal with
assert.deepStrictEqual((await q("select public.waitlist_close_pending() id")).map((r) => r.id), [C], "closed, with people waiting: yes");
await db.exec(`update public.competitions set entry_closes = '${ts(5)}' where id = '${C}'`);
assert.strictEqual((await q("select public.waitlist_close_pending() id")).length, 0, "still open: nothing to do");
await db.exec(`update public.competitions set entries_closed_manually = true where id = '${C}'`);
assert.strictEqual((await q("select public.waitlist_close_pending() id")).length, 1, "closed by hand counts too");
await db.exec(`update public.competitions set entries_closed_manually = false, entry_closes = '${ts(-1)}' where id = '${C}'`);

// ---- the sweep no longer sends "gone to the next person" once closed
await db.exec(`update public.offers set expires_at = now() - interval '1 hour' where token_hash = 'h1'`);
assert.deepStrictEqual((await one(`select public.waitlist_sweep('${C}') r`)).r, [], "closed: an offer that has run out is not announced as passed on");
assert.strictEqual((await one(`select status from public.waiting_list where email = 'a@x.com'`)).status, "offered", "and is left for the closing step to deal with");
await db.exec(`update public.competitions set entry_closes = '${ts(5)}' where id = '${C}'`);
const ev = (await one(`select public.waitlist_sweep('${C}') r`)).r;
assert.strictEqual(ev.length, 1, "while still open, an offer that runs out is announced as before"); assert.strictEqual(ev[0].kind, "expired");
await db.exec(`update public.waiting_list set status = 'offered' where email = 'a@x.com'; update public.offers set outcome = null, expires_at = now() + interval '1 day' where token_hash = 'h1'; update public.competitions set entry_closes = '${ts(-1)}' where id = '${C}'`);

// ---- who is told, and what else they could enter
const info = (await one(`select public.waitlist_close_info('${C}') r`)).r;
assert.deepStrictEqual(info.people.map((p) => [p.email, p.had_offer]), [["a@x.com", true], ["b@x.com", false], ["c@x.com", false]], "waiting and offered, in the order they joined; lapsed and entered are not emailed");
assert.deepStrictEqual(info.open_now.map((o) => o.name), ["April Open"], "open to entries and not full: April yes; May is full; June has not opened; this one is excluded");
assert.strictEqual(info.open_now[0].url, "/enter?c=april-open");
assert.strictEqual(info.next_opening.name, "June Classic", "the next to open is the earliest that has not opened yet");
// someone midway through paying for an offer is left to finish
await db.exec(`insert into public.entries (competition_id, status, source, email, full_name, date_of_birth, sex, price_pence, hold_expires_at, waiting_id)
  select '${C}', 'held', 'offer', 'a@x.com', 'Ann', '1990-01-01', 'F', 6000, now() + interval '4 minutes', id from public.waiting_list where email = 'a@x.com'`);
assert.deepStrictEqual((await one(`select public.waitlist_close_info('${C}') r`)).r.people.map((p) => p.email), ["b@x.com", "c@x.com"], "Ann is midway through paying, so she is left to finish");
await db.exec(`update public.entries set hold_expires_at = now() - interval '1 minute' where email = 'a@x.com'`);
assert.strictEqual((await one(`select public.waitlist_close_info('${C}') r`)).r.people.length, 3, "her hold ran out without paying: she is included on a later run");

// ---- applying it: only the people actually told
const ids = info.people.map((p) => p.waiting_id);
assert.strictEqual((await one(`select public.waitlist_close_apply('${C}', $1::uuid[]) n`, [[ids[0], ids[1]]])).n, 2, "two were emailed, so two are closed");
const st = Object.fromEntries((await q(`select email, status from public.waiting_list where competition_id = '${C}'`)).map((r) => [r.email, r.status]));
assert.deepStrictEqual(st, { "a@x.com": "closed", "b@x.com": "closed", "c@x.com": "waiting", "old@x.com": "lapsed", "in@x.com": "entered" }, "the one whose email failed stays for the next run; history is untouched");
assert.strictEqual((await one(`select outcome from public.offers where token_hash = 'h1'`)).outcome, "cancelled", "the pending offer is cancelled");
assert.strictEqual((await q(`select closed_at from public.waiting_list where email = 'a@x.com'`))[0].closed_at !== null, true);
assert.deepStrictEqual((await q("select public.waitlist_close_pending() id")).map((r) => r.id), [C], "Cat still to do");
assert.strictEqual((await one(`select public.waitlist_close_apply('${C}', $1::uuid[]) n`, [[ids[0], ids[1], ids[2]]])).n, 1, "running it again only touches the one left, nobody twice");
assert.strictEqual((await q("select public.waitlist_close_pending() id")).length, 0, "all done: nothing pending");
// a cancelled offer cannot be used
assert.strictEqual((await one(`select public.waitlist_offer_info(jsonb_build_object('competition_id','${C}','offer','x')) r`)).r.ok, false, "a dead link shows nothing");
// the closed list is no longer a live queue
assert.strictEqual((await one(`select count(*)::int n from public.waiting_list_public where competition_id = '${C}'`)).n, 0, "the public queue no longer shows them");
assert.strictEqual((await one(`select jsonb_array_length(public.waitlist_candidates('${C}')) n`)).n, 0, "and nobody is offered anything");
// the apply call cannot touch another competition's people
assert.strictEqual((await one(`select public.waitlist_close_apply('${O1}', $1::uuid[]) n`, [ids])).n, 0, "wrong competition: nothing happens");
// who may call these
await db.exec(`set role anon`); for (const f of ["waitlist_close_pending()", `waitlist_close_info('${C}')`]) await assert.rejects(() => q(`select public.${f}`), /permission denied/, f + " is not public"); await db.exec(`reset role`);
console.log("PASS waiting list close-out: notices, sweep fix, who is told, apply once, permissions");
