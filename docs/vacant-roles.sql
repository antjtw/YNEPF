-- Vacant committee roles: adds the "vacant" switch and flags the vacant cards you already added.
-- Run it once in the Supabase SQL editor. Safe to run again. (The column is also in supabase/schema.sql.)
alter table public.people add column if not exists vacant boolean not null default false;

-- Any card whose name is "Vacant" as a whole word ("Vacant", "Vacant role"; not a real surname that merely starts with it) becomes a proper vacant role, with the name cleared.
update public.people set vacant = true, name = '' where vacant = false and lower(btrim(name)) ~ '^vacant([^a-z]|$)';

-- Check: every vacant role.
select role, vacant, blurb from public.people where vacant order by role;
