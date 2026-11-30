// Tests for public.tidy_name and the triggers that use it.  node docs/entry-system/tidy-names.test.mjs
import { PGlite } from "../../node_modules/@electric-sql/pglite/dist/index.js";
import fs from "node:fs";
import assert from "node:assert";
const db = new PGlite();
await db.exec(`create role anon nologin; create role authenticated nologin; create role service_role nologin; create schema auth;
 create table auth.users (id uuid primary key default gen_random_uuid(), email text, email_confirmed_at timestamptz, raw_user_meta_data jsonb default '{}');
 create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('request.uid', true),'')::uuid $$;`);
for (const f of ["schema.sql", "entry-system.sql"]) await db.exec(fs.readFileSync(new URL("../../supabase/" + f, import.meta.url), "utf8"));
const tidy = async (s) => (await db.query("select public.tidy_name($1) t", [s])).rows[0].t;

const cases = [
  // lazy lower case and caps lock are fixed
  ["nathanael anthony das", "Nathanael Anthony Das"], ["JOHN SMITH", "John Smith"], ["alex chan", "Alex Chan"], ["a", "A"],
  ["mary-jane o'neill", "Mary-Jane O'Neill"], ["jean-luc d'arcy", "Jean-Luc D'Arcy"], ["ELLA STEARNE", "Ella Stearne"],
  ["mcdonald", "McDonald"], ["ewan mcgregor", "Ewan McGregor"], ["MCCOY", "McCoy"], ["fiona mcdonald-smith", "Fiona McDonald-Smith"],
  ["john smith iii", "John Smith III"], ["j. r. smith", "J. R. Smith"],
  ["  jason   papadopoulos  ", "Jason Papadopoulos"],                                    // spaces tidied too
  ["juan de la cruz", "Juan De La Cruz"],
  // a name with both capitals and lower case is left as typed
  ["Nathanael Anthony Das", "Nathanael Anthony Das"], ["Ewan McGregor", "Ewan McGregor"], ["Juan de la Cruz", "Juan de la Cruz"], ["John SMITH", "John SMITH"],
  ["nathanael anthony Das", "nathanael anthony Das"], ["O'Neill", "O'Neill"], ["van der Berg", "van der Berg"], ["DiCaprio", "DiCaprio"],
  // nothing to fix, or nothing to do
  ["", ""], ["   ", ""], ["12345", "12345"], ["Mc", "Mc"], ["mc", "Mc"],
];
for (const [input, want] of cases) assert.strictEqual(await tidy(input), want, JSON.stringify(input) + " -> " + JSON.stringify(want) + " (got " + JSON.stringify(await tidy(input)) + ")");
assert.strictEqual((await db.query("select public.tidy_name(null) t")).rows[0].t, null, "null stays null");
assert.strictEqual(await tidy(await tidy("nathanael anthony das")), "Nathanael Anthony Das", "tidying twice changes nothing");

// the triggers: every table with a typed name, on insert and on update, and not when the name is already fine
const trig = (await db.query(`select event_object_table t from information_schema.triggers where trigger_name = 'tidy_full_name' group by 1 order by 1`)).rows.map((r) => r.t);
assert.deepStrictEqual(trig, ["day_passes", "entries", "invites", "vol_people", "vol_signups", "waiting_list"], "the trigger is on every table that holds a typed name: " + trig);
await db.exec(`insert into public.vol_people (email, full_name) values ('a@x.com', 'nathanael anthony das'), ('b@x.com', 'Ewan McGregor')`);
let r = (await db.query(`select email, full_name from public.vol_people order by email`)).rows;
assert.deepStrictEqual(r.map((x) => x.full_name), ["Nathanael Anthony Das", "Ewan McGregor"], "inserted names are tidied, mixed case is left alone");
await db.exec(`update public.vol_people set full_name = 'JASON PAPADOPOULOS' where email = 'b@x.com'`);
assert.strictEqual((await db.query(`select full_name from public.vol_people where email = 'b@x.com'`)).rows[0].full_name, "Jason Papadopoulos", "an edited name is tidied too");
await db.exec(`update public.vol_people set mobile = '07000' where email = 'a@x.com'`);
assert.strictEqual((await db.query(`select full_name from public.vol_people where email = 'a@x.com'`)).rows[0].full_name, "Nathanael Anthony Das", "other updates leave the name alone");
assert.strictEqual(await tidy("") , "", "blank stays blank (the public name is optional)");
const dtrig = (await db.query(`select 1 from information_schema.triggers where trigger_name = 'tidy_display_name' and event_object_table = 'entries'`)).rows;
assert(dtrig.length >= 1, "the optional public name on an entry is tidied as well");
console.log("PASS tidy names: " + cases.length + " cases, idempotent, triggers on " + trig.length + " tables");
