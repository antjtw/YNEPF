-- Closing the waiting list when entries close.
-- Run once in the Supabase SQL editor. Safe to run again. Same as section 31 of supabase/entry-system.sql (no need to run both).
-- When entries close: pending offers are cancelled, everyone still on the list is told once that a place did not come up, and the list
-- is kept as a record. Also stops the "your place has gone to the next person" email after entries have closed.
-- Paste in the updated waitlist function too (supabase/functions/waitlist/index.ts): it sends the emails.

-- ---------------------------------------------------------------------------
-- 31. Closing the waiting list when entries close
-- ---------------------------------------------------------------------------
-- When entries close (the closing date passes, or the team closes them), pending offers are cancelled and everyone still on the list is told,
-- once, that a place did not come up this time. The list is kept as a static record (status "closed"): nobody on it is offered a place any more.
do $$
declare k text;
begin
  for k in select conname from pg_constraint where conrelid = 'public.waiting_list'::regclass and contype = 'c' and pg_get_constraintdef(oid) like '%status%' loop
    execute format('alter table public.waiting_list drop constraint %I', k);
  end loop;
  for k in select conname from pg_constraint where conrelid = 'public.offers'::regclass and contype = 'c' and pg_get_constraintdef(oid) like '%outcome%' loop
    execute format('alter table public.offers drop constraint %I', k);
  end loop;
end $$;
alter table public.waiting_list add constraint waiting_list_status_check check (status in ('waiting', 'offered', 'entered', 'declined', 'lapsed', 'removed', 'closed'));
alter table public.offers add constraint offers_outcome_check check (outcome in ('entered', 'declined', 'lapsed', 'cancelled'));
alter table public.waiting_list add column if not exists closed_at timestamptz;

create or replace function public.waitlist_sweep(c uuid) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  remind integer := coalesce((select offer_reminder_hours from public.entry_settings where competition_id = c), 12);
  out jsonb := '[]'::jsonb;
  r record;
  shut boolean := coalesce((select entries_closed_manually or (entry_closes is not null and entry_closes <= now()) from public.competitions where id = c), false);
begin
  -- taken up: they have a paid or free entry from the offer
  update public.offers o set outcome = 'entered'
    where o.outcome is null and exists (select 1 from public.waiting_list w join public.entries e on e.waiting_id = w.id
      where w.id = o.waiting_id and w.competition_id = c and e.status in ('paid', 'comped'));
  update public.waiting_list w set status = 'entered'
    where w.competition_id = c and w.status = 'offered' and exists (select 1 from public.entries e where e.waiting_id = w.id and e.status in ('paid', 'comped'));
  -- Once entries have closed nothing more is offered, reminded or ended here: the closing step (waitlist_close_*) tells everyone still
  -- on the list, once, that they were unsuccessful. (Otherwise people would be told "your place has gone to the next person" when there is no next person.)
  if shut then return out; end if;
  -- ran out (and they are not midway through paying)
  for r in
    select o.id, w.id as wid, w.email, w.full_name, o.expires_at from public.offers o join public.waiting_list w on w.id = o.waiting_id
     where w.competition_id = c and o.outcome is null and o.expires_at <= now()
       and not exists (select 1 from public.entries e where e.waiting_id = w.id and e.status = 'held' and e.hold_expires_at > now())
  loop
    update public.offers set outcome = 'lapsed' where id = r.id;
    update public.waiting_list set status = 'lapsed' where id = r.wid;
    out := out || jsonb_build_array(jsonb_build_object('kind', 'expired', 'waiting_id', r.wid, 'email', r.email, 'name', r.full_name, 'expires_at', r.expires_at));
  end loop;
  -- reminders, once, when the offer is nearly over
  for r in
    select o.id, w.id as wid, w.email, w.full_name, o.expires_at from public.offers o join public.waiting_list w on w.id = o.waiting_id
     where w.competition_id = c and o.outcome is null and o.expires_at > now() and o.reminder_sent_at is null
       and o.expires_at - make_interval(hours => remind) <= now()
       and not exists (select 1 from public.entries e where e.waiting_id = w.id and e.status in ('held', 'paid', 'comped'))
  loop
    update public.offers set reminder_sent_at = now() where id = r.id;
    out := out || jsonb_build_array(jsonb_build_object('kind', 'reminder', 'waiting_id', r.wid, 'email', r.email, 'name', r.full_name, 'expires_at', r.expires_at));
  end loop;
  return out;
end
$$;

-- Competitions whose entries have closed but still have people waiting or holding an offer.
create or replace function public.waitlist_close_pending() returns setof uuid
language sql stable security definer set search_path = public
as $$
  select co.id from public.competitions co
   where co.entry_method = 'yne' and co.start_date >= current_date
     and (co.entries_closed_manually or (co.entry_closes is not null and co.entry_closes <= now()))
     and exists (select 1 from public.waiting_list w where w.competition_id = co.id and w.status in ('waiting', 'offered'))
$$;

-- Who to tell, and what else they could enter. Anyone midway through paying for an offered place is left to finish (their place is held);
-- they are picked up on a later run if it does not complete.
create or replace function public.waitlist_close_info(c uuid) returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'people', coalesce((select jsonb_agg(jsonb_build_object('waiting_id', w.id, 'email', w.email, 'name', w.full_name,
               'had_offer', exists (select 1 from public.offers o where o.waiting_id = w.id and o.outcome is null)) order by w.joined_at)
      from public.waiting_list w where w.competition_id = c and w.status in ('waiting', 'offered')
       and not exists (select 1 from public.entries e where e.waiting_id = w.id and e.status = 'held' and e.hold_expires_at > now())), '[]'::jsonb),
    'open_now', coalesce((select jsonb_agg(jsonb_build_object('name', p.name, 'slug', p.slug, 'date', p.start_date, 'closes', p.entry_closes, 'url', p.entry_url) order by p.start_date)
      from public.competitions_public p where p.id <> c and p.kind = 'competition' and p.start_date >= current_date and p.entry_url <> '' and not p.entries_full), '[]'::jsonb),
    'next_opening', (select jsonb_build_object('name', p.name, 'slug', p.slug, 'date', p.start_date, 'opens', p.entry_opens)
      from public.competitions_public p where p.id <> c and p.kind = 'competition' and p.start_date >= current_date and not p.entries_closed_manually
       and p.entry_opens is not null and p.entry_opens > now() order by p.entry_opens limit 1))
$$;

-- After the emails are sent: cancel their offers and close their places on the list (only the people who were actually told).
create or replace function public.waitlist_close_apply(c uuid, ids uuid[]) returns integer
language plpgsql security definer set search_path = public
as $$
declare n integer;
begin
  update public.offers set outcome = 'cancelled' where outcome is null and waiting_id = any(ids)
    and waiting_id in (select id from public.waiting_list where competition_id = c);
  update public.waiting_list set status = 'closed', closed_at = now() where competition_id = c and id = any(ids) and status in ('waiting', 'offered');
  get diagnostics n = row_count;
  return n;
end $$;

revoke all on function public.waitlist_close_pending(), public.waitlist_close_info(uuid), public.waitlist_close_apply(uuid, uuid[]) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.waitlist_close_pending(), public.waitlist_close_info(uuid), public.waitlist_close_apply(uuid, uuid[]) to service_role;
  end if;
end $$;
