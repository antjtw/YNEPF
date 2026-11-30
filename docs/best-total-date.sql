-- Date of best total. Run once in the Supabase SQL editor (safe to run again).
--
-- The lifting order sort uses it to break ties: when two lifters in the same class have the same best total (or the same GL points
-- for prime time), the one who lifted it first goes first. It is filled in by the OpenIPF check. Entries that have already been
-- checked have no date until they are checked again; until then the sort falls back to name.

alter table public.entries add column if not exists best_total_date date;

-- Changing the OpenIPF link starts the lookup again, and clears the date with the rest.
create or replace function public.entries_openipf_reset() returns trigger
language plpgsql as $$
begin
  if new.openipf_url is distinct from old.openipf_url then
    new.openipf_status := case when btrim(new.openipf_url) = '' then 'skipped' else 'pending' end;
    new.openipf_slug := ''; new.openipf_name := ''; new.openipf_note := ''; new.openipf_tries := 0;
    new.best_total_kg := null; new.best_glp := null; new.best_total_date := null; new.openipf_checked_at := null; new.qualification := 'unknown';
  end if;
  return new;
end $$;

-- Stores what the lookup found, now including the date of the best total.
create or replace function public.openipf_save(eid uuid, p jsonb) returns void
language plpgsql security definer set search_path = public
as $$
declare st text := p->>'status';
begin
  if st not in ('found', 'not_found', 'error') then raise exception 'invalid:status'; end if;
  update public.entries set openipf_status = st, openipf_slug = left(coalesce(p->>'slug', ''), 120), openipf_name = left(coalesce(p->>'name', ''), 160),
      best_total_kg = nullif(p->>'best_total_kg', '')::numeric, best_glp = nullif(p->>'best_glp', '')::numeric, best_total_date = nullif(p->>'best_total_date', '')::date,
      openipf_note = left(coalesce(p->>'note', ''), 300),
      openipf_tries = case when st = 'error' then openipf_tries + 1 else 0 end, openipf_checked_at = now()
    where id = eid;
  update public.entries set qualification = public.qualification_of(eid) where id = eid;
end $$;

-- Optional: look every entry that already has a result up again, so each gets its date. The timer does ten at a time, about every five minutes.
-- Only entries that were paid or free and have an OpenIPF link are checked. Remove the two dashes to run it.
-- update public.entries set openipf_status = 'pending', openipf_tries = 0
--  where status in ('paid', 'comped') and btrim(openipf_url) <> '' and openipf_status = 'found' and best_total_date is null;
