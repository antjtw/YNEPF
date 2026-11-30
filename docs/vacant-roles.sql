-- Vacant committee roles: adds the "vacant" switch and the "time it takes" line, flags the vacant cards you already added, and fills in the
-- time line for the roles you described. Run it once in the Supabase SQL editor. Safe to run again. (The two columns are also in supabase/schema.sql.)
alter table public.people add column if not exists vacant boolean not null default false;
alter table public.people add column if not exists time_commitment text not null default '';

-- Any card whose name is "Vacant" as a whole word ("Vacant", "Vacant role"; not a real surname that merely starts with it) becomes a proper vacant role, with the name cleared.
update public.people set vacant = true, name = '' where vacant = false and lower(btrim(name)) ~ '^vacant([^a-z]|$)';

-- The time line for the roles you described. Only for vacant roles that do not have one yet; reword any of these in the editor afterwards.
update public.people set time_commitment = 'A couple of hours a month.'
  where vacant and time_commitment = '' and (role ilike '%entries%' or role ilike '%equipment%' or role ilike '%safeguard%') and role not ilike '%social%';
update public.people set time_commitment = 'A handful of hours a month. You can set things up in advance, so it fits around everything else.'
  where vacant and time_commitment = '' and role ilike '%social%';
update public.people set time_commitment = 'Sporadic, and not a big commitment. You might dip into the inbox and reply a couple of times a day, or pass things on to someone else on the committee.'
  where vacant and time_commitment = '' and role ilike '%secretary%';

-- Check: every vacant role and what it says.
select role, vacant, time_commitment from public.people where vacant order by role;
