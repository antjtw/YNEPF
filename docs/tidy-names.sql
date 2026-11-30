-- Tidy names. Run once in the Supabase SQL editor (safe to run again).
--
-- A name typed all in lower case or all in capitals gets capital letters, wherever it arrives: the entry form, the waiting list,
-- the volunteer form, an entry added or edited at the desk. A name that already has both capitals and lower case in it is left
-- exactly as typed ("McDonald", "de la Cruz", "John SMITH"), because the person probably meant it.
--
--   nathanael anthony das  ->  Nathanael Anthony Das      JOHN SMITH  ->  John Smith
--   mary-jane o'neill      ->  Mary-Jane O'Neill          mcdonald    ->  McDonald
--
-- This changes new names from now on. The last query below only SHOWS which existing names would change. To change them, run
-- tidy-names-existing.sql afterwards.

create or replace function public.tidy_name(n text) returns text
language plpgsql immutable
as $$
declare t text; w text; parts text[] := '{}'; i integer := 0;
begin
  if n is null then return null; end if;
  t := btrim(regexp_replace(n, '\s+', ' ', 'g'));
  if t = '' or (t <> lower(t) and t <> upper(t)) then return t; end if;
  foreach w in array string_to_array(initcap(lower(t)), ' ') loop
    i := i + 1;
    if w ~ '^Mc[[:alpha:]]{3,}' then w := 'Mc' || upper(substr(w, 3, 1)) || substr(w, 4); end if;           -- Mcdonald -> McDonald
    if i > 1 and lower(w) in ('ii', 'iii', 'iv') then w := upper(w); end if;                                -- John Smith Iii -> John Smith III
    parts := parts || w;
  end loop;
  return array_to_string(parts, ' ');
end $$;

create or replace function public.tidy_full_name() returns trigger
language plpgsql
as $$
begin
  new.full_name := public.tidy_name(new.full_name);
  return new;
end $$;

-- The optional "name on public lists" is tidied the same way (blank stays blank).
create or replace function public.tidy_display_name() returns trigger
language plpgsql
as $$
begin
  new.display_name := public.tidy_name(new.display_name);
  return new;
end $$;
drop trigger if exists tidy_display_name on public.entries;
create trigger tidy_display_name before insert or update of display_name on public.entries for each row execute function public.tidy_display_name();

-- Every table that holds a person's typed name, so it applies however the name arrives (entry form, waiting list, volunteer form, the desk).
do $$ declare t text; begin
  foreach t in array array['entries', 'waiting_list', 'invites', 'vol_people', 'vol_signups', 'day_passes'] loop
    execute format('drop trigger if exists tidy_full_name on public.%I', t);
    execute format('create trigger tidy_full_name before insert or update of full_name on public.%I for each row execute function public.tidy_full_name()', t);
  end loop;
end $$;

-- What would change in the names already stored (nothing is changed by this query).
select 'entries' as "table", full_name as "now", public.tidy_name(full_name) as "would become" from public.entries where full_name is distinct from public.tidy_name(full_name)
union all select 'waiting list', full_name, public.tidy_name(full_name) from public.waiting_list where full_name is distinct from public.tidy_name(full_name)
union all select 'invites', full_name, public.tidy_name(full_name) from public.invites where full_name is distinct from public.tidy_name(full_name)
union all select 'volunteers', full_name, public.tidy_name(full_name) from public.vol_people where full_name is distinct from public.tidy_name(full_name)
union all select 'volunteer sign-ups', full_name, public.tidy_name(full_name) from public.vol_signups where full_name is distinct from public.tidy_name(full_name)
union all select 'day passes', full_name, public.tidy_name(full_name) from public.day_passes where full_name is distinct from public.tidy_name(full_name)
union all select 'entries (name on public lists)', display_name, public.tidy_name(display_name) from public.entries where display_name is distinct from public.tidy_name(display_name)
order by 1, 2;
