-- ============================================================================
-- YNEPF entry system: database design for phases 1 to 3
--
-- DRAFT FOR REVIEW. It is not run against the live database. It builds on
-- supabase/schema.sql (competitions, editors, my_role() and friends) and is
-- written in the same upgrade-in-place style, so it is safe to run twice.
-- It is tested in a scratch database against the real schema (see
-- docs/entry-system/plan.md, "How this is tested").
--
-- Phase map (which tables each phase needs):
--   1A  take a payment      sections 0 to 7 (entries, payments, holds), 10, 11
--   1B  entries desk        add-ons, payout rules and settlement, stages, public views
--   1C  full houses         waiting list, offers, invites, OpenIPF fields, emails
--   2   lifting order       section 9
--   3   volunteers, points  section 12
--
-- Money is always whole pence (integer). Nothing here ever stores card details.
-- Personal data that only the entries team needs lives in entry_private.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 0. Roles
--    admin       everything, including users and settings
--    entries     entries, refunds, waiting list, lifting order, money reports
--    editor      site content, and creating competitions (not their entry settings)
--    contributor news posts only
-- is_editor() keeps its old meaning ("manages site content"), so every existing
-- content table behaves exactly as before. New helper functions cover the rest.
-- WHEN THIS IS ADOPTED these definitions move into supabase/schema.sql itself. Until
-- then, re-running the old schema.sql would quietly put is_editor() back to "anyone on the list".
-- ---------------------------------------------------------------------------
-- Roles now live in supabase/schema.sql. Only the entries team's read access to competitions is added here.
drop policy if exists "entries read" on public.competitions;
create policy "entries read" on public.competitions
  for select to authenticated using (public.is_entries());

-- ---------------------------------------------------------------------------
-- 1. Who gets paid: hosts and payees
--    Every competition has a host (the federation for YNE competitions, a club or
--    university for franchise competitions). We take the entry money, keep our cut,
--    and pay the rest out after entries close. Merchandise goes 100% to the host
--    and photo packages 100% to the photographer, unless a competition says
--    otherwise.
-- ---------------------------------------------------------------------------
create table if not exists public.payees (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  kind text not null check (kind in ('federation', 'host', 'photographer')),
  contact_email text not null default '',
  created_at timestamptz not null default now()
);

create table if not exists public.hosts (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,                              -- "Implexus Gym", "North East Strength Culture"
  kind text not null check (kind in ('federation', 'franchise', 'university')),
  payee_id uuid not null references public.payees (id),   -- who is paid the host's share
  default_cut_percent numeric(5, 2) not null default 0 check (default_cut_percent between 0 and 100),   -- our cut of ENTRY money
  created_at timestamptz not null default now()
);

alter table public.competitions add column if not exists host_id uuid references public.hosts (id);
alter table public.competitions add column if not exists host_payee_id uuid references public.payees (id);          -- who receives the host's share of entry money

-- ---------------------------------------------------------------------------
-- 2. Reference data (editable by admins, read by everyone)
-- ---------------------------------------------------------------------------
create table if not exists public.weight_classes (
  id uuid primary key default gen_random_uuid(),
  sex text not null check (sex in ('M', 'F')),
  label text not null,                                    -- "66", "120+"
  upper_kg numeric(5, 1),                                 -- null for the top "+" class
  sort_order integer not null default 0,
  min_age_category text not null default '',              -- '' = open to all; 'SJ' = sub-juniors only (men's 53, women's 43). Despite the name, it means "only this age category"
  active boolean not null default true,
  unique (sex, label)
);

create table if not exists public.divisions (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,                              -- "Yorkshire & North East", "North West", ...
  is_home boolean not null default false,                 -- true for our own division: not a guest
  openlifter_name text not null default '',               -- the division name as set up in the OpenLifter meet
  sort_order integer not null default 0
);

-- What sort of division each is: our own, another English division (the club list applies), another home
-- nation, or somewhere else. A lifter outside our own division is a guest.
alter table public.divisions add column if not exists kind text not null default 'english'
  check (kind in ('home', 'english', 'home_nation', 'other'));
insert into public.divisions (name, is_home, kind, sort_order) values
  ('Yorkshire & North East', true, 'home', 1),
  ('East Midlands', false, 'english', 10), ('Greater London', false, 'english', 11), ('North Midlands', false, 'english', 12),
  ('North West', false, 'english', 13), ('South East', false, 'english', 14), ('South Midlands', false, 'english', 15),
  ('South West', false, 'english', 16), ('West Midlands', false, 'english', 17),
  ('Scotland', false, 'home_nation', 30), ('Wales', false, 'home_nation', 31), ('Northern Ireland', false, 'home_nation', 32), ('Isle of Man', false, 'home_nation', 33),
  ('Other (another country)', false, 'other', 90)
on conflict (name) do update set kind = excluded.kind, is_home = excluded.is_home;

-- The English Powerlifting Association's approved (affiliated) clubs, imported every few weeks from its website (the
-- sync-clubs function). Names only: no contact details are stored.
create table if not exists public.clubs (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  name_key text generated always as (lower(btrim(name))) stored unique,
  source text not null default 'manual' check (source in ('epa_affiliated', 'bp_approved', 'manual')),
  region text not null default '',
  active boolean not null default true,
  last_seen timestamptz not null default now(),
  created_at timestamptz not null default now()
);

-- Age category from year of birth (IPF calendar-year rule). Never stored on an entry.
create or replace function public.age_category_on(dob date, on_date date)
returns text
language sql immutable
as $$
  select case
    when (extract(year from on_date) - extract(year from dob)) between 14 and 18 then 'SJ'
    when (extract(year from on_date) - extract(year from dob)) between 19 and 23 then 'J'
    when (extract(year from on_date) - extract(year from dob)) between 24 and 39 then ''     -- open
    when (extract(year from on_date) - extract(year from dob)) between 40 and 49 then 'M1'
    when (extract(year from on_date) - extract(year from dob)) between 50 and 59 then 'M2'
    when (extract(year from on_date) - extract(year from dob)) between 60 and 69 then 'M3'
    when (extract(year from on_date) - extract(year from dob)) >= 70 then 'M4'
    else 'under14'
  end
$$;
-- Exact age on the day (for the under-18 rule and the OpenLifter export).
create or replace function public.age_on(dob date, on_date date) returns integer
language sql immutable as $$ select extract(year from age(on_date, dob))::int $$;

-- ---------------------------------------------------------------------------
-- 3. Competition entry settings
-- ---------------------------------------------------------------------------
alter table public.competitions add column if not exists path_slug text not null default '';        -- "yne-march-open" (the year is added in the address)
alter table public.competitions add column if not exists entry_method text not null default 'external'
  check (entry_method in ('yne', 'external'));                                                       -- 'external' = the old entry link
alter table public.competitions add column if not exists entries_closed_manually boolean not null default false;
alter table public.competitions add column if not exists form_summary text not null default '';
alter table public.competitions add column if not exists banner_path text not null default '';
create unique index if not exists competitions_year_path_slug
  on public.competitions ((extract(year from start_date)::int), path_slug) where path_slug <> '';

-- If the address name changes after publishing, the old address keeps working.
create table if not exists public.competition_redirects (
  old_path text primary key,                              -- "/competitions/2027/yne-march"
  competition_id uuid not null references public.competitions (id) on delete cascade
);

create table if not exists public.entry_settings (
  competition_id uuid primary key references public.competitions (id) on delete cascade,
  events text[] not null default array['full_power', 'bench_only'],
  equipment text[] not null default array['classic', 'equipped'],
  entries_close_at timestamptz,
  hold_minutes integer not null default 5,
  refund_cutoff timestamptz,                              -- full automatic refund up to here
  openipf_mode text not null default 'optional' check (openipf_mode in ('required', 'optional', 'hidden')),
  qualification_mode text not null default 'none' check (qualification_mode in ('none', 'glp', 'totals')),
  qualification_glp numeric(5, 2),
  days integer not null default 1,
  sessions_per_day integer not null default 2,
  platforms integer not null default 1,
  flights_per_session integer not null default 2,
  guest_delay_days integer not null default 14 check (guest_delay_days between 0 and 90),   -- guests (outside our division) can enter this many days after entry opens
  offer_window_hours integer not null default 48,
  priority_hours integer not null default 24 check (priority_hours between 1 and 336),   -- priority links work this long before general entry opens
  offer_reminder_hours integer not null default 12,
  offer_automatic boolean not null default true,          -- offer places automatically, or wait for "Offer next place"
  stripe_fee_policy text not null default 'federation' check (stripe_fee_policy in ('federation', 'pro_rata')),
  success_message_md text not null default '',
  updated_at timestamptz not null default now()
);

-- Entry stages: who can enter when. Each stage only opens if places remain.
create table if not exists public.entry_stages (
  id uuid primary key default gen_random_uuid(),
  competition_id uuid not null references public.competitions (id) on delete cascade,
  kind text not null check (kind in ('priority', 'qualifier', 'general', 'guest')),
  name text not null,
  opens_at timestamptz not null,
  sort_order integer not null default 0
);

-- Prices: first matching rule wins, in sort order. A null column means "any".
create table if not exists public.price_rules (
  id uuid primary key default gen_random_uuid(),
  competition_id uuid not null references public.competitions (id) on delete cascade,
  sort_order integer not null default 0,
  label text not null,                                    -- "Sub-junior, any event"
  event text check (event in ('full_power', 'bench_only')),
  age_category text,                                      -- 'SJ', 'J', 'M1' ...
  equipment text check (equipment in ('classic', 'equipped')),
  price_pence integer not null check (price_pence >= 0)
);

-- Qualifying totals per weight class and sex (for competitions that qualify on totals).
create table if not exists public.qualifying_totals (
  competition_id uuid not null references public.competitions (id) on delete cascade,
  weight_class_id uuid not null references public.weight_classes (id),
  total_kg numeric(6, 1) not null,
  primary key (competition_id, weight_class_id)
);

-- Add-ons: photo packages and merchandise.
create table if not exists public.addons (
  id uuid primary key default gen_random_uuid(),
  competition_id uuid not null references public.competitions (id) on delete cascade,
  kind text not null check (kind in ('photo', 'merch', 'federation')),  -- decides who is paid: photo and merch by payout_rules, federation: the federation keeps it all
  name text not null,
  description text not null default '',
  price_pence integer not null check (price_pence >= 0),
  stock integer,                                          -- null = unlimited
  report_to_email text not null default '',
  size_guide_path text not null default '',
  sort_order integer not null default 0
);
alter table public.addons drop constraint if exists addons_kind_check;
alter table public.addons add constraint addons_kind_check check (kind in ('photo', 'merch', 'federation'));
create table if not exists public.addon_options (          -- e.g. T-shirt sizes
  id uuid primary key default gen_random_uuid(),
  addon_id uuid not null references public.addons (id) on delete cascade,
  label text not null,
  stock integer,
  sort_order integer not null default 0
);
create table if not exists public.addon_images (            -- up to 4 per add-on, alt text required
  id uuid primary key default gen_random_uuid(),
  addon_id uuid not null references public.addons (id) on delete cascade,
  path text not null,
  alt text not null check (char_length(alt) > 0),
  sort_order integer not null default 0
);

-- Franchise competitions are run by a host, who is paid the entry fee less the federation's fixed amount. Competitions the
-- federation runs itself are not: the federation keeps the whole entry fee (less nothing but Stripe's fees).
alter table public.competitions add column if not exists is_franchise boolean not null default true;
alter table public.competitions add column if not exists is_university boolean not null default false;      -- a university competition: lifters pick the university they represent instead of a club

-- What the federation keeps from each entry: a fixed amount, 30% of the standard YNE entry prices, whatever the host charges.
-- The host receives the rest of the entry fee (before any discount). Sub-junior entries pay the sub-junior amount; bench only
-- entries the bench amount; everyone else (novice, junior, masters and open) the full power amount.
create table if not exists public.federation_fees (
  key text primary key check (key in ('full_power', 'bench_only', 'sub_junior')),
  pence integer not null check (pence >= 0)
);
insert into public.federation_fees (key, pence) values ('full_power', 1200), ('bench_only', 750), ('sub_junior', 450) on conflict (key) do nothing;

-- Each competition keeps its own copy of the amounts, taken from these defaults when it is created, so changing the defaults later
-- never changes the report for a competition that already exists. (A competition's amounts can be changed on its Money tab.)
alter table public.competitions add column if not exists fee_full_power_pence integer check (fee_full_power_pence >= 0);
alter table public.competitions add column if not exists fee_bench_only_pence integer check (fee_bench_only_pence >= 0);
alter table public.competitions add column if not exists fee_sub_junior_pence integer check (fee_sub_junior_pence >= 0);
update public.competitions set
  fee_full_power_pence = coalesce(fee_full_power_pence, (select pence from public.federation_fees where key = 'full_power'), 1200),
  fee_bench_only_pence = coalesce(fee_bench_only_pence, (select pence from public.federation_fees where key = 'bench_only'), 750),
  fee_sub_junior_pence = coalesce(fee_sub_junior_pence, (select pence from public.federation_fees where key = 'sub_junior'), 450)
  where fee_full_power_pence is null or fee_bench_only_pence is null or fee_sub_junior_pence is null;
create or replace function public.competition_fee_snapshot() returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  new.fee_full_power_pence := coalesce(new.fee_full_power_pence, (select pence from public.federation_fees where key = 'full_power'), 1200);
  new.fee_bench_only_pence := coalesce(new.fee_bench_only_pence, (select pence from public.federation_fees where key = 'bench_only'), 750);
  new.fee_sub_junior_pence := coalesce(new.fee_sub_junior_pence, (select pence from public.federation_fees where key = 'sub_junior'), 450);
  return new;
end
$$;
drop trigger if exists competitions_fee_snapshot on public.competitions;
create trigger competitions_fee_snapshot before insert on public.competitions for each row execute function public.competition_fee_snapshot();

-- ---------------------------------------------------------------------------
-- 3b. Discount codes
--     Made in the editor, for one competition or for any competition. A code can be tied to one email address (so it
--     cannot be passed around), is case-insensitive, and can be used a set number of times. "percent" takes that
--     percentage off, "amount" takes that many pence off. A code that takes the whole price off makes a free entry.
-- ---------------------------------------------------------------------------
create table if not exists public.discount_codes (
  id uuid primary key default gen_random_uuid(),
  competition_id uuid references public.competitions (id) on delete cascade,          -- null = any competition
  code text not null,
  code_key text generated always as (upper(btrim(code))) stored unique,
  recipient_name text not null default '',
  recipient_email text not null default '' check (recipient_email = lower(recipient_email)),   -- if set, only this email can use it
  kind text not null check (kind in ('percent', 'amount')),
  value integer not null check (value > 0),                                           -- percent (1 to 100) or pence
  max_uses integer not null default 1 check (max_uses >= 1),
  expires_at timestamptz,
  active boolean not null default true,
  reason text not null default '',                                                    -- for example "Volunteer points: half price"
  created_by text not null default '',
  created_at timestamptz not null default now(),
  check ((kind = 'percent' and value <= 100) or kind = 'amount')
);

-- ---------------------------------------------------------------------------
-- 4. Entries
--    status: held (place reserved while paying), paid, comped (free), cancelled,
--    refunded. Only held entries with an unexpired hold, paid and comped entries
--    use up a place.
-- ---------------------------------------------------------------------------
create table if not exists public.entries (
  id uuid primary key default gen_random_uuid(),
  competition_id uuid not null references public.competitions (id) on delete restrict,
  status text not null default 'held' check (status in ('held', 'paid', 'comped', 'cancelled', 'refunded')),
  source text not null default 'web' check (source in ('web', 'priority', 'offer', 'manual')),
  stage_id uuid references public.entry_stages (id),
  -- About you
  email text not null check (email = lower(email)),
  full_name text not null,
  display_name text not null default '',                  -- how it appears on public lists; blank = full_name
  bp_number text not null default '',
  date_of_birth date not null,
  sex text not null check (sex in ('M', 'F')),
  division_id uuid references public.divisions (id),
  club text not null default '',
  instagram text not null default '',
  photo_ok boolean not null default false,                -- promotional photos and video
  photo_opt_out boolean not null default false,           -- goes on the do-not-photograph list
  eligibility_confirmed boolean not null default false,
  -- Your lifting
  weight_class_id uuid references public.weight_classes (id),
  equipment text check (equipment in ('classic', 'equipped')),
  event text check (event in ('full_power', 'bench_only')),
  openipf_url text not null default '',
  openipf_slug text not null default '',
  openipf_status text not null default 'pending' check (openipf_status in ('pending', 'found', 'not_found', 'error', 'skipped')),
  openipf_checked_at timestamptz,
  best_total_kg numeric(6, 1),                            -- last 12 months, filled in the background
  best_glp numeric(5, 2),
  -- Flags worked out by the system, adjustable by the entries team (with a reason in the audit log)
  is_guest boolean not null default false,
  can_break_records boolean not null default true,
  qualification text not null default 'unknown' check (qualification in ('met', 'not_met', 'unknown')),
  -- Money and timing
  price_pence integer not null default 0,
  points_used integer not null default 0,
  hold_expires_at timestamptz,
  created_at timestamptz not null default now(),
  paid_at timestamptz,
  cancelled_at timestamptz,
  cancel_reason text not null default ''
);
-- The waiting list entry this place came from (set when someone enters with an offered place).
-- (waiting_list is created further down, so the column and its link are added after it exists; see section 7.)
-- Added for the entries desk: whether the entries team has checked the membership number (for guests), and a private note.
alter table public.entries add column if not exists membership_checked boolean not null default false;
-- (An earlier version added club_unlisted here for checking typed-in universities. We never check them, so it is removed.)
alter table public.entries drop column if exists club_unlisted;
alter table public.entries add column if not exists discount_code_id uuid references public.discount_codes (id) on delete set null;
alter table public.entries add column if not exists discount_pence integer not null default 0;
-- The entry fee before any discount, which is what the host's share is worked out from (the federation absorbs discounts).
alter table public.entries add column if not exists list_price_pence integer;
alter table public.entries add column if not exists entry_note text not null default '';
create index if not exists entries_competition_status on public.entries (competition_id, status);
create index if not exists entries_email on public.entries (email);
create index if not exists entries_bp_number on public.entries (bp_number) where bp_number <> '';

-- Sensitive details, readable only by the entries team. Never exported (except the printable support
-- needs list for the day), emailed or in a public view. Guardian details are only collected, and only
-- shown, for lifters who are under 18 on the competition day.
create table if not exists public.entry_private (
  entry_id uuid primary key references public.entries (id) on delete cascade,
  guardian_name text not null default '',                 -- under 18 on the competition day
  guardian_phone text not null default '',
  guardian_email text not null default '',
  guardian_consent boolean not null default false,
  -- Access needs: every lifter is asked. Stored so the entries team can help on the day.
  access_hearing boolean not null default false,          -- "hard of hearing: needs hand signals or clear commands"
  access_sight boolean not null default false,            -- "hard of seeing: may need assistance"
  access_notes text not null default '',                  -- anything else
  access_consent boolean not null default false,          -- ticked when they have entered anything: "I agree you can store this so you can help me on the day"
  eligibility_note text not null default '',               -- kept only in case the committee wants the box; the plan starts without it
  delete_after date                                        -- when this row is removed automatically (see plan, privacy)
);

-- Whether the lifter says they have access needs. No details are collected on the form: the entries team follows up
-- by email, so health information is not stored here.
alter table public.entry_private add column if not exists access_needs boolean not null default false;

create table if not exists public.entry_addons (
  id uuid primary key default gen_random_uuid(),
  entry_id uuid not null references public.entries (id) on delete cascade,
  addon_id uuid not null references public.addons (id),
  option_id uuid references public.addon_options (id),
  quantity integer not null default 1 check (quantity > 0),
  price_pence integer not null check (price_pence >= 0)
);

-- ---------------------------------------------------------------------------
-- 5. Payments (Stripe holds the card data; we hold ids and amounts)
-- ---------------------------------------------------------------------------
create table if not exists public.payments (
  id uuid primary key default gen_random_uuid(),
  entry_id uuid not null references public.entries (id) on delete restrict,
  stripe_session_id text not null unique,
  stripe_payment_intent text unique,
  amount_pence integer not null check (amount_pence >= 0),
  stripe_fee_pence integer not null default 0,            -- Stripe keeps this even if we refund
  card_brand text not null default '',
  card_last4 text not null default '',
  receipt_url text not null default '',
  status text not null default 'pending' check (status in ('pending', 'succeeded', 'failed', 'expired')),
  created_at timestamptz not null default now()
);
create table if not exists public.refunds (
  id uuid primary key default gen_random_uuid(),
  payment_id uuid not null references public.payments (id) on delete restrict,
  stripe_refund_id text unique,                            -- null until Stripe confirms
  amount_pence integer not null check (amount_pence > 0),
  reason text not null default '',
  created_by text not null default '',
  created_at timestamptz not null default now()
);
-- Every Stripe event we receive, so a repeated delivery is ignored.
create table if not exists public.stripe_events (
  id text primary key,
  type text not null,
  received_at timestamptz not null default now(),
  processed_at timestamptz
);

-- ---------------------------------------------------------------------------
-- 6. Places left (what the entry button and the live count use)
--    Held entries use a place only until their hold runs out.
-- ---------------------------------------------------------------------------
create or replace function public.places_taken(c uuid) returns integer
language sql stable security definer set search_path = public
as $$
  select count(*)::int from public.entries
  where competition_id = c
    and (status in ('paid', 'comped') or (status = 'held' and hold_expires_at > now()))
$$;
create or replace function public.places_left(c uuid) returns integer
language sql stable security definer set search_path = public
as $$
  select greatest(coalesce((select capacity from public.competitions where id = c), 0) - public.places_taken(c), 0)
$$;
grant execute on function public.places_left(uuid) to anon, authenticated;


-- ---------------------------------------------------------------------------
-- 7. Waiting list, offers and priority links
-- ---------------------------------------------------------------------------
create table if not exists public.waiting_list (
  id uuid primary key default gen_random_uuid(),
  competition_id uuid not null references public.competitions (id) on delete cascade,
  email text not null check (email = lower(email)),
  full_name text not null,
  status text not null default 'waiting' check (status in ('waiting', 'offered', 'entered', 'declined', 'lapsed', 'removed')),
  joined_at timestamptz not null default now(),
  unique (competition_id, email)
);
create table if not exists public.offers (
  id uuid primary key default gen_random_uuid(),
  waiting_id uuid not null references public.waiting_list (id) on delete cascade,
  token_hash text not null unique,                        -- the emailed token is never stored, only its hash
  offered_at timestamptz not null default now(),
  expires_at timestamptz not null,
  reminder_sent_at timestamptz,
  outcome text check (outcome in ('entered', 'declined', 'lapsed'))
);
alter table public.entry_settings alter column hold_minutes set default 5;
alter table public.entry_settings add column if not exists guest_delay_days integer not null default 14 check (guest_delay_days between 0 and 90);   -- short holds are fairer: places are not parked

create table if not exists public.invites (                -- priority entry (phase 3) and manual personal links
  id uuid primary key default gen_random_uuid(),
  competition_id uuid not null references public.competitions (id) on delete cascade,
  email text not null check (email = lower(email)),
  token_hash text not null unique,
  stage_id uuid references public.entry_stages (id),
  expires_at timestamptz,
  used_at timestamptz,
  entry_id uuid references public.entries (id) on delete set null          -- the entry started with this link
);
-- Priority entry: a list of people per competition. Their personal links are emailed automatically when the priority window
-- opens (the link is made at that moment, so a row with no token_hash is "waiting to be sent").
alter table public.entry_settings add column if not exists priority_hours integer not null default 24;
alter table public.invites add column if not exists full_name text not null default '';
alter table public.invites add column if not exists from_points boolean not null default false;                       -- a link made from volunteer points: it costs one point when the entry is confirmed
alter table public.entry_settings add column if not exists priority_from_points boolean not null default true;      -- everyone with a point gets a priority link
alter table public.invites add column if not exists sent_at timestamptz;
alter table public.invites alter column token_hash drop not null;
update public.invites set sent_at = now() where sent_at is null and token_hash is not null;     -- links made by hand earlier count as sent

-- OpenIPF lookup: what the background lookup found (see section "OpenIPF" below).
alter table public.entries add column if not exists openipf_name text not null default '';       -- the name on the OpenIPF profile, to check it is the right person
alter table public.entries add column if not exists openipf_note text not null default '';
alter table public.entries add column if not exists openipf_tries integer not null default 0;

alter table public.entries add column if not exists waiting_id uuid references public.waiting_list (id) on delete set null;

-- A place offered to someone on the waiting list is theirs for the offer window, so it counts as taken.
-- It stops counting once they have a live entry (that entry counts instead), or the offer ends.
create or replace function public.places_taken(c uuid) returns integer
language sql stable security definer set search_path = public
as $$
  select (select count(*)::int from public.entries
           where competition_id = c and (status in ('paid', 'comped') or (status = 'held' and hold_expires_at > now())))
       + (select count(*)::int from public.offers o join public.waiting_list w on w.id = o.waiting_id
           where w.competition_id = c and o.outcome is null and o.expires_at > now()
             and not exists (select 1 from public.entries e where e.waiting_id = w.id
                               and (e.status in ('paid', 'comped') or (e.status = 'held' and e.hold_expires_at > now()))))
$$;

-- The places the PUBLIC can take: free places less the people already waiting. A place that frees up belongs to the head of
-- the waiting list (who is offered it within minutes), so it is not on sale to anyone else in the meantime.
create or replace function public.places_open(c uuid) returns integer
language sql stable security definer set search_path = public
as $$
  select greatest(public.places_left(c) - (select count(*)::int from public.waiting_list where competition_id = c and status = 'waiting'), 0)
$$;
grant execute on function public.places_open(uuid) to anon, authenticated;

alter table public.invites add column if not exists entry_id uuid references public.entries (id) on delete set null;

-- ---------------------------------------------------------------------------
-- 8. Emails: the wording (federation default, per-competition override) and a log
-- ---------------------------------------------------------------------------
create table if not exists public.email_templates (
  id uuid primary key default gen_random_uuid(),
  competition_id uuid references public.competitions (id) on delete cascade,   -- null = the federation default
  kind text not null check (kind in ('entry_confirmed', 'entry_copy', 'waiting_joined', 'offer', 'offer_reminder',
    'offer_expired', 'entry_cancelled', 'lifting_order', 'priority_entry')),
  subject text not null,
  body_md text not null,
  unique nulls not distinct (competition_id, kind)
);
create table if not exists public.email_log (
  id uuid primary key default gen_random_uuid(),
  kind text not null,
  to_email text not null,
  entry_id uuid references public.entries (id) on delete set null,
  waiting_id uuid references public.waiting_list (id) on delete set null,
  provider_id text not null default '',                   -- Resend's id for the message
  status text not null default 'sent' check (status in ('sent', 'failed')),
  error text not null default '',
  sent_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- 9. Lifting order (phase 2)
-- ---------------------------------------------------------------------------
create table if not exists public.lifting_orders (
  competition_id uuid primary key references public.competitions (id) on delete cascade,
  status text not null default 'draft' check (status in ('draft', 'published')),
  published_as text check (published_as in ('provisional', 'final')),
  published_at timestamptz,
  prime_time_enabled boolean not null default false,       -- the top lifters by GL points in their own session(s)
  prime_time_men integer not null default 14,              -- one prime time session, two flights: the top 14 men and the top 14 women by best GL
  prime_time_women integer not null default 14,
  max_full_power_per_flight integer not null default 14,
  max_per_flight integer not null default 20
);
create table if not exists public.lo_sessions (
  id uuid primary key default gen_random_uuid(),
  competition_id uuid not null references public.competitions (id) on delete cascade,
  day integer not null,
  session_no integer not null,
  platform integer not null default 1,
  name text not null default '',                           -- e.g. "Prime Time"
  is_prime_time boolean not null default false,
  weigh_in_at timestamptz,
  lift_off_at timestamptz,
  awards_at timestamptz,
  unique (competition_id, day, session_no, platform)
);
create table if not exists public.lo_flights (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.lo_sessions (id) on delete cascade,
  letter text not null,                                    -- runs on through a day (A, B, C ...) and starts again each day, as in OpenLifter
  locked boolean not null default false
);
create table if not exists public.lo_assignments (
  entry_id uuid primary key references public.entries (id) on delete cascade,
  flight_id uuid not null references public.lo_flights (id) on delete cascade,
  position integer not null default 0,
  locked boolean not null default false,
  lot_number integer,
  reason text not null default ''                          -- why the auto sort put them here
);
alter table public.lifting_orders add column if not exists days integer check (days is null or days between 1 and 6);
alter table public.lifting_orders add column if not exists sessions integer check (sessions is null or sessions between 1 and 24);
alter table public.lifting_orders add column if not exists seconds_per_attempt integer not null default 45 check (seconds_per_attempt between 15 and 180);
alter table public.lifting_orders add column if not exists show_glp boolean not null default true;
alter table public.lifting_orders add column if not exists show_total boolean not null default true;
alter table public.lifting_orders add column if not exists women_first boolean not null default true;
alter table public.lifting_orders add column if not exists updated_at timestamptz not null default now();

-- Saves the whole lifting order for a competition in one step (the builder sends everything it has). Entries team only.
--   p = { settings: {days, sessions, max_full_power, max_per_flight, prime_time, prime_women, prime_men, women_first},
--         sessions: [ { day, session_no, prime, name, weigh_in_at, lift_off_at, awards_at,
--                       flights: [ { letter, locked, lifters: [ { entry_id, locked, lot_number, reason } ] } ] } ] }
-- A lifter's position is their place in the list. Everyone must be an entered (paid or free) lifter in this competition, once only.
create or replace function public.lifting_order_save(c uuid, p jsonb) returns void
language plpgsql security definer set search_path = public
as $$
declare s jsonb; f jsonb; l jsonb; v_sess uuid; v_flight uuid; i integer; j integer; k integer; seen uuid[] := '{}'; eid uuid; st jsonb := coalesce(p->'settings', '{}'::jsonb); letters text[] := '{}';
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if not exists (select 1 from public.competitions where id = c) then raise exception 'not_found'; end if;
  if jsonb_typeof(coalesce(p->'sessions', '[]'::jsonb)) <> 'array' then raise exception 'invalid:sessions'; end if;
  insert into public.lifting_orders (competition_id, prime_time_enabled, prime_time_women, prime_time_men, max_full_power_per_flight, max_per_flight, days, sessions, women_first, seconds_per_attempt, show_glp, show_total, updated_at)
    values (c, coalesce((st->>'prime_time')::boolean, false), coalesce((st->>'prime_women')::int, 14), coalesce((st->>'prime_men')::int, 14),
            coalesce((st->>'max_full_power')::int, 14), coalesce((st->>'max_per_flight')::int, 20), nullif(st->>'days', '')::int, nullif(st->>'sessions', '')::int, coalesce((st->>'women_first')::boolean, true), coalesce(nullif(st->>'seconds_per_attempt', '')::int, 45), coalesce((st->>'show_glp')::boolean, true), coalesce((st->>'show_total')::boolean, true), now())
    on conflict (competition_id) do update set prime_time_enabled = excluded.prime_time_enabled, prime_time_women = excluded.prime_time_women, prime_time_men = excluded.prime_time_men,
      max_full_power_per_flight = excluded.max_full_power_per_flight, max_per_flight = excluded.max_per_flight, days = excluded.days, sessions = excluded.sessions,
      women_first = excluded.women_first, seconds_per_attempt = excluded.seconds_per_attempt, show_glp = excluded.show_glp, show_total = excluded.show_total, updated_at = now();
  delete from public.lo_sessions where competition_id = c;                -- flights and placements go with them
  i := 0;
  for s in select * from jsonb_array_elements(coalesce(p->'sessions', '[]'::jsonb)) loop
    i := i + 1;
    insert into public.lo_sessions (competition_id, day, session_no, platform, name, is_prime_time, weigh_in_at, lift_off_at, awards_at)
      values (c, coalesce((s->>'day')::int, 1), coalesce((s->>'session_no')::int, i), 1, left(coalesce(s->>'name', ''), 80), coalesce((s->>'prime')::boolean, false),
              nullif(s->>'weigh_in_at', '')::timestamptz, nullif(s->>'lift_off_at', '')::timestamptz, nullif(s->>'awards_at', '')::timestamptz)
      returning id into v_sess;
    for f in select * from jsonb_array_elements(coalesce(s->'flights', '[]'::jsonb)) loop
      if coalesce(f->>'letter', '') = '' or (coalesce((s->>'day')::int, 1)::text || ':' || (f->>'letter')) = any (letters) then raise exception 'invalid:flight_letter'; end if;      -- letters start again each day
      letters := letters || (coalesce((s->>'day')::int, 1)::text || ':' || (f->>'letter'));
      insert into public.lo_flights (session_id, letter, locked) values (v_sess, left(f->>'letter', 4), coalesce((f->>'locked')::boolean, false)) returning id into v_flight;
      j := 0;
      for l in select * from jsonb_array_elements(coalesce(f->'lifters', '[]'::jsonb)) loop
        j := j + 1; eid := (l->>'entry_id')::uuid;
        if eid = any (seen) then raise exception 'invalid:duplicate_lifter'; end if;
        if not exists (select 1 from public.entries e where e.id = eid and e.competition_id = c and e.status in ('paid', 'comped')) then raise exception 'invalid:lifter'; end if;
        seen := seen || eid;
        insert into public.lo_assignments (entry_id, flight_id, position, locked, lot_number, reason)
          values (eid, v_flight, j, coalesce((l->>'locked')::boolean, false), nullif(l->>'lot_number', '')::int, left(coalesce(l->>'reason', ''), 300));
      end loop;
    end loop;
  end loop;
end $$;
-- Publish or unpublish the lifting order. Published: the calendar's "View entries" link becomes "View lifting order" and the order is
-- public (without lot numbers). It is provisional until the entries team marks it final. Entries team only.
alter table public.lifting_orders add column if not exists final_at timestamptz;       -- set when the entries team marks the order final (only possible once entries have closed)
create or replace function public.lifting_order_publish(c uuid, publish boolean) returns text
language plpgsql security definer set search_path = public
as $$
declare v_as text;
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if publish then
    if not exists (select 1 from public.lo_assignments a join public.lo_flights f on f.id = a.flight_id
                   join public.lo_sessions s on s.id = f.session_id where s.competition_id = c) then
      raise exception 'invalid:empty_order';
    end if;
    -- Provisional until the entries team marks it final (lifting_order_finalise), which keeps it final if it is unpublished and published again.
    select case when lo.final_at is not null then 'final' else 'provisional' end into v_as from public.lifting_orders lo where lo.competition_id = c;
    update public.lifting_orders set status = 'published', published_as = coalesce(v_as, 'provisional'), published_at = now() where competition_id = c;
    return coalesce(v_as, 'provisional');
  else
    update public.lifting_orders set status = 'draft', published_as = null, published_at = null where competition_id = c;
    return 'draft';
  end if;
end $$;
revoke all on function public.lifting_order_publish(uuid, boolean) from public, anon;
grant execute on function public.lifting_order_publish(uuid, boolean) to authenticated;

-- What the public lifting order page reads: one row per lifter, never lot numbers, emails or dates of birth.
create or replace view public.lifting_order_public as
select s.competition_id, s.day, s.session_no, s.name as session_name, s.is_prime_time, s.weigh_in_at, s.lift_off_at,
       f.letter as flight, a.position,
       coalesce(nullif(e.display_name, ''), e.full_name) as name, e.club, wc.label as weight_class,
       public.age_category_on(e.date_of_birth, c.start_date) as age_category,
       e.event, e.instagram, e.openipf_url, e.best_total_kg, e.best_glp, lo.published_as, s.awards_at, lo.seconds_per_attempt, lo.show_glp, lo.show_total
from public.lifting_orders lo
join public.lo_sessions s on s.competition_id = lo.competition_id
join public.lo_flights f on f.session_id = s.id
join public.lo_assignments a on a.flight_id = f.id
join public.entries e on e.id = a.entry_id and e.status in ('paid', 'comped')
join public.competitions c on c.id = lo.competition_id and c.published
left join public.weight_classes wc on wc.id = e.weight_class_id
where lo.status = 'published';
grant select on public.lifting_order_public to anon, authenticated;

-- The same rows for the entries team, whether or not the order is published, for the preview link (/lifting-order/<slug>?preview=1).
create or replace function public.lifting_order_preview(c uuid) returns setof public.lifting_order_public
language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  return query
  select s.competition_id, s.day, s.session_no, s.name, s.is_prime_time, s.weigh_in_at, s.lift_off_at,
         f.letter, a.position,
         coalesce(nullif(e.display_name, ''), e.full_name), e.club, wc.label,
         public.age_category_on(e.date_of_birth, co.start_date),
         e.event, e.instagram, e.openipf_url, e.best_total_kg, e.best_glp, coalesce(lo.published_as, 'provisional'), s.awards_at, lo.seconds_per_attempt, lo.show_glp, lo.show_total
  from public.lifting_orders lo
  join public.competitions co on co.id = lo.competition_id
  join public.lo_sessions s on s.competition_id = lo.competition_id
  join public.lo_flights f on f.session_id = s.id
  join public.lo_assignments a on a.flight_id = f.id
  join public.entries e on e.id = a.entry_id and e.status in ('paid', 'comped')
  left join public.weight_classes wc on wc.id = e.weight_class_id
  where lo.competition_id = c;
end $$;
revoke all on function public.lifting_order_preview(uuid) from public, anon;
grant execute on function public.lifting_order_preview(uuid) to authenticated;

-- "Share with lifters": the email goes out from the waitlist Edge Function (service role only). These two functions give it
-- who to email (one address once, even for a parent entering two children) and whether entry is closed (final) or open
-- (provisional), and record when it was last shared.
alter table public.lifting_orders add column if not exists shared_at timestamptz;
alter table public.lifting_orders add column if not exists shared_as text check (shared_as in ('provisional', 'final'));
alter table public.lifting_orders add column if not exists shared_count integer;

create or replace function public.lifting_order_share_info(c uuid) returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'published', lo.status = 'published',
    'closed', (co.entries_closed_manually or (co.entry_closes is not null and co.entry_closes <= now())),
    'final', lo.final_at is not null,
    'people', coalesce((
      select jsonb_agg(jsonb_build_object('email', g.email, 'name', g.names) order by g.email)
      from (select lower(e.email) as email, string_agg(distinct e.full_name, ' and ') as names
              from public.entries e
              join public.lo_assignments a on a.entry_id = e.id
              join public.lo_flights f on f.id = a.flight_id
              join public.lo_sessions s on s.id = f.session_id and s.competition_id = c
             where e.competition_id = c and e.status in ('paid', 'comped') and coalesce(e.email, '') <> ''
             group by lower(e.email)) g), '[]'::jsonb))
  from public.lifting_orders lo join public.competitions co on co.id = lo.competition_id
  where lo.competition_id = c;
$$;
create or replace function public.lifting_order_mark_shared(c uuid, kind text, n integer) returns void
language sql security definer set search_path = public
as $$ update public.lifting_orders set shared_at = now(), shared_as = kind, shared_count = n where competition_id = c; $$;
revoke all on function public.lifting_order_share_info(uuid), public.lifting_order_mark_shared(uuid, text, integer) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.lifting_order_share_info(uuid), public.lifting_order_mark_shared(uuid, text, integer) to service_role;
  end if;
end $$;

revoke all on function public.lifting_order_save(uuid, jsonb) from public, anon;
grant execute on function public.lifting_order_save(uuid, jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- 10. Audit log: who did what and when, with before and after. Append only.
-- ---------------------------------------------------------------------------
create table if not exists public.audit_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  actor_id uuid,
  actor_email text not null default 'system',
  table_name text not null,
  row_id text not null default '',
  action text not null check (action in ('insert', 'update', 'delete')),
  before jsonb,
  after jsonb
);
create index if not exists audit_log_row on public.audit_log (table_name, row_id, at desc);

create or replace function public.audit_row() returns trigger
language plpgsql security definer set search_path = public, auth
as $$
declare who text := 'system'; rid text;
begin
  if auth.uid() is not null then
    select coalesce(u.email, 'unknown') into who from auth.users u where u.id = auth.uid();
  end if;
  rid := coalesce((to_jsonb(coalesce(new, old))->>'id'), (to_jsonb(coalesce(new, old))->>'entry_id'), '');
  -- Guardian details are kept for 30 days after the competition but the audit log is kept for years, so for that table
  -- the log records that something changed (and who by), never the details themselves.
  insert into public.audit_log (actor_id, actor_email, table_name, row_id, action, before, after)
  values (auth.uid(), coalesce(who, 'system'), tg_table_name, rid, lower(tg_op),
          case when tg_op <> 'INSERT' then case when tg_table_name = 'entry_private' then '{"redacted": "personal details"}'::jsonb else to_jsonb(old) end end,
          case when tg_op <> 'DELETE' then case when tg_table_name = 'entry_private' then '{"redacted": "personal details"}'::jsonb else to_jsonb(new) end end);
  return coalesce(new, old);
end;
$$;

do $$
declare t text;
begin
  foreach t in array array['entries', 'entry_private', 'entry_addons', 'payments', 'refunds', 'entry_settings', 'entry_stages',
                           'price_rules', 'addons', 'waiting_list', 'offers', 'invites', 'lifting_orders', 'lo_sessions',
                           'lo_flights', 'lo_assignments', 'editors', 'discount_codes'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.audit_row()', t || '_audit', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- 11. Money: who is owed what once entries close
--     payout_rules say, for each kind of money, who receives what percentage.
--     competition_settlement() turns the paid entries into "money to send".
-- ---------------------------------------------------------------------------
create table if not exists public.payout_rules (
  competition_id uuid not null references public.competitions (id) on delete cascade,
  category text not null check (category in ('entry', 'merch', 'photo')),
  payee_id uuid not null references public.payees (id),
  percent numeric(5, 2) not null check (percent between 0 and 100),
  primary key (competition_id, category, payee_id)
);
create table if not exists public.payouts (                -- a record that we have sent the money
  id uuid primary key default gen_random_uuid(),
  competition_id uuid not null references public.competitions (id) on delete restrict,
  payee_id uuid not null references public.payees (id),
  amount_pence integer not null check (amount_pence > 0),
  paid_on date not null,
  reference text not null default '',
  created_by text not null default ''
);

-- One row per payee: what they are owed, split by kind of money, less their share of Stripe fees.
-- Refunded and cancelled entries are left out of the takings, but Stripe keeps its fee on them,
-- so every fee still counts. The rows add up: sum(net) = takings - fees, provided each kind of money's
-- percentages total 100 and the federation has a rule row (0% is fine) to receive any leftover fee pence.
create or replace function public.competition_settlement(c uuid)
returns table (payee_id uuid, payee_name text, payee_kind text, entry_pence bigint, merch_pence bigint, photo_pence bigint,
               gross_pence bigint, fee_pence bigint, net_pence bigint)
language plpgsql stable security definer set search_path = public
as $$
#variable_conflict use_column
declare
  fees bigint; fed uuid; host uuid; start date; f_full integer; f_bench integer; f_sj integer;
begin
  -- Who is owed what is for the entries team only. (This function reads past the row level rules, so it checks for itself.)
  if not public.is_entries() then raise exception 'forbidden'; end if;
  select coalesce(sum(p.stripe_fee_pence), 0) into fees
    from public.payments p join public.entries e on e.id = p.entry_id
   where e.competition_id = c and p.status = 'succeeded';
  select py.id into fed from public.payees py where py.kind = 'federation' limit 1;
  select case when k.is_franchise then k.host_payee_id end, k.start_date, coalesce(k.fee_full_power_pence, 1200), coalesce(k.fee_bench_only_pence, 750), coalesce(k.fee_sub_junior_pence, 450)
    into host, start, f_full, f_bench, f_sj from public.competitions k where k.id = c;

  return query
  with live as (
    select e.id, e.price_pence, e.discount_pence, e.list_price_pence, e.event, e.date_of_birth,
           coalesce((select sum(ea.price_pence) from public.entry_addons ea where ea.entry_id = e.id), 0) as addons
      from public.entries e where e.competition_id = c and e.status in ('paid', 'comped')
  ),
  -- Entry money. cash is what the lifter actually paid for the entry; list is the entry fee before any discount. The federation
  -- keeps its fixed amount (never more than the fee), the host is paid the rest of the full fee, and the federation absorbs any
  -- discount: its share is whatever is left of the cash after the host has been paid (negative for a discounted entry).
  per_entry as (
    select l.id, l.price_pence - l.addons as cash,
           coalesce(l.list_price_pence, l.price_pence - l.addons + l.discount_pence) as list,
           case when l.event = 'bench_only' then f_bench when public.age_category_on(l.date_of_birth, start) = 'SJ' then f_sj else f_full end as std_fee
      from live l
  ),
  entry_parts as (
    select pe.id, pe.cash, case when host is null then 0 else pe.list - least(pe.list, pe.std_fee) end as host_pence from per_entry pe
  ),
  entry_rows as (
    select host as payee_id, coalesce(sum(ep.host_pence), 0)::bigint as pence from entry_parts ep where host is not null
    union all
    select fed, (coalesce(sum(ep.cash), 0) - coalesce(sum(ep.host_pence), 0))::bigint from entry_parts ep
  ),
  -- Merchandise and photo packages are shared by percentages set for the competition.
  money as (
    select a.kind as category, coalesce(sum(ea.price_pence), 0) as pence
      from (values ('merch'), ('photo')) as a(kind)
      left join public.addons ad on ad.competition_id = c and ad.kind = a.kind
      left join public.entry_addons ea on ea.addon_id = ad.id and ea.entry_id in (select id from live)
     group by a.kind
  ),
  raw as (
    select r.payee_id, m.category, r.percent, m.pence as category_pence, round(m.pence * r.percent / 100.0)::bigint as pence
      from money m join public.payout_rules r on r.competition_id = c and r.category = m.category
  ),
  -- Rounding each share can leave a penny over or short. When a category's shares add up to 100%, the difference goes to
  -- the payee with the biggest share, so the category always adds up exactly.
  split as (
    select payee_id, category,
           pence + case when sum(percent) over (partition by category) = 100
                         and row_number() over (partition by category order by percent desc, payee_id) = 1
                        then category_pence - sum(pence) over (partition by category) else 0 end as pence
      from raw
  ),
  -- Extras marked "paid to the federation" are the federation's own: all of it, no percentages.
  fed_extras as (
    select fed as payee_id, 'merch'::text as category, coalesce(sum(ea.price_pence), 0)::bigint as pence
      from public.addons ad join public.entry_addons ea on ea.addon_id = ad.id and ea.entry_id in (select id from live)
     where ad.competition_id = c and ad.kind = 'federation' having coalesce(sum(ea.price_pence), 0) > 0
  ),
  parts as (
    select er.payee_id, 'entry'::text as category, er.pence from entry_rows er
    union all select s.payee_id, s.category, s.pence from split s
    union all select fe.payee_id, fe.category, fe.pence from fed_extras fe
  ),
  per_payee as (
    select pt.payee_id,
           sum(case when pt.category = 'entry' then pt.pence else 0 end)::bigint as entry_pence,
           sum(case when pt.category = 'merch' then pt.pence else 0 end)::bigint as merch_pence,
           sum(case when pt.category = 'photo' then pt.pence else 0 end)::bigint as photo_pence,
           sum(pt.pence)::bigint as gross_pence
      from parts pt group by pt.payee_id
  )
  -- Stripe's fees (on every payment, refunded ones too) are all paid by the federation.
  select pp.payee_id, py.name, py.kind, pp.entry_pence, pp.merch_pence, pp.photo_pence, pp.gross_pence,
         (case when pp.payee_id = fed then fees else 0 end)::bigint,
         (pp.gross_pence - case when pp.payee_id = fed then fees else 0 end)::bigint
    from per_payee pp join public.payees py on py.id = pp.payee_id
   order by (py.kind = 'federation'), py.name;
end;
$$;
revoke all on function public.competition_settlement(uuid) from public, anon;
grant execute on function public.competition_settlement(uuid) to authenticated;   -- and the function itself checks the caller is on the entries team

-- ---------------------------------------------------------------------------
-- 12. Volunteers, points and priority entry (phase 3)
-- ---------------------------------------------------------------------------
-- The first, unused placeholder tables are replaced by the vol_* tables below (nothing was ever stored in them).
drop table if exists public.rota_signups cascade;
drop table if exists public.rota_slots cascade;
drop table if exists public.volunteer_roles cascade;

-- People who volunteer or help: one row per email address (sign-ups, referees, anyone the coordinator adds).
create table if not exists public.vol_people (
  email text primary key check (email = lower(email)),
  full_name text not null,
  mobile text not null default '',
  tshirt text not null default '' check (tshirt in ('', 'XS', 'S', 'M', 'L', 'XL', '2XL', '3XL', '4XL', '5XL')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  committee boolean not null default false,                 -- part of the committee or executive: earns points each quarter
  committee_from date,                                      -- the day they were ticked
  committee_until date                                      -- the last day they were part of it (when unticked)
);
alter table public.vol_people add column if not exists committee boolean not null default false;
alter table public.vol_people add column if not exists priority_emails boolean not null default true;   -- false: asked us to stop the automatic priority link emails (they keep their points)
alter table public.vol_people add column if not exists committee_from date;
alter table public.vol_people add column if not exists committee_until date;
-- The roles. on_form: volunteers can say they are happy to do it. The others (referees, technical controller, session manager,
-- platform manager, jury, co-ordinators) are filled in by the coordinator, who picks from the pool.
create table if not exists public.vol_roles (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  area text not null default 'session' check (area in ('session', 'setup', 'teardown')),
  on_form boolean not null default false,
  default_places integer not null default 1,
  points integer not null default 1,
  sort_order integer not null default 0
);
insert into public.vol_roles (name, area, on_form, default_places, points, sort_order) values
  ('Chief referee', 'session', false, 1, 1, 10),
  ('Side referee', 'session', false, 2, 1, 20),
  ('Technical controller', 'session', false, 1, 1, 30),
  ('Jury', 'session', false, 0, 1, 35),
  ('Session manager', 'session', false, 1, 1, 40),
  ('Table', 'session', true, 2, 1, 50),
  ('MC', 'session', true, 1, 1, 60),
  ('Platform manager', 'session', false, 1, 1, 70),
  ('Platform crew', 'session', true, 4, 1, 80),
  ('Warm-up / runner', 'session', true, 1, 1, 90),
  ('Ad-hoc', 'session', false, 2, 1, 100),
  ('Set up co-ordinator', 'setup', false, 1, 1, 110),
  ('Set up crew', 'setup', true, 6, 1, 120),
  ('Tear down co-ordinator', 'teardown', false, 1, 1, 130),
  ('Tear down crew', 'teardown', true, 6, 1, 140)
on conflict (name) do nothing;
-- One per competition: is sign-up open, and is the rota published.
create table if not exists public.vol_rota (
  competition_id uuid primary key references public.competitions (id) on delete cascade,
  signup_open boolean not null default false,
  offer_tshirts boolean not null default true,
  intro text not null default '',
  status text not null default 'draft' check (status in ('draft', 'published')),
  published_at timestamptz
);
alter table public.vol_rota add column if not exists signup_closes_at timestamptz;        -- sign-up turns itself off at this moment (optional)
-- The sessions to staff (a lifting session, set up, tear down) and the places in each.
create table if not exists public.vol_sessions (
  id uuid primary key default gen_random_uuid(),
  competition_id uuid not null references public.competitions (id) on delete cascade,
  area text not null default 'session' check (area in ('session', 'setup', 'teardown')),
  label text not null,
  when_text text not null default '',
  jury boolean not null default false,
  sort_order integer not null default 0
);
create index if not exists vol_sessions_comp on public.vol_sessions (competition_id, sort_order);
create table if not exists public.vol_places (
  id uuid primary key default gen_random_uuid(),
  vol_session_id uuid not null references public.vol_sessions (id) on delete cascade,
  role_id uuid not null references public.vol_roles (id),
  position integer not null default 1,
  email text check (email is null or email = lower(email)),
  person_name text not null default '',
  status text not null default 'planned' check (status in ('planned', 'arrived', 'no_show', 'cancelled')),
  updated_at timestamptz not null default now()
);
create index if not exists vol_places_session on public.vol_places (vol_session_id);
-- What people said on the form: who, and which roles in which sessions they are happy to do.
create table if not exists public.vol_signups (
  id uuid primary key default gen_random_uuid(),
  competition_id uuid not null references public.competitions (id) on delete cascade,
  email text not null check (email = lower(email)),
  full_name text not null,
  mobile text not null default '',
  tshirt text not null default '',
  note text not null default '',
  created_at timestamptz not null default now(),
  unique (competition_id, email)
);
create table if not exists public.vol_signup_roles (
  signup_id uuid not null references public.vol_signups (id) on delete cascade,
  vol_session_id uuid not null references public.vol_sessions (id) on delete cascade,
  role_id uuid not null references public.vol_roles (id),
  primary key (signup_id, vol_session_id, role_id)
);

-- Append only. A balance is the sum of unexpired rows; spending uses the oldest first.
create table if not exists public.points_ledger (
  id bigint generated always as identity primary key,
  email text not null check (email = lower(email)),
  delta integer not null,                                  -- positive earned, negative spent
  reason text not null,
  signup_id uuid,
  entry_id uuid references public.entries (id),
  earned_at timestamptz not null default now(),
  expires_at timestamptz                                   -- 24 months after earning, for earned rows
);
create index if not exists points_ledger_email on public.points_ledger (email);

-- ---------------------------------------------------------------------------
-- 13. Public views: only what the website is allowed to show
-- ---------------------------------------------------------------------------
-- The entries list (shown before a lifting order is published): no emails, no private flags.
create or replace view public.entries_public as
select e.id, e.competition_id,
       coalesce(nullif(e.display_name, ''), e.full_name) as name,
       e.club, wc.label as weight_class, e.sex,
       public.age_category_on(e.date_of_birth, c.start_date) as age_category,
       e.event, e.equipment, e.instagram, e.openipf_url, e.best_total_kg, e.paid_at, e.is_guest
from public.entries e
join public.competitions c on c.id = e.competition_id
left join public.weight_classes wc on wc.id = e.weight_class_id
where e.status in ('paid', 'comped');

-- The waiting list: name and position only.
create or replace view public.waiting_list_public as
select w.competition_id, w.full_name as name,
       row_number() over (partition by w.competition_id order by w.joined_at)::int as position
from public.waiting_list w
where w.status in ('waiting', 'offered');

-- The public calendar view again, now with the waiting list switching on by itself: for online entry, "full" is simply
-- "no places left". Everything else is as in schema.sql.
drop view if exists public.competitions_public;
create view public.competitions_public as
select
  k.id, k.name, k.description, k.label, k.kind, k.start_date, k.end_date, k.start_time, k.end_time,
  k.venue_name, k.venue_address, k.map_url, k.capacity,
  k.entry_opens, k.entry_closes, (k.entries_full or k.auto_full) as entries_full,
  case
    when not (k.entries_full or k.auto_full)
     and not k.entries_closed_manually
     and (k.entry_opens is null or k.entry_opens <= now())
     and (k.entry_closes is null or k.entry_closes > now())
    then case when k.entry_method = 'yne' and k.slug <> '' then '/enter?c=' || k.slug
              when k.entry_method = 'external' then k.entry_url
              else '' end
    else ''
  end as entry_url,
  k.entry_method,
  case when k.entry_method = 'yne' and k.auto_full and k.slug <> '' then '/enter?c=' || k.slug else '' end as waitlist_url,
  k.lifting_order_url,
  k.openipf_url,
  k.slug,
  exists (select 1 from public.lifting_orders lo where lo.competition_id = k.id and lo.status = 'published') as lifting_published,
  k.entries_closed_manually,
  k.is_university,
  exists (select 1 from public.vol_rota v where v.competition_id = k.id and v.signup_open and coalesce(v.signup_closes_at, 'infinity') > now()) as volunteers_open,
  exists (select 1 from public.vol_rota v where v.competition_id = k.id and v.status = 'published') as rota_published
from (
  select c.*, (c.entry_method = 'yne' and not c.entries_closed_manually and (c.entry_opens is null or c.entry_opens <= now())
               and (c.entry_closes is null or c.entry_closes > now()) and public.places_open(c.id) < 1) as auto_full
    from public.competitions c where c.published
) k;
grant select on public.competitions_public to anon, authenticated;

-- The state of entry for a competition card or page.
drop view if exists public.competition_entry_state;
create view public.competition_entry_state as
select c.id as competition_id, c.capacity, public.places_open(c.id) as places_left,
       c.entry_method, c.entries_closed_manually, c.entry_opens, c.entry_closes
from public.competitions c
left join public.entry_settings es on es.competition_id = c.id
where c.published;

-- ---------------------------------------------------------------------------
-- 14. Row level security
--     Rule of thumb: nothing about people is readable by the public except
--     through the views above. The entries team (and admins) see everything to
--     do with entries. Admins alone change roles and the people lists.
-- ---------------------------------------------------------------------------
do $$
declare t text;
begin
  -- Settings that the public competition page needs to read: public read, admins and the entries team write.
  foreach t in array array['entry_settings', 'entry_stages', 'price_rules', 'addons', 'addon_options', 'addon_images',
                           'qualifying_totals', 'weight_classes', 'divisions', 'clubs'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "public read" on public.%I', t);
    execute format('create policy "public read" on public.%I for select to anon, authenticated using (true)', t);
    execute format('drop policy if exists "entries write" on public.%I', t);
    execute format('create policy "entries write" on public.%I for all to authenticated using (public.is_entries()) with check (public.is_entries())', t);
  end loop;
  -- Everything about people and money: the entries team only (admins included).
  -- payees and hosts are here because they hold contact emails and our commercial split.
  foreach t in array array['federation_fees', 'discount_codes', 'payees', 'hosts', 'entries', 'entry_private', 'entry_addons', 'payments', 'refunds', 'stripe_events', 'waiting_list', 'offers',
                           'invites', 'email_log', 'payout_rules', 'payouts', 'lifting_orders', 'lo_sessions', 'lo_flights',
                           'lo_assignments', 'competition_redirects', 'points_ledger', 'vol_people', 'vol_roles', 'vol_rota', 'vol_sessions', 'vol_places', 'vol_signups', 'vol_signup_roles'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "entries team" on public.%I', t);
    execute format('create policy "entries team" on public.%I for all to authenticated using (public.is_entries()) with check (public.is_entries())', t);
  end loop;
end $$;
-- A published lifting order is public (the page reads these three).
drop policy if exists "public read published" on public.lifting_orders;
create policy "public read published" on public.lifting_orders for select to anon, authenticated using (status = 'published');
drop policy if exists "public read published" on public.lo_sessions;
create policy "public read published" on public.lo_sessions for select to anon, authenticated
  using (exists (select 1 from public.lifting_orders l where l.competition_id = lo_sessions.competition_id and l.status = 'published'));
-- The volunteer tables are for the entries team only. The public sign-up form and the published rota go through
-- functions and a view (section 17), so no emails or mobile numbers are ever readable.
-- Email wording: the entries team writes it; nobody else needs to read it.
alter table public.email_templates enable row level security;
drop policy if exists "entries team" on public.email_templates;
create policy "entries team" on public.email_templates for all to authenticated using (public.is_entries()) with check (public.is_entries());
-- Audit log: readable by the entries team, written only by the trigger. No update or delete is possible.
alter table public.audit_log enable row level security;
drop policy if exists "entries read" on public.audit_log;
create policy "entries read" on public.audit_log for select to authenticated using (public.is_entries());

-- ---------------------------------------------------------------------------
-- 15. Grants
-- ---------------------------------------------------------------------------
grant select on public.clubs, public.entry_settings, public.entry_stages, public.price_rules, public.addons, public.addon_options,
                public.addon_images, public.qualifying_totals, public.weight_classes, public.divisions, public.payees,
                public.hosts, public.lifting_orders, public.lo_sessions to anon;
grant select on public.entries_public, public.waiting_list_public, public.competition_entry_state to anon, authenticated;
grant select, insert, update, delete on
  public.entry_settings, public.entry_stages, public.price_rules, public.addons, public.addon_options, public.addon_images,
  public.qualifying_totals, public.weight_classes, public.divisions, public.payees, public.hosts,
  public.federation_fees, public.discount_codes, public.entries, public.entry_private, public.entry_addons, public.payments, public.refunds, public.stripe_events,
  public.waiting_list, public.offers, public.invites, public.email_templates, public.email_log, public.payout_rules,
  public.payouts, public.lifting_orders, public.lo_sessions, public.lo_flights, public.lo_assignments,
  public.competition_redirects, public.points_ledger, public.vol_people, public.vol_roles, public.vol_rota, public.vol_sessions, public.vol_places, public.vol_signups, public.vol_signup_roles
  to authenticated;
grant select on public.audit_log to authenticated;
-- The audit log and points ledger are append only: nobody gets update or delete on them.
revoke update, delete on public.audit_log, public.points_ledger from authenticated;

-- ---------------------------------------------------------------------------
-- 16. Starting an entry (phase 1A)
--     Called only by the payment function (service role), never by the browser.
--     In one step it checks the rules, works out the price and holds a place, so two
--     people can never take the last place. Errors carry a short code the form turns
--     into plain words: closed, not_open, full, already_entered, invalid:<what>, no_price.
-- ---------------------------------------------------------------------------
create or replace function public.start_entry(p jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  c public.competitions%rowtype;
  s public.entry_settings%rowtype;
  v_email text := lower(trim(coalesce(p->>'email', '')));
  v_name text := trim(coalesce(p->>'full_name', ''));
  v_dob date;
  v_sex text := p->>'sex';
  v_event text := p->>'event';
  v_equip text := p->>'equipment';
  v_class uuid := nullif(p->>'weight_class_id', '')::uuid;
  v_stage uuid;
  v_price integer;
  v_cat text;
  v_age integer;
  v_entry uuid;
  v_expires timestamptz;
  v_access boolean;
  v_invite uuid;
  v_bp text := lower(trim(coalesce(p->>'bp_number', '')));
  v_d public.divisions%rowtype;
  v_guest boolean;
  v_club text;
  v_disc jsonb;
  v_code_id uuid;
  v_discount integer := 0;
  v_free boolean := false;
  v_extras integer := 0;
  v_lines jsonb := '[]'::jsonb;
  v_x jsonb;
  v_ad public.addons%rowtype;
  v_opt public.addon_options%rowtype;
  v_seen uuid[] := '{}';
  v_entry_price integer;
  v_offer uuid;
  v_wait uuid;
begin
  -- "TBC" and the like are accepted when someone does not have their number yet; they are not a number to compare.
  if v_bp ~ '^(tbc|tbd|n/?a|none|unknown|pending|\?+|-+|x+|0+)$' then v_bp := ''; end if;
  select * into c from public.competitions where id = (p->>'competition_id')::uuid for update;   -- one at a time per competition
  if not found or c.entry_method <> 'yne' then raise exception 'closed'; end if;
  -- Unpublished (test) competitions can only be entered by the entries team, previewing: the payment function
  -- sets allow_unpublished after checking the caller's login. It is never taken from the browser.
  if not c.published and not coalesce((p->>'allow_unpublished')::boolean, false) then raise exception 'closed'; end if;
  select * into s from public.entry_settings where competition_id = c.id;
  if not found then raise exception 'closed'; end if;
  -- Places, opening and closing are set once, on the competition (Calendar).
  if c.entries_closed_manually or coalesce(c.entry_closes, 'infinity') <= now() then raise exception 'closed'; end if;
  if c.entry_opens is not null and c.entry_opens > now() then
    -- Priority entry opens one day before general entry, for people with a personal link made for their email.
    if c.entry_opens - make_interval(hours => s.priority_hours) <= now() and coalesce(p->>'invite', '') <> '' then
      select i.id into v_invite from public.invites i
        where i.competition_id = c.id and i.email = v_email and i.used_at is null and (i.expires_at is null or i.expires_at > now())
          and i.token_hash = encode(sha256(convert_to(p->>'invite', 'UTF8')), 'hex');
      if v_invite is null then
        if exists (select 1 from public.entries where competition_id = c.id and email = v_email and status in ('paid', 'comped')) then raise exception 'already_entered'; end if;
        raise exception 'not_open';
      end if;
    else
      raise exception 'not_open';
    end if;
  end if;
  select id into v_stage from public.entry_stages
    where competition_id = c.id and kind = 'general' order by opens_at desc limit 1;     -- null unless stages are used (later phases)

  -- The person
  if v_name = '' then raise exception 'invalid:full_name'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid:email'; end if;
  begin v_dob := (p->>'date_of_birth')::date; exception when others then raise exception 'invalid:date_of_birth'; end;
  if v_dob is null or v_dob > c.start_date or v_dob < date '1900-01-01' then raise exception 'invalid:date_of_birth'; end if;
  v_age := public.age_on(v_dob, c.start_date);
  -- Age category and the minimum age go by the calendar year (the year they turn the age); only the under-18 guardian rule uses the exact age on the day.
  if public.age_category_on(v_dob, c.start_date) = 'under14' then raise exception 'invalid:too_young'; end if;
  if v_sex not in ('M', 'F') then raise exception 'invalid:sex'; end if;
  if not (v_event = any (s.events)) then raise exception 'invalid:event'; end if;
  if not (v_equip = any (s.equipment)) then raise exception 'invalid:equipment'; end if;
  -- Needed whenever the competition asks for it, or checks a minimum GL or a qualifying total (even if an older save left the mode as optional).
  if (s.openipf_mode = 'required' or s.qualification_mode in ('glp', 'totals')) and coalesce(p->>'openipf_url', '') !~* '^https://(www\.)?openipf\.org/.+' then raise exception 'invalid:openipf'; end if;
  if v_class is null or not exists (select 1 from public.weight_classes w where w.id = v_class and w.sex = v_sex and w.active
      and (w.min_age_category = '' or w.min_age_category = public.age_category_on(v_dob, c.start_date))) then
    raise exception 'invalid:weight_class';
  end if;

  -- The federation they belong to, and their club. Anyone outside our own division is a guest, and guests can only
  -- enter some days after entry opens. (The entries team checks the membership number by hand afterwards.)
  select * into v_d from public.divisions where id = nullif(p->>'division_id', '')::uuid;
  if not found then raise exception 'invalid:division'; end if;
  v_guest := not v_d.is_home;
  if v_guest and c.entry_opens is not null and now() < c.entry_opens + make_interval(days => s.guest_delay_days) then raise exception 'guest_not_open'; end if;
  -- Club: optional, and only ever one from the EPA list (so it is stored exactly as the list spells it).
  v_club := btrim(coalesce(p->>'club', ''));
  if lower(v_club) = 'unattached' then v_club := ''; end if;
  if c.is_university then
    -- a university competition: lifters must name a university. They pick from our list, or choose "other" and type the name
    -- (we take their word for it; nothing is checked).
    if lower(v_club) = '__other__' then
      v_club := btrim(coalesce(p->>'club_other', ''));
      if v_club = '' or length(v_club) > 120 then raise exception 'invalid:university_other'; end if;
    else
      if v_club = '' then raise exception 'invalid:university'; end if;
      select name into v_club from public.universities where name_key = lower(v_club) and active;
      if not found then raise exception 'invalid:university'; end if;
    end if;
  elsif v_club <> '' then
    select name into v_club from public.clubs where name_key = lower(v_club) and active;
    if not found then raise exception 'invalid:club'; end if;
  end if;

  -- Under 18 on the day: a named parent or guardian and their consent are required. Adults are never asked.
  if v_age < 18 and (coalesce(trim(p->>'guardian_name'), '') = '' or coalesce(trim(p->>'guardian_phone'), '') = ''
       or coalesce(trim(p->>'guardian_email'), '') = '' or not coalesce((p->>'guardian_consent')::boolean, false)) then
    raise exception 'invalid:guardian';
  end if;
  v_access := coalesce((p->>'access_needs')::boolean, false);

  -- Not already in. A lifter who comes back mid-payment simply replaces their earlier hold.
  if exists (select 1 from public.entries where competition_id = c.id and email = v_email and status in ('paid', 'comped')) then
    raise exception 'already_entered';
  end if;
  -- One lifter, one place: the same membership number cannot take a second place under another email.
  if v_bp <> '' and exists (select 1 from public.entries where competition_id = c.id and status in ('paid', 'comped') and lower(bp_number) = v_bp) then
    raise exception 'duplicate_bp';
  end if;
  update public.entries set status = 'cancelled', cancelled_at = now(), cancel_reason = 'replaced by a new attempt'
    where competition_id = c.id and status = 'held' and (email = v_email or (v_bp <> '' and lower(bp_number) = v_bp));

  -- Someone with a place offered from the waiting list (a personal link made for their email) may take it even though the
  -- competition is full: the place is being held for them.
  if btrim(coalesce(p->>'offer', '')) <> '' then
    select o.id, w.id into v_offer, v_wait from public.offers o join public.waiting_list w on w.id = o.waiting_id
      where w.competition_id = c.id and w.email = v_email and o.outcome is null and o.expires_at > now()
        and o.token_hash = encode(sha256(convert_to(btrim(p->>'offer'), 'UTF8')), 'hex');
  end if;
  if v_offer is null and public.places_open(c.id) < 1 then raise exception 'full'; end if;

  -- Price: first matching rule wins.
  v_cat := public.age_category_on(v_dob, c.start_date);
  select r.price_pence into v_price from public.price_rules r
    where r.competition_id = c.id
      and (r.event is null or r.event = v_event)
      and (r.equipment is null or r.equipment = v_equip)
      and (r.age_category is null or r.age_category = v_cat)
    order by r.sort_order, r.label limit 1;
  -- A price of nothing is never accepted here: online entry always takes a payment. (Free places are added by the entries team.)
  if v_price is null or v_price < 1 then raise exception 'no_price'; end if;

  -- A discount code, if one was given. A code that takes the whole price off makes this a free entry.
  if btrim(coalesce(p->>'discount_code', '')) <> '' then
    v_disc := public.discount_apply(p->>'discount_code', c.id, v_email, v_price);
    if not (v_disc->>'ok')::boolean then raise exception 'discount_%', v_disc->>'error'; end if;
    v_code_id := (v_disc->>'id')::uuid; v_discount := (v_disc->>'discount_pence')::int; v_price := (v_disc->>'price_pence')::int;
  end if;
  v_entry_price := v_price;

  -- Extras (a photo package, merchandise): each one must belong to this competition, be in stock, and have a size if it has sizes.
  -- Extras are not discounted. The entry's price_pence is the total the lifter pays: entry fee plus extras.
  if jsonb_typeof(p->'extras') = 'array' then
    if jsonb_array_length(p->'extras') > 10 then raise exception 'invalid:extras'; end if;
    for v_x in select * from jsonb_array_elements(p->'extras') loop
      begin select * into v_ad from public.addons where id = (v_x->>'id')::uuid and competition_id = c.id;
      exception when others then raise exception 'invalid:extras'; end;
      if not found or v_ad.id = any (v_seen) then raise exception 'invalid:extras'; end if;
      v_seen := v_seen || v_ad.id;
      v_opt := null;
      if exists (select 1 from public.addon_options o where o.addon_id = v_ad.id) then
        select * into v_opt from public.addon_options o where o.addon_id = v_ad.id and o.id = nullif(v_x->>'option_id', '')::uuid;
        if v_opt.id is null then raise exception 'invalid:extras'; end if;
      elsif coalesce(v_x->>'option_id', '') <> '' then raise exception 'invalid:extras'; end if;
      if v_ad.stock is not null and (select coalesce(sum(ea.quantity), 0) from public.entry_addons ea join public.entries e on e.id = ea.entry_id
           where ea.addon_id = v_ad.id and (e.status in ('paid', 'comped') or (e.status = 'held' and e.hold_expires_at > now()))) >= v_ad.stock then raise exception 'sold_out'; end if;
      if v_opt.id is not null and v_opt.stock is not null and (select coalesce(sum(ea.quantity), 0) from public.entry_addons ea join public.entries e on e.id = ea.entry_id
           where ea.option_id = v_opt.id and (e.status in ('paid', 'comped') or (e.status = 'held' and e.hold_expires_at > now()))) >= v_opt.stock then raise exception 'sold_out'; end if;
      v_extras := v_extras + v_ad.price_pence;
      v_lines := v_lines || jsonb_build_array(jsonb_build_object('addon_id', v_ad.id, 'option_id', v_opt.id, 'price', v_ad.price_pence));
    end loop;
  end if;
  v_price := v_entry_price + v_extras;
  v_free := v_price = 0;

  v_expires := now() + make_interval(mins => s.hold_minutes);
  insert into public.entries (competition_id, status, source, stage_id, email, full_name, display_name, bp_number, date_of_birth, sex,
      division_id, club, instagram, photo_ok, photo_opt_out, eligibility_confirmed, weight_class_id, equipment, event,
      openipf_url, price_pence, hold_expires_at, is_guest, paid_at, discount_code_id, discount_pence, list_price_pence)
    values (c.id, case when v_free then 'comped' else 'held' end, case when v_offer is not null then 'offer' else 'web' end, v_stage, v_email, v_name, trim(coalesce(p->>'display_name', '')), trim(coalesce(p->>'bp_number', '')), v_dob, v_sex,
      v_d.id, v_club, trim(coalesce(p->>'instagram', '')),
      coalesce((p->>'photo_ok')::boolean, false), coalesce((p->>'photo_opt_out')::boolean, false), coalesce((p->>'eligibility_confirmed')::boolean, false), v_class, v_equip, v_event,
      trim(coalesce(p->>'openipf_url', '')), v_price, case when v_free then null else v_expires end, v_guest, case when v_free then now() end, v_code_id, v_discount, v_entry_price + v_discount)
    returning id into v_entry;
  if v_wait is not null then update public.entries set waiting_id = v_wait where id = v_entry; end if;
  for v_x in select * from jsonb_array_elements(v_lines) loop
    insert into public.entry_addons (entry_id, addon_id, option_id, quantity, price_pence)
      values (v_entry, (v_x->>'addon_id')::uuid, nullif(v_x->>'option_id', '')::uuid, 1, (v_x->>'price')::int);
  end loop;
  insert into public.entry_private (entry_id, guardian_name, guardian_phone, guardian_email, guardian_consent, access_needs, delete_after)
    values (v_entry,
      case when v_age < 18 then trim(p->>'guardian_name') else '' end, case when v_age < 18 then trim(p->>'guardian_phone') else '' end,
      case when v_age < 18 then trim(p->>'guardian_email') else '' end, v_age < 18, v_access, coalesce(c.end_date, c.start_date) + 30);
  if v_invite is not null then update public.invites set entry_id = v_entry where id = v_invite; end if;
  if v_free then          -- a free entry is confirmed here, so the link is used and any points are spent now
    update public.invites set used_at = now() where entry_id = v_entry and used_at is null;
    perform public.points_spend_for_entry(v_entry);
  end if;
  return jsonb_build_object('entry_id', v_entry, 'price_pence', v_price, 'hold_expires_at', v_expires, 'competition', c.name, 'slug', c.slug, 'free', v_free, 'discount_pence', v_discount, 'extras_pence', v_extras);
end
$$;
revoke all on function public.start_entry(jsonb) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.start_entry(jsonb) to service_role;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- The waiting list (automatic). When a competition is full, people join (name and email). When a place frees up (a
-- cancellation, a refund, a hold that ran out, more places added) the person who has waited longest is offered it for
-- the offer window (48 hours by default) through a personal link. If they do not take it, it passes to the next.
-- The functions below do the bookkeeping; the waitlist Edge Function sends the emails and runs them on a timer.
-- All of them are for the service role only, except waitlist_remove (entries team).
-- ---------------------------------------------------------------------------
create or replace function public.waitlist_join(p jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  c public.competitions%rowtype;
  v_email text := lower(trim(coalesce(p->>'email', '')));
  v_name text := trim(coalesce(p->>'full_name', ''));
  w public.waiting_list%rowtype;
  v_pos integer;
  v_already boolean := false;
begin
  select * into c from public.competitions where id = (p->>'competition_id')::uuid;
  if not found or c.entry_method <> 'yne' then raise exception 'closed'; end if;
  if not c.published and not coalesce((p->>'allow_unpublished')::boolean, false) then raise exception 'closed'; end if;
  if c.entries_closed_manually or coalesce(c.entry_closes, 'infinity') <= now() then raise exception 'closed'; end if;
  if v_name = '' or char_length(v_name) > 120 then raise exception 'invalid:full_name'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or char_length(v_email) > 200 then raise exception 'invalid:email'; end if;
  if exists (select 1 from public.entries where competition_id = c.id and email = v_email and status in ('paid', 'comped')) then raise exception 'already_entered'; end if;
  if public.places_open(c.id) > 0 then raise exception 'not_full'; end if;
  select * into w from public.waiting_list where competition_id = c.id and email = v_email;
  if found then
    if w.status in ('waiting', 'offered') then
      v_already := true;
      update public.waiting_list set full_name = v_name where id = w.id;
    else
      -- they left or lapsed earlier: back to the end of the queue
      update public.waiting_list set status = 'waiting', full_name = v_name, joined_at = now() where id = w.id;
    end if;
  else
    insert into public.waiting_list (competition_id, email, full_name) values (c.id, v_email, v_name) returning * into w;
  end if;
  select count(*)::int into v_pos from public.waiting_list x
    where x.competition_id = c.id and x.status in ('waiting', 'offered') and x.joined_at <= (select joined_at from public.waiting_list where id = w.id);
  return jsonb_build_object('waiting_id', w.id, 'position', v_pos, 'competition', c.name, 'slug', c.slug,
    'already', v_already, 'window_hours', coalesce((select offer_window_hours from public.entry_settings where competition_id = c.id), 48));
end
$$;

-- Does this offer link work? (the entry page asks, so it can show the form instead of "full")
create or replace function public.waitlist_offer_info(p jsonb) returns jsonb
language sql stable security definer set search_path = public
as $$
  select coalesce((select jsonb_build_object('ok', true, 'name', w.full_name, 'email', w.email, 'expires_at', o.expires_at)
    from public.offers o join public.waiting_list w on w.id = o.waiting_id
   where w.competition_id = (p->>'competition_id')::uuid and o.outcome is null and o.expires_at > now()
     and o.token_hash = encode(sha256(convert_to(btrim(coalesce(p->>'offer', '')), 'UTF8')), 'hex')), jsonb_build_object('ok', false))
$$;

-- Housekeeping for one competition: marks offers taken up, ends offers that ran out, and lists reminders to send.
-- Returns what to email: [{kind: 'expired' | 'reminder', waiting_id, email, name, expires_at}]
create or replace function public.waitlist_sweep(c uuid) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  remind integer := coalesce((select offer_reminder_hours from public.entry_settings where competition_id = c), 12);
  out jsonb := '[]'::jsonb;
  r record;
begin
  -- taken up: they have a paid or free entry from the offer
  update public.offers o set outcome = 'entered'
    where o.outcome is null and exists (select 1 from public.waiting_list w join public.entries e on e.waiting_id = w.id
      where w.id = o.waiting_id and w.competition_id = c and e.status in ('paid', 'comped'));
  update public.waiting_list w set status = 'entered'
    where w.competition_id = c and w.status = 'offered' and exists (select 1 from public.entries e where e.waiting_id = w.id and e.status in ('paid', 'comped'));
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

-- Who should be offered a place now: the longest-waiting, as many as there are free places. Nobody once entries are closed,
-- and nobody if the competition is set to offer by hand.
create or replace function public.waitlist_candidates(c uuid) returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare k public.competitions%rowtype; n integer;
begin
  select * into k from public.competitions where id = c;
  if not found or k.entry_method <> 'yne' or k.entries_closed_manually or coalesce(k.entry_closes, 'infinity') <= now() then return '[]'::jsonb; end if;
  if not coalesce((select offer_automatic from public.entry_settings where competition_id = c), true) then return '[]'::jsonb; end if;
  n := public.places_left(c);
  if n < 1 then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('waiting_id', x.id, 'email', x.email, 'name', x.full_name) order by x.joined_at)
    from (select * from public.waiting_list where competition_id = c and status = 'waiting' order by joined_at limit n) x), '[]'::jsonb);
end
$$;

-- Makes the offer (the emailed token is never stored, only its hash). Rechecks there is still a place.
create or replace function public.waitlist_make_offer(wid uuid, token_hash text) returns timestamptz
language plpgsql security definer set search_path = public
as $$
declare w public.waiting_list%rowtype; hrs integer; v_exp timestamptz;
begin
  select * into w from public.waiting_list where id = wid for update;
  if not found or w.status <> 'waiting' then raise exception 'not_waiting'; end if;
  perform 1 from public.competitions where id = w.competition_id for update;       -- one at a time per competition
  if public.places_left(w.competition_id) < 1 then raise exception 'no_place'; end if;
  hrs := coalesce((select offer_window_hours from public.entry_settings where competition_id = w.competition_id), 48);
  v_exp := now() + make_interval(hours => hrs);
  insert into public.offers (waiting_id, token_hash, expires_at) values (wid, token_hash, v_exp);
  update public.waiting_list set status = 'offered' where id = wid;
  return v_exp;
end
$$;

-- If the email could not be sent, take the offer back so they keep their place in the queue.
create or replace function public.waitlist_unoffer(wid uuid) returns void
language plpgsql security definer set search_path = public
as $$
begin
  delete from public.offers where waiting_id = wid and outcome is null and not exists (select 1 from public.entries e where e.waiting_id = wid);
  update public.waiting_list set status = 'waiting' where id = wid and status = 'offered';
end
$$;

-- Competitions that have someone waiting or an offer open (what the timer works through).
create or replace function public.waitlist_competitions() returns jsonb
language sql stable security definer set search_path = public
as $$
  select coalesce(jsonb_agg(distinct w.competition_id), '[]'::jsonb) from public.waiting_list w where w.status in ('waiting', 'offered')
$$;

-- The entries team can take someone off the list (or withdraw an offer); the next person is then offered the place.
create or replace function public.waitlist_remove(wid uuid) returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  update public.offers set outcome = 'declined' where waiting_id = wid and outcome is null;
  update public.waiting_list set status = 'removed' where id = wid and status in ('waiting', 'offered');
end
$$;
revoke all on function public.waitlist_join(jsonb), public.waitlist_offer_info(jsonb), public.waitlist_sweep(uuid), public.waitlist_candidates(uuid),
  public.waitlist_make_offer(uuid, text), public.waitlist_unoffer(uuid), public.waitlist_competitions(), public.waitlist_remove(uuid) from public, anon, authenticated;
grant execute on function public.waitlist_remove(uuid) to authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.waitlist_join(jsonb), public.waitlist_offer_info(jsonb), public.waitlist_sweep(uuid), public.waitlist_candidates(uuid),
      public.waitlist_make_offer(uuid, text), public.waitlist_unoffer(uuid), public.waitlist_competitions() to service_role;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- OpenIPF: after an entry is paid, a background job reads the lifter's results from openipf.org and stores their best total and GL
-- points over the 12 months before the competition (for the same event and kit). The entry is then checked against the competition's
-- qualifying standard. The job is in the waitlist Edge Function (it runs on the same timer). Functions here are for the service role,
-- except openipf_recheck (entries team).
-- ---------------------------------------------------------------------------
-- The date the best total was lifted. It only breaks ties when a lifting order is sorted (the earlier date goes first).
alter table public.entries add column if not exists best_total_date date;

-- Changing the link starts the lookup again.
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
drop trigger if exists entries_openipf_reset on public.entries;
create trigger entries_openipf_reset before update of openipf_url on public.entries for each row execute function public.entries_openipf_reset();

-- Does this entry meet the competition's qualifying standard? 'unknown' when there is no standard or nothing found yet.
create or replace function public.qualification_of(eid uuid) returns text
language plpgsql stable security definer set search_path = public
as $$
declare e public.entries%rowtype; s public.entry_settings%rowtype; need numeric;
begin
  select * into e from public.entries where id = eid;
  if not found then return 'unknown'; end if;
  select * into s from public.entry_settings where competition_id = e.competition_id;
  if not found or s.qualification_mode = 'none' or e.openipf_status <> 'found' then return 'unknown'; end if;
  if s.qualification_mode = 'glp' then
    if s.qualification_glp is null then return 'unknown'; end if;
    return case when e.best_glp is not null and e.best_glp >= s.qualification_glp then 'met' else 'not_met' end;
  end if;
  select q.total_kg into need from public.qualifying_totals q where q.competition_id = e.competition_id and q.weight_class_id = e.weight_class_id;
  if need is null then return 'unknown'; end if;
  return case when e.best_total_kg is not null and e.best_total_kg >= need then 'met' else 'not_met' end;
end $$;

create or replace function public.recompute_qualification(c uuid) returns void
language sql security definer set search_path = public
as $$ update public.entries e set qualification = public.qualification_of(e.id) where e.competition_id = c $$;

-- Entries waiting for a lookup (paid or free, with a link). Entries with no link are marked skipped.
create or replace function public.openipf_pending(max_rows integer default 10) returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  update public.entries set openipf_status = 'skipped'
    where openipf_status = 'pending' and btrim(openipf_url) = '' and status in ('paid', 'comped');
  return coalesce((select jsonb_agg(x) from (
    select e.id, e.openipf_url as url, e.full_name as name, e.event, e.equipment, e.sex, k.start_date as comp_start
      from public.entries e join public.competitions k on k.id = e.competition_id
     where e.status in ('paid', 'comped') and btrim(e.openipf_url) <> ''
       and (e.openipf_status = 'pending' or (e.openipf_status = 'error' and e.openipf_tries < 5 and e.openipf_checked_at < now() - interval '30 minutes'))
     order by e.paid_at nulls last limit greatest(max_rows, 1)) x), '[]'::jsonb);
end $$;

-- Stores what the lookup found. p = {status: 'found' | 'not_found' | 'error', slug, name, best_total_kg, best_glp, best_total_date, note}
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

-- The entries team can ask for a fresh lookup of one entry.
create or replace function public.openipf_recheck(eid uuid) returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  update public.entries set openipf_status = case when btrim(openipf_url) = '' then 'skipped' else 'pending' end, openipf_tries = 0, openipf_note = '' where id = eid;
end $$;
revoke all on function public.recompute_qualification(uuid), public.openipf_pending(integer), public.openipf_save(uuid, jsonb), public.qualification_of(uuid), public.openipf_recheck(uuid) from public, anon, authenticated;
grant execute on function public.openipf_recheck(uuid) to authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.recompute_qualification(uuid), public.openipf_pending(integer), public.openipf_save(uuid, jsonb), public.qualification_of(uuid) to service_role;
  end if;
end $$;

-- Marks an entry paid once Stripe confirms the payment. Stripe's checkout lasts longer than our hold,
-- so a payment can arrive after the hold ran out: it is accepted if a place is still free, otherwise
-- the caller refunds it ('no_place'). Safe to call twice.
create or replace function public.confirm_entry_payment(e uuid) returns text
language plpgsql security definer set search_path = public
as $$
declare r public.entries%rowtype;
begin
  select * into r from public.entries where id = e;
  if not found then return 'missing'; end if;
  perform 1 from public.competitions where id = r.competition_id for update;
  select * into r from public.entries where id = e;
  if r.status in ('paid', 'comped') then return 'paid'; end if;
  if r.status = 'refunded' then return 'no_place'; end if;
  if not (r.status = 'held' and r.hold_expires_at > now()) and public.places_left(r.competition_id) < 1 then
    return 'no_place';
  end if;
  update public.entries set status = 'paid', paid_at = now(), hold_expires_at = null,
    cancelled_at = null, cancel_reason = '' where id = e;
  update public.invites set used_at = now() where entry_id = e and used_at is null;
  perform public.points_spend_for_entry(e);          -- priority and points discounts cost their points now the entry is confirmed
  return 'paid';
end
$$;
revoke all on function public.confirm_entry_payment(uuid) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.confirm_entry_payment(uuid) to service_role;
  end if;
end $$;

-- Weight classes (IPF). Men's 53 and women's 43 are offered to sub-juniors only. Admins can change these.
insert into public.weight_classes (sex, label, upper_kg, sort_order, min_age_category) values
  ('M', '53', 53, 1, 'SJ'), ('M', '59', 59, 2, ''), ('M', '66', 66, 3, ''), ('M', '74', 74, 4, ''), ('M', '83', 83, 5, ''),
  ('M', '93', 93, 6, ''), ('M', '105', 105, 7, ''), ('M', '120', 120, 8, ''), ('M', '120+', null, 9, ''),
  ('F', '43', 43, 1, 'SJ'), ('F', '47', 47, 2, ''), ('F', '52', 52, 3, ''), ('F', '57', 57, 4, ''), ('F', '63', 63, 5, ''),
  ('F', '69', 69, 6, ''), ('F', '76', 76, 7, ''), ('F', '84', 84, 8, ''), ('F', '84+', null, 9, '')
on conflict (sex, label) do nothing;

-- ---------------------------------------------------------------------------
-- 17. Entry settings, saved in one step by the entries team (admin screen)
--     The entries team cannot edit the competition itself (that is the editors' job), so this
--     function does the entry parts for them: how entry is taken, the events and equipment, the
--     hold time and the prices. (Places, opening and closing are set on the Calendar.) Prices are in whole pence:
--       prices = {"sub_junior": 2500 | null, "bench_only": 2500, "full_power": 6000}
--     The sub-junior price, when set, applies to sub-juniors in any event (first match wins).
-- ---------------------------------------------------------------------------
create or replace function public.save_entry_settings(c uuid, p jsonb) returns void
language plpgsql security definer set search_path = public
as $$
declare
  v_events text[];
  v_equip text[];
  v_hold integer := coalesce((p->>'hold_minutes')::int, 5);
  v_sj integer := nullif(p#>>'{prices,sub_junior}', '')::int;
  v_bench integer := nullif(p#>>'{prices,bench_only}', '')::int;
  v_full integer := nullif(p#>>'{prices,full_power}', '')::int;
  v_method text := coalesce(p->>'entry_method', 'external');
  v_guest_days integer := coalesce((p->>'guest_delay_days')::int, 14);
  v_offer_hours integer := coalesce((p->>'offer_window_hours')::int, 48);
  v_priority_hours integer := coalesce((p->>'priority_hours')::int, 24);
  v_priority_points boolean := coalesce((p->>'priority_from_points')::boolean, true);
  -- Qualification: none | link (the OpenIPF link is required, nothing is checked) | glp (a minimum GL score) | totals (a qualifying total per weight class).
  v_qual text := coalesce(nullif(p->>'qualification', ''), case when coalesce((p->>'openipf_required')::boolean, false) then 'link' else 'none' end);
  v_ipf text;
  v_glp numeric := nullif(p->>'qualification_glp', '')::numeric;
  v_q jsonb; v_wc uuid;
begin
  if v_qual not in ('none', 'link', 'glp', 'totals') then raise exception 'invalid:qualification'; end if;
  v_ipf := case when v_qual = 'none' then 'optional' else 'required' end;
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if not exists (select 1 from public.competitions where id = c) then raise exception 'not_found'; end if;
  if v_method not in ('yne', 'external') then raise exception 'invalid:entry_method'; end if;
  select coalesce(array_agg(x), '{}') into v_events from jsonb_array_elements_text(coalesce(p->'events', '[]')) x;
  select coalesce(array_agg(x), '{}') into v_equip from jsonb_array_elements_text(coalesce(p->'equipment', '[]')) x;

  if v_method = 'yne' then
    if cardinality(v_events) = 0 or not (v_events <@ array['full_power', 'bench_only']) then raise exception 'invalid:events'; end if;
    if cardinality(v_equip) = 0 or not (v_equip <@ array['classic', 'equipped']) then raise exception 'invalid:equipment'; end if;
    if v_hold < 5 or v_hold > 30 then raise exception 'invalid:hold_minutes'; end if;
    if v_guest_days < 0 or v_guest_days > 90 then raise exception 'invalid:guest_delay_days'; end if;
    if v_offer_hours < 1 or v_offer_hours > 168 then raise exception 'invalid:offer_window_hours'; end if;
    if v_priority_hours < 1 or v_priority_hours > 336 then raise exception 'invalid:priority_hours'; end if;
    if 'full_power' = any (v_events) and (v_full is null or v_full < 1) then raise exception 'invalid:price_full_power'; end if;
    if 'bench_only' = any (v_events) and (v_bench is null or v_bench < 1) then raise exception 'invalid:price_bench_only'; end if;
    if v_sj is not null and v_sj < 1 then raise exception 'invalid:price_sub_junior'; end if;
    if coalesce((select capacity from public.competitions where id = c), 0) < 1 then raise exception 'invalid:capacity'; end if;
    if v_qual = 'glp' and (v_glp is null or v_glp <= 0 or v_glp > 300) then raise exception 'invalid:qualification_glp'; end if;
  end if;

  update public.competitions set entry_method = v_method,
    entries_closed_manually = coalesce((p->>'entries_closed_manually')::boolean, false),
    is_franchise = coalesce((p->>'is_franchise')::boolean, is_franchise)
    where id = c;
  insert into public.entry_settings (competition_id, events, equipment, hold_minutes, openipf_mode, qualification_mode, qualification_glp, guest_delay_days, offer_window_hours, priority_hours, priority_from_points, updated_at)
    values (c, case when cardinality(v_events) = 0 then array['full_power', 'bench_only'] else v_events end,
            case when cardinality(v_equip) = 0 then array['classic', 'equipped'] else v_equip end,
            v_hold, v_ipf, case when v_qual in ('glp', 'totals') then v_qual else 'none' end, case when v_qual = 'glp' then v_glp end, v_guest_days, least(greatest(v_offer_hours, 1), 168), least(greatest(v_priority_hours, 1), 336), v_priority_points, now())
    on conflict (competition_id) do update set events = excluded.events, equipment = excluded.equipment,
      hold_minutes = excluded.hold_minutes, openipf_mode = excluded.openipf_mode, qualification_mode = excluded.qualification_mode, qualification_glp = excluded.qualification_glp, guest_delay_days = excluded.guest_delay_days,
      offer_window_hours = excluded.offer_window_hours, priority_hours = excluded.priority_hours, priority_from_points = excluded.priority_from_points, updated_at = now();

  -- Qualifying totals by weight class (only when that is the chosen standard). p->'qualifying_totals' = [{"sex": "M", "label": "83", "total_kg": 450}]
  if v_qual = 'totals' and jsonb_typeof(p->'qualifying_totals') = 'array' then
    delete from public.qualifying_totals where competition_id = c;
    for v_q in select * from jsonb_array_elements(p->'qualifying_totals') loop
      select w.id into v_wc from public.weight_classes w where w.sex = v_q->>'sex' and w.label = v_q->>'label' and w.active;
      if v_wc is null then raise exception 'invalid:qualifying_class'; end if;
      if coalesce((v_q->>'total_kg')::numeric, 0) <= 0 or (v_q->>'total_kg')::numeric > 1500 then raise exception 'invalid:qualifying_total'; end if;
      insert into public.qualifying_totals (competition_id, weight_class_id, total_kg) values (c, v_wc, (v_q->>'total_kg')::numeric)
        on conflict (competition_id, weight_class_id) do update set total_kg = excluded.total_kg;
    end loop;
  end if;
  perform public.recompute_qualification(c);

  if v_method = 'yne' then
    delete from public.price_rules where competition_id = c;
    if v_sj is not null then
      insert into public.price_rules (competition_id, sort_order, label, age_category, price_pence) values (c, 1, 'Sub-junior, any event', 'SJ', v_sj);
    end if;
    if v_bench is not null then
      insert into public.price_rules (competition_id, sort_order, label, event, price_pence) values (c, 2, 'Bench only', 'bench_only', v_bench);
    end if;
    if v_full is not null then
      insert into public.price_rules (competition_id, sort_order, label, event, price_pence) values (c, 3, 'Full power', 'full_power', v_full);
    end if;
  end if;
end
$$;
revoke all on function public.save_entry_settings(uuid, jsonb) from public, anon;
grant execute on function public.save_entry_settings(uuid, jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- 18. Priority entry: personal links
--     Priority entry opens one day before general entry. The entries team lists the emails that get it
--     (later, volunteer points will fill this list). Each email gets a personal, single-use link. Only a
--     fingerprint of the link is stored, so the full links are shown once, when they are made. Making new
--     links for an email replaces its unused older one.
-- ---------------------------------------------------------------------------
create or replace function public.create_priority_invites(c uuid, emails text[]) returns table (email text, token text)
language plpgsql security definer set search_path = public
as $$
declare e text; t text;
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if not exists (select 1 from public.competitions where id = c) then raise exception 'not_found'; end if;
  foreach e in array (select coalesce(array_agg(distinct lower(trim(x))), '{}') from unnest(emails) x where trim(x) <> '') loop
    if e !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid:email:%', e; end if;
    delete from public.invites i where i.competition_id = c and i.email = e and i.used_at is null;
    t := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
    insert into public.invites (competition_id, email, token_hash, sent_at) values (c, e, encode(sha256(convert_to(t, 'UTF8')), 'hex'), now());
    email := e; token := t; return next;
  end loop;
end
$$;
revoke all on function public.create_priority_invites(uuid, text[]) from public, anon;
grant execute on function public.create_priority_invites(uuid, text[]) to authenticated;

-- Priority list: add people (email and optional name) without making their link yet. The link is made and emailed by the
-- waitlist function's timer when the priority window opens (or at once, from "Send now").
create or replace function public.priority_add(c uuid, people jsonb) returns integer
language plpgsql security definer set search_path = public
as $$
declare p jsonb; e text; n text; cnt integer := 0; seen text[] := '{}';
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if not exists (select 1 from public.competitions where id = c) then raise exception 'not_found'; end if;
  if jsonb_typeof(people) <> 'array' or jsonb_array_length(people) > 500 then raise exception 'invalid:people'; end if;
  for p in select * from jsonb_array_elements(people) loop
    e := lower(trim(coalesce(p->>'email', ''))); n := trim(coalesce(p->>'name', ''));
    if e !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid:email:%', e; end if;
    if exists (select 1 from public.invites i where i.competition_id = c and i.email = e and i.used_at is not null) then continue; end if;   -- already entered with a link
    delete from public.invites i where i.competition_id = c and i.email = e and i.used_at is null;
    insert into public.invites (competition_id, email, full_name, from_points) values (c, e, left(n, 120), coalesce((p->>'from_points')::boolean, false));      -- from_points: this link costs 1 volunteer point when the entry is confirmed
    if not (e = any (seen)) then cnt := cnt + 1; seen := seen || e; end if;
  end loop;
  return cnt;
end
$$;
revoke all on function public.priority_add(uuid, jsonb) from public, anon;
grant execute on function public.priority_add(uuid, jsonb) to authenticated;

-- Competitions with priority links waiting to be sent whose priority window has opened (what the timer works through).
create or replace function public.priority_competitions() returns jsonb
language sql stable security definer set search_path = public
as $$
  select coalesce(jsonb_agg(distinct i.competition_id), '[]'::jsonb)
    from public.invites i join public.competitions c on c.id = i.competition_id
    left join public.entry_settings s on s.competition_id = c.id
   where i.token_hash is null and i.used_at is null and c.entry_opens is not null
     and c.entry_opens - make_interval(hours => coalesce(s.priority_hours, 24)) <= now()
     and not c.entries_closed_manually and coalesce(c.entry_closes, 'infinity') > now()
$$;

-- Who to send to: those still waiting (the timer), or the ones asked for by hand (a person, or everybody waiting).
create or replace function public.priority_pending(c uuid, only_id uuid default null, include_sent boolean default false) returns jsonb
language sql stable security definer set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'email', i.email, 'name', i.full_name, 'points', i.from_points) order by i.email), '[]'::jsonb)
    from public.invites i
   where i.competition_id = c and i.used_at is null
     and (only_id is null or i.id = only_id)
     and (i.token_hash is null or (include_sent and only_id is not null))
$$;

-- Makes the link (only its hash is kept). force replaces a link that was already sent.
create or replace function public.priority_issue(iid uuid, th text, force boolean default false) returns void
language plpgsql security definer set search_path = public
as $$
begin
  update public.invites set token_hash = th, sent_at = now() where id = iid and used_at is null and (token_hash is null or force);
  if not found then raise exception 'not_waiting'; end if;
end
$$;
-- If the email could not be sent, go back to "waiting to be sent" so the next check tries again.
create or replace function public.priority_unissue(iid uuid) returns void
language sql security definer set search_path = public
as $$ update public.invites set token_hash = null, sent_at = null where id = iid and used_at is null $$;
revoke all on function public.priority_competitions(), public.priority_pending(uuid, uuid, boolean), public.priority_issue(uuid, text, boolean), public.priority_unissue(uuid) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.priority_competitions(), public.priority_pending(uuid, uuid, boolean), public.priority_issue(uuid, text, boolean), public.priority_unissue(uuid) to service_role;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 19. Manual entries (entries team only)
--     For lifters who are given a free place, or who paid another way (cash, bank transfer, a payment link). The same
--     checks on the person and the class as the entry form, but not the opening times, the guest delay or the hold:
--     this is the entries team deciding. A free entry has no money; "paid elsewhere" records the amount for the
--     money report with no Stripe fee.  mode: 'comped' | 'paid_elsewhere'
-- ---------------------------------------------------------------------------
create or replace function public.add_manual_entry(c uuid, p jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  comp public.competitions%rowtype;
  v_email text := lower(trim(coalesce(p->>'email', '')));
  v_name text := trim(coalesce(p->>'full_name', ''));
  v_dob date;
  v_sex text := p->>'sex';
  v_class uuid := nullif(p->>'weight_class_id', '')::uuid;
  v_mode text := coalesce(p->>'mode', 'comped');
  v_price integer := case when coalesce(p->>'mode', 'comped') = 'paid_elsewhere' then coalesce((p->>'price_pence')::int, -1) else 0 end;
  v_event text := p->>'event';
  v_equip text := p->>'equipment';
  v_age integer;
  v_div public.divisions%rowtype;
  v_entry uuid;
  v_over boolean;
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  select * into comp from public.competitions where id = c for update;
  if not found then raise exception 'not_found'; end if;
  if v_mode not in ('comped', 'paid_elsewhere') then raise exception 'invalid:mode'; end if;
  if v_name = '' then raise exception 'invalid:full_name'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid:email'; end if;
  begin v_dob := (p->>'date_of_birth')::date; exception when others then raise exception 'invalid:date_of_birth'; end;
  if v_dob is null or v_dob > comp.start_date or v_dob < date '1900-01-01' then raise exception 'invalid:date_of_birth'; end if;
  if public.age_category_on(v_dob, comp.start_date) = 'under14' then raise exception 'invalid:too_young'; end if;
  if v_sex not in ('M', 'F') then raise exception 'invalid:sex'; end if;
  if v_event not in ('full_power', 'bench_only') then raise exception 'invalid:event'; end if;
  if v_equip not in ('classic', 'equipped') then raise exception 'invalid:equipment'; end if;
  if v_price < 0 then raise exception 'invalid:price'; end if;
  if v_class is null or not exists (select 1 from public.weight_classes w where w.id = v_class and w.sex = v_sex and w.active
      and (w.min_age_category = '' or w.min_age_category = public.age_category_on(v_dob, comp.start_date))) then raise exception 'invalid:weight_class'; end if;
  select * into v_div from public.divisions where id = nullif(p->>'division_id', '')::uuid;
  if not found then raise exception 'invalid:division'; end if;
  v_age := public.age_on(v_dob, comp.start_date);
  if v_age < 18 and (coalesce(trim(p->>'guardian_name'), '') = '' or coalesce(trim(p->>'guardian_phone'), '') = '' or coalesce(trim(p->>'guardian_email'), '') = '') then
    raise exception 'invalid:guardian';
  end if;
  if exists (select 1 from public.entries where competition_id = c and email = v_email and status in ('paid', 'comped', 'held')) then raise exception 'already_entered'; end if;
  v_over := public.places_left(c) < 1;

  insert into public.entries (competition_id, status, source, email, full_name, display_name, bp_number, date_of_birth, sex, division_id, club, instagram,
      photo_ok, photo_opt_out, weight_class_id, equipment, event, openipf_url, price_pence, paid_at, is_guest, entry_note, list_price_pence)
    values (c, case when v_mode = 'comped' then 'comped' else 'paid' end, 'manual', v_email, v_name, trim(coalesce(p->>'display_name', '')), trim(coalesce(p->>'bp_number', '')), v_dob, v_sex,
      v_div.id, trim(coalesce(p->>'club', '')), trim(coalesce(p->>'instagram', '')), coalesce((p->>'photo_ok')::boolean, false), coalesce((p->>'photo_opt_out')::boolean, false),
      v_class, v_equip, v_event, trim(coalesce(p->>'openipf_url', '')), v_price, now(), not v_div.is_home, trim(coalesce(p->>'note', '')),
      case when v_mode = 'comped' then coalesce(public.entry_price(c, v_dob, v_event, v_equip), 0) else v_price end)
    returning id into v_entry;
  insert into public.entry_private (entry_id, guardian_name, guardian_phone, guardian_email, guardian_consent, delete_after)
    values (v_entry, case when v_age < 18 then trim(p->>'guardian_name') else '' end, case when v_age < 18 then trim(p->>'guardian_phone') else '' end,
            case when v_age < 18 then trim(p->>'guardian_email') else '' end, v_age < 18, coalesce(comp.end_date, comp.start_date) + 30);
  return jsonb_build_object('entry_id', v_entry, 'over_capacity', v_over);
end
$$;
revoke all on function public.add_manual_entry(uuid, jsonb) from public, anon;
grant execute on function public.add_manual_entry(uuid, jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- 20. Discount codes: price, checking and making them
-- ---------------------------------------------------------------------------
-- What a code does to a price. Returns {ok, id, discount_pence, price_pence} or {ok: false, error}, where error is
-- invalid | expired | not_yours | used. A held place counts as a use until it expires, so a one-use code cannot be shared out twice.
create or replace function public.discount_apply(p_code text, comp uuid, p_email text, base integer) returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare d public.discount_codes%rowtype; uses integer; disc integer;
begin
  select * into d from public.discount_codes where code_key = upper(btrim(coalesce(p_code, '')));
  if not found or not d.active then return jsonb_build_object('ok', false, 'error', 'invalid'); end if;
  if d.competition_id is not null and d.competition_id <> comp then return jsonb_build_object('ok', false, 'error', 'invalid'); end if;
  if d.expires_at is not null and d.expires_at <= now() then return jsonb_build_object('ok', false, 'error', 'expired'); end if;
  if d.recipient_email <> '' and d.recipient_email <> lower(btrim(coalesce(p_email, ''))) then return jsonb_build_object('ok', false, 'error', 'not_yours'); end if;
  select count(*) into uses from public.entries e
    where e.discount_code_id = d.id and (e.status in ('paid', 'comped') or (e.status = 'held' and e.hold_expires_at > now()));
  if uses >= d.max_uses then return jsonb_build_object('ok', false, 'error', 'used'); end if;
  disc := case d.kind when 'percent' then round(base * least(d.value, 100) / 100.0)::int else least(d.value, base) end;
  disc := greatest(least(disc, base), 0);
  return jsonb_build_object('ok', true, 'id', d.id, 'discount_pence', disc, 'price_pence', base - disc);
end
$$;
revoke all on function public.discount_apply(text, uuid, text, integer) from public, anon, authenticated;

-- The price for an entry before any discount (the first price rule that matches).
create or replace function public.entry_price(c uuid, dob date, ev text, eq text) returns integer
language sql stable security definer set search_path = public
as $$
  select r.price_pence from public.price_rules r join public.competitions k on k.id = r.competition_id
  where r.competition_id = c and (r.event is null or r.event = ev) and (r.equipment is null or r.equipment = eq)
    and (r.age_category is null or r.age_category = public.age_category_on(dob, k.start_date))
  order by r.sort_order, r.label limit 1
$$;
revoke all on function public.entry_price(uuid, date, text, text) from public, anon, authenticated;

-- "Would this code work, and what would the total be?" for the entry form. Called only by the payment function.
create or replace function public.check_discount(p jsonb) returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare base integer; r jsonb;
begin
  base := public.entry_price((p->>'competition_id')::uuid, (p->>'date_of_birth')::date, p->>'event', p->>'equipment');
  if base is null then return jsonb_build_object('ok', false, 'error', 'no_price'); end if;
  r := public.discount_apply(p->>'code', (p->>'competition_id')::uuid, p->>'email', base);
  if (r->>'ok')::boolean then return jsonb_build_object('ok', true, 'base_pence', base, 'discount_pence', r->'discount_pence', 'price_pence', r->'price_pence'); end if;
  return r;
exception when others then
  return jsonb_build_object('ok', false, 'error', 'invalid');
end
$$;
revoke all on function public.check_discount(jsonb) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.check_discount(jsonb) to service_role;
  end if;
end $$;

-- Make a code (entries team only). c is the competition, or null for a code that works for any competition. p:
--   recipient_name, recipient_email (optional), kind ('percent' | 'amount'), value (percent, or pence), max_uses (default 1),
--   expires_at (optional), reason.   The code is made from the name and the discount plus random letters, e.g. SAM-20OFF-K7XQ2M.
create or replace function public.create_discount_code(c uuid, p jsonb) returns jsonb
language plpgsql security definer set search_path = public, auth
as $$
declare
  v_kind text := p->>'kind'; v_value integer := (p->>'value')::int; v_max integer := coalesce((p->>'max_uses')::int, 1);
  v_name text := btrim(coalesce(p->>'recipient_name', '')); v_email text := lower(btrim(coalesce(p->>'recipient_email', '')));
  v_prefix text; v_label text; v_code text; v_who text; v_row public.discount_codes%rowtype; tries integer := 0; u text;
  alphabet constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if c is not null and not exists (select 1 from public.competitions where id = c) then raise exception 'not_found'; end if;
  if v_kind not in ('percent', 'amount') then raise exception 'invalid:kind'; end if;
  if v_value is null or v_value < 1 or (v_kind = 'percent' and v_value > 100) or (v_kind = 'amount' and v_value > 100000) then raise exception 'invalid:value'; end if;
  if v_max < 1 or v_max > 1000 then raise exception 'invalid:max_uses'; end if;
  if v_email <> '' and v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid:email'; end if;
  v_prefix := left(upper(regexp_replace(v_name, '[^A-Za-z]', '', 'g')), 10);
  if v_prefix = '' then v_prefix := 'YNE'; end if;
  v_label := case when v_kind = 'percent' then (case when v_value = 100 then 'FREE' when v_value = 50 then 'HALF' else v_value::text || 'PCT' end)
                  else (case when v_value % 100 = 0 then (v_value / 100)::text else replace(to_char(v_value / 100.0, 'FM990.00'), '.', 'P') end) || 'OFF' end;
  select coalesce(email, 'unknown') into v_who from auth.users where id = auth.uid();
  loop
    u := replace(gen_random_uuid()::text, '-', '');
    v_code := v_prefix || '-' || v_label || '-' || (select string_agg(substr(alphabet, (('x' || substr(u, i * 2 - 1, 2))::bit(8)::int % length(alphabet)) + 1, 1), '') from generate_series(1, 6) i);
    exit when not exists (select 1 from public.discount_codes where code_key = upper(v_code));
    tries := tries + 1; if tries > 20 then raise exception 'could not make a unique code'; end if;
  end loop;
  insert into public.discount_codes (competition_id, code, recipient_name, recipient_email, kind, value, max_uses, expires_at, reason, created_by)
    values (c, v_code, v_name, v_email, v_kind, v_value, v_max, nullif(p->>'expires_at', '')::timestamptz, btrim(coalesce(p->>'reason', '')), coalesce(v_who, ''))
    returning * into v_row;
  return jsonb_build_object('id', v_row.id, 'code', v_row.code);
end
$$;
revoke all on function public.create_discount_code(uuid, jsonb) from public, anon;
grant execute on function public.create_discount_code(uuid, jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- 21. Who gets paid (entries team only)
--     Sets, for one competition, how the money is split. The host gets host_entry_percent of the entry money and the
--     federation keeps the rest; merchandise goes mostly or wholly to the host; photo packages go to the photographer.
--     The federation always has a row (even at 0%) so it receives any Stripe fee pence left over in the report.
-- ---------------------------------------------------------------------------
insert into public.payees (name, kind) select 'YNEPF', 'federation' where not exists (select 1 from public.payees where kind = 'federation');

create or replace function public.save_payout_setup(c uuid, p jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  fed uuid; host uuid; photog uuid;
  host_name text := btrim(coalesce(p->>'host_name', ''));
  photog_name text := btrim(coalesce(p->>'photographer_name', ''));
  m_pct numeric := coalesce((p->>'host_merch_percent')::numeric, 100);
  p_pct numeric := coalesce((p->>'photographer_percent')::numeric, 100);
  existing record; franchise boolean;
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if not exists (select 1 from public.competitions where id = c) then raise exception 'not_found'; end if;
  franchise := coalesce((select is_franchise from public.competitions where id = c), true);
  if franchise and host_name = '' then raise exception 'invalid:host_name'; end if;
  if m_pct < 0 or m_pct > 100 or p_pct < 0 or p_pct > 100 then raise exception 'invalid:percent'; end if;
  select id into fed from public.payees where kind = 'federation' limit 1;
  if fed is null then insert into public.payees (name, kind) values ('YNEPF', 'federation') returning id into fed; end if;

  if host_name <> '' then
    select * into existing from public.payees where lower(name) = lower(host_name);
    if found then
      if existing.kind <> 'host' then raise exception 'invalid:payee_kind'; end if;
      host := existing.id;
    else
      insert into public.payees (name, kind) values (host_name, 'host') returning id into host;
    end if;
  end if;
  if photog_name <> '' then
    select * into existing from public.payees where lower(name) = lower(photog_name);
    if found then
      if existing.kind <> 'photographer' then raise exception 'invalid:payee_kind'; end if;
      photog := existing.id;
    else
      insert into public.payees (name, kind) values (photog_name, 'photographer') returning id into photog;
    end if;
  end if;

  update public.competitions set host_payee_id = host where id = c;     -- the host is paid the entry fee less the federation's fixed amount
  delete from public.payout_rules where competition_id = c;
  if host is null then m_pct := 0; end if;          -- no host: the federation keeps any merchandise money
  insert into public.payout_rules (competition_id, category, payee_id, percent) values (c, 'merch', fed, 100 - m_pct);
  if m_pct > 0 then insert into public.payout_rules (competition_id, category, payee_id, percent) values (c, 'merch', host, m_pct); end if;
  if photog is not null then
    insert into public.payout_rules (competition_id, category, payee_id, percent) values (c, 'photo', fed, 100 - p_pct);
    if p_pct > 0 then insert into public.payout_rules (competition_id, category, payee_id, percent) values (c, 'photo', photog, p_pct); end if;
  end if;
  return jsonb_build_object('host_id', host, 'federation_id', fed, 'photographer_id', photog);
end
$$;
revoke all on function public.save_payout_setup(uuid, jsonb) from public, anon;
grant execute on function public.save_payout_setup(uuid, jsonb) to authenticated;

-- Change what the federation keeps from each entry for ONE competition (entries team only). The defaults for new competitions are
-- changed on the federation_fees table instead.
create or replace function public.save_competition_fees(c uuid, p jsonb) returns void
language plpgsql security definer set search_path = public
as $$
declare f integer := (p->>'full_power')::int; b integer := (p->>'bench_only')::int; j integer := (p->>'sub_junior')::int;
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if not exists (select 1 from public.competitions where id = c) then raise exception 'not_found'; end if;
  if f is null or b is null or j is null or f < 0 or b < 0 or j < 0 or f > 100000 or b > 100000 or j > 100000 then raise exception 'invalid:fees'; end if;
  update public.competitions set fee_full_power_pence = f, fee_bench_only_pence = b, fee_sub_junior_pence = j where id = c;
end
$$;
revoke all on function public.save_competition_fees(uuid, jsonb) from public, anon;
grant execute on function public.save_competition_fees(uuid, jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- 14. The privacy policy page
-- ---------------------------------------------------------------------------
-- The text lives in site_settings (key page.privacy, JSON: body_md and updated) and is edited with the page editor in the site
-- editor (Footer, Privacy policy, Edit). This puts in the first version once; it never overwrites an edited one.
insert into public.site_settings (key, value) values ('page.privacy', $privacy${"body_md": "## Who we are\n\nThe Yorkshire and North East Powerlifting Federation (YNEPF) runs powerlifting competitions and events in our region. We are responsible for the personal information described in this policy. In data protection terms, we are the \"controller\". The Federation's Chairperson looks after data protection.\n\nYou can contact us at info@ynepf.co.uk.\n\n## What information we collect\n\nMost of this comes from you, when you enter a competition or volunteer. We collect:\n\n- Your first and last name, and your date of birth.\n- Your age category, weight class and the region you compete in.\n- Your address.\n- Your sex, which we use only to enter you into the right competition category (men's or women's). This should usually match your sex at birth. If you are a transgender athlete, please contact us before you enter and we will talk it through. We may ask whether you hold a Therapeutic Use Exemption (TUE) for hormones you take, because that can affect which category you compete in.\n- Your email address and phone number, and other contact details. We use them to contact you about your entry and to fix any problems.\n- Your social media handles, and links to public profiles such as OpenPowerlifting or OpenIPF. If you give us an OpenIPF profile link, we read your public results from it, to check qualifying totals and to show your best total in the lifting order.\n- Payment information. Stripe takes payments for us. We don't store any bank or card details. Stripe shows us the last four digits of the card used.\n- Your competition results: your lifts, scores and placings.\n- For volunteers, your name and email address, an optional mobile number, your T-shirt size, which roles you can do, and which competitions you helped at. We also keep a record of the points you earn and spend.\n- Photos and video taken at our events and in livestreams.\n- If you join a competition's waiting list, your name and email address.\n- Messages you send us, and your email address if you join our mailing list.\n- Website information: we don't set any cookies of our own. Our website host and our payment provider (Stripe) may use cookies or collect their own information about visitors. That is covered by their own privacy policies, not this one.\n\nWe don't ask for health information.\n\n## Why we use your information\n\n- To run competitions, including entries, lifting orders, weigh-in, scoring and results. We need this to carry out your entry.\n- To contact you about your entry, and to chase or fix anything that's missing or wrong. This is in our legitimate interests, and yours.\n- To publish results and keep records of the sport. This is in our legitimate interests.\n- To thank volunteers and give them priority entry, discounts and other rewards for their points. This is in our legitimate interests.\n- To organise volunteers: the rota, a WhatsApp group for the competition if you give us your mobile number, and volunteer T-shirts. This is in our legitimate interests. We only use your mobile number if you choose to give it to us.\n- To livestream and photograph events, to sell photo packages, and to promote powerlifting. This is in our legitimate interests.\n- To send you emails about competitions you may want to enter. We do this with your consent, or where you have entered with us before. You can unsubscribe at any time.\n- To keep our financial records. This is a legal duty.\n- To keep events safe, including recording accidents. This is in our legitimate interests, and sometimes a legal duty.\n\n## Who can see it\n\nWe never sell your information. We don't share it with anyone else without your consent, except in the ways listed here or where the law says we must.\n\n- The YNEPF executive and committee. They can see the information you give us, including the more personal details.\n- Franchise hosts. A small number of people at the club or training facility running a competition can view the entrant details they need to coordinate entries and chase anyone who needs chasing. They don't hold their own copies, because the Federation keeps the information. Hosts must use these details only for that competition and keep them secure.\n- White Lights Media and the member who photographs for each division. They can see who has ordered and paid for a photo package. This is only so they can deliver it on time and keep things consistent. They must not share this information or use it for anything else.\n- Referees and officials working at the event, who need to see lifting orders.\n- Everyone, for volunteers: our public volunteer rota shows names and roles, and our points list shows names and points. We never publish volunteers' email addresses or mobile numbers.\n- British Powerlifting and the IPF, who receive results when we upload them to OpenIPF. We only upload results.\n- The services we use to run the website and our entries: Stripe (payments), Supabase (our secure database and sign-in), Resend (sending our emails), Vercel (hosting the website) and Google (our email accounts and shared documents). They handle information only on our behalf.\n- Anyone the law says we must tell, such as the police or a regulator.\n\nSome of these providers may handle information outside the UK. When they do, we rely on the safeguards that UK data protection law requires.\n\n## Results, photos and livestreams\n\nResults are public. We publish names, clubs, weight classes and lifts on our website and social media. We also upload results to OpenIPF, which is how British Powerlifting and the IPF receive them. OpenIPF is public. We don't publish your address, date of birth or contact details.\n\nWe photograph and film everyone at our events, and some events are livestreamed. There is no way to opt out, so by entering you agree to be photographed and filmed. When you enter, you also agree that we can use photos and video of you in our promotional material.\n\n## Under 18s\n\nFor lifters under 18, a parent or guardian enters them or gives permission. That permission covers photos, video and promotional material. We publish only their name, age category and lifts.\n\n## How long we keep it\n\n- Entry details, including your address and contact details: 24 months after the competition, then we delete them.\n- Volunteer details: 24 months.\n- Results: we keep these permanently as a record of the sport. They also stay on OpenIPF and OpenPowerlifting, which keep them indefinitely.\n- Payment and financial records: 6 years.\n- Accident records: 3 years, or longer for under 18s.\n- Mailing list details: until you unsubscribe.\n\n## Keeping it safe\n\nWe store your information in the secure online services listed above. Only people who need it can open it, and our editing tools need a sign-in. If you think your information has been shared when it shouldn't have been, tell us straight away at info@ynepf.co.uk.\n\n## Your rights\n\nYou can ask us to:\n\n- show you the information we hold about you\n- correct anything that is wrong\n- delete your information\n- limit or stop how we use it\n- give you a copy to move to another service, where this applies\n- stop using it if we rely on your consent, and you withdraw that consent\n\nEmail info@ynepf.co.uk to use any of these rights. We will reply within one month. Some rights have limits. For example, we may need to keep results as a record of the sport.\n\nIf you are unhappy with how we have handled your information, you can complain to the Information Commissioner's Office (ICO) at [ico.org.uk](https://ico.org.uk) or on 0303 123 1113. We would like the chance to put things right first.\n\n## Changes to this policy\n\nWe may update this policy. The latest version will be on our website, with the date at the top.\n", "updated": "2026-11-18"}$privacy$)
on conflict (key) do nothing;

-- The footer's "Privacy policy" link points at the new page. (It was a "#" placeholder.) If there is no such link yet, add one to the bottom row.
update public.footer_links set url = 'privacy' where lower(btrim(label)) = 'privacy policy' and url in ('#', '');
insert into public.footer_links (group_id, label, url, sort_order)
select g.id, 'Privacy policy', 'privacy', 10
  from public.footer_groups g
 where g.placement = 'bottom' and not exists (select 1 from public.footer_links where url = 'privacy')
 order by g.sort_order limit 1;

-- The footer's Explore column gets a "Volunteer tracker" link (the points page) straight after "Competition calendar". Added once; rename, move or remove it
-- under Footer in the site editor like any other link.
do $$
declare g uuid; cal integer;
begin
  select id into g from public.footer_groups where lower(btrim(title)) = 'explore' order by sort_order limit 1;
  if g is not null and not exists (select 1 from public.footer_links where url in ('points', 'points.html')) then
    select sort_order into cal from public.footer_links where group_id = g and url in ('calendar.html', 'calendar') order by sort_order limit 1;
    if cal is null then
      insert into public.footer_links (group_id, label, url, sort_order) values (g, 'Volunteer tracker', 'points', coalesce((select max(sort_order) from public.footer_links where group_id = g), 0) + 10);
    else
      update public.footer_links set sort_order = sort_order + 1 where group_id = g and sort_order > cal;
      insert into public.footer_links (group_id, label, url, sort_order) values (g, 'Volunteer tracker', 'points', cal + 1);
    end if;
  end if;
end $$;

-- The entry page asks the database for the time, so a phone with the wrong clock is not told entry is closed when it is not.
create or replace function public.server_time() returns timestamptz language sql stable as $$ select now() $$;
grant execute on function public.server_time() to anon, authenticated;

-- ---------------------------------------------------------------------------
-- 17. Volunteers: the sign-up form, changing your answers, referees, and the published rota (stage 1)
-- ---------------------------------------------------------------------------
-- Referees (and the technical controller and jury) are chosen from a roster, each with a level that is shown on the rota.
create table if not exists public.vol_referees (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  email text check (email is null or email = lower(email)),
  level text not null check (level in ('ipf_1', 'ipf_2', 'bp_national', 'bp_divisional', 'ynepf_divisional')),
  active boolean not null default true,
  source text not null default 'manual' check (source in ('manual', 'committee')),
  created_at timestamptz not null default now()
);
create unique index if not exists vol_referees_name on public.vol_referees (lower(btrim(name)));
alter table public.vol_referees enable row level security;
drop policy if exists "entries team" on public.vol_referees;
create policy "entries team" on public.vol_referees for all to authenticated using (public.is_entries()) with check (public.is_entries());
grant select, insert, update, delete on public.vol_referees to authenticated;

alter table public.vol_roles add column if not exists uses_referees boolean not null default false;
update public.vol_roles set uses_referees = true where name in ('Chief referee', 'Side referee', 'Technical controller', 'Jury');
-- level: the referee's level as shown on the rota ("British Powerlifting National referee"); override: the coordinator chose this person
-- for a role they did not tick on the form, so they are not flagged as unavailable.
alter table public.vol_places add column if not exists level text not null default '';
alter table public.vol_places add column if not exists override boolean not null default false;
-- Each sign-up has a secret link for changing its answers (emailed to the volunteer, never shown to the public).
alter table public.vol_signups add column if not exists edit_token text;
update public.vol_signups set edit_token = replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '') where edit_token is null;
alter table public.vol_signups alter column edit_token set default (replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', ''));
alter table public.vol_signups alter column edit_token set not null;
create unique index if not exists vol_signups_token on public.vol_signups (edit_token);
alter table public.vol_signups add column if not exists updated_at timestamptz not null default now();

-- What the public sign-up form needs: the competition, and each session with only the roles volunteers can choose from. With a valid
-- edit token it also returns that person's own answers, to fill the form in. Nothing else personal is ever returned. A signed-in
-- entries team member can also open the form for an unpublished (test) competition.
drop function if exists public.volunteer_form(text);
create or replace function public.volunteer_form(slug text, token text default null) returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare c public.competitions%rowtype; v public.vol_rota%rowtype; su public.vol_signups%rowtype; mine jsonb := null;
begin
  select * into c from public.competitions where competitions.slug = volunteer_form.slug;
  if not found or not (c.published or public.is_entries()) then return jsonb_build_object('open', false); end if;
  select * into v from public.vol_rota where competition_id = c.id;
  if not found or not v.signup_open or coalesce(v.signup_closes_at, 'infinity') <= now() then return jsonb_build_object('open', false, 'name', c.name); end if;
  if token is not null and btrim(token) <> '' then
    select * into su from public.vol_signups where competition_id = c.id and edit_token = token;
    if not found then return jsonb_build_object('open', true, 'name', c.name, 'slug', c.slug, 'bad_token', true); end if;
    mine := jsonb_build_object('name', su.full_name, 'email', su.email, 'mobile', su.mobile, 'tshirt', su.tshirt, 'note', su.note,
      'choices', coalesce((select jsonb_agg(jsonb_build_object('session_id', r.vol_session_id, 'role_id', r.role_id)) from public.vol_signup_roles r where r.signup_id = su.id), '[]'::jsonb));
  end if;
  return jsonb_build_object('open', true, 'name', c.name, 'slug', c.slug, 'start_date', c.start_date, 'offer_tshirts', v.offer_tshirts, 'intro', v.intro, 'mine', mine,
    'sessions', coalesce((
      select jsonb_agg(jsonb_build_object('id', s.id, 'area', s.area, 'label', s.label, 'when_text', s.when_text,
        'roles', (select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name) order by r.sort_order)
                    from public.vol_roles r where r.on_form and exists (select 1 from public.vol_places p where p.vol_session_id = s.id and p.role_id = r.id)))
        order by s.sort_order)
      from public.vol_sessions s
      where s.competition_id = c.id and exists (select 1 from public.vol_places p join public.vol_roles r on r.id = p.role_id where p.vol_session_id = s.id and r.on_form)), '[]'::jsonb));
end $$;
revoke all on function public.volunteer_form(text, text) from public;
grant execute on function public.volunteer_form(text, text) to anon, authenticated;

-- A volunteer signs up, or (with their edit token) changes their answers. Called only by the Edge Function, which then emails them.
--   p = { slug, name, email, mobile, tshirt, over18, note, token, choices: [ { session_id, role_id } ] }
-- Signing up again with an email that already has a sign-up is refused ("exists"): they use the emailed link to change it instead, so
-- nobody can overwrite someone else's answers by typing their address.
drop function if exists public.volunteer_signup(jsonb);
create or replace function public.volunteer_signup(p jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare c public.competitions%rowtype; v public.vol_rota%rowtype; su public.vol_signups%rowtype; v_name text; v_email text; v_mobile text; v_shirt text; v_note text; v_token text := btrim(coalesce(p->>'token', '')); ch jsonb; v_edit boolean := false; v_lines jsonb;
begin
  select * into c from public.competitions where slug = p->>'slug';
  if not found then raise exception 'closed'; end if;
  select * into v from public.vol_rota where competition_id = c.id;
  if not found or not v.signup_open or coalesce(v.signup_closes_at, 'infinity') <= now() then raise exception 'closed'; end if;
  v_name := btrim(coalesce(p->>'name', '')); v_email := lower(btrim(coalesce(p->>'email', '')));
  v_mobile := btrim(coalesce(p->>'mobile', '')); v_shirt := btrim(coalesce(p->>'tshirt', '')); v_note := left(btrim(coalesce(p->>'note', '')), 500);
  if v_token <> '' then
    select * into su from public.vol_signups where competition_id = c.id and edit_token = v_token;
    if not found then raise exception 'bad_token'; end if;
    v_edit := true; v_email := su.email;
  end if;
  if length(v_name) < 2 or length(v_name) > 120 then raise exception 'invalid:name'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(v_email) > 200 then raise exception 'invalid:email'; end if;
  if not coalesce((p->>'over18')::boolean, false) then raise exception 'invalid:over18'; end if;
  if v_mobile <> '' and (v_mobile !~ '^[0-9 +()-]{7,20}$') then raise exception 'invalid:mobile'; end if;
  if v.offer_tshirts and v_shirt not in ('XS', 'S', 'M', 'L', 'XL', '2XL', '3XL', '4XL', '5XL') then raise exception 'invalid:tshirt'; end if;
  if not v.offer_tshirts then v_shirt := ''; end if;
  if jsonb_typeof(coalesce(p->'choices', '[]'::jsonb)) <> 'array' or jsonb_array_length(coalesce(p->'choices', '[]'::jsonb)) = 0 then raise exception 'invalid:choices'; end if;
  for ch in select * from jsonb_array_elements(p->'choices') loop
    if not exists (select 1 from public.vol_sessions s join public.vol_places pl on pl.vol_session_id = s.id join public.vol_roles r on r.id = pl.role_id
                    where s.id = (ch->>'session_id')::uuid and s.competition_id = c.id and r.id = (ch->>'role_id')::uuid and r.on_form) then raise exception 'invalid:choices'; end if;
  end loop;
  if not v_edit then
    if exists (select 1 from public.vol_signups where competition_id = c.id and email = v_email) then raise exception 'exists'; end if;
    insert into public.vol_signups (competition_id, email, full_name, mobile, tshirt, note) values (c.id, v_email, v_name, v_mobile, v_shirt, v_note) returning * into su;
  else
    update public.vol_signups set full_name = v_name, mobile = v_mobile, tshirt = v_shirt, note = v_note, updated_at = now() where id = su.id returning * into su;
  end if;
  delete from public.vol_signup_roles where signup_id = su.id;
  for ch in select * from jsonb_array_elements(p->'choices') loop
    insert into public.vol_signup_roles (signup_id, vol_session_id, role_id) values (su.id, (ch->>'session_id')::uuid, (ch->>'role_id')::uuid) on conflict do nothing;
  end loop;
  insert into public.vol_people (email, full_name, mobile, tshirt) values (v_email, v_name, v_mobile, v_shirt)
    on conflict (email) do update set full_name = excluded.full_name, mobile = case when excluded.mobile <> '' then excluded.mobile else public.vol_people.mobile end,
      tshirt = case when excluded.tshirt <> '' then excluded.tshirt else public.vol_people.tshirt end, updated_at = now();
  select coalesce(jsonb_agg(x.line order by x.so), '[]'::jsonb) into v_lines from (
    select s.sort_order as so, s.label || ': ' || string_agg(r.name, ', ' order by r.sort_order) as line
      from public.vol_signup_roles sr join public.vol_sessions s on s.id = sr.vol_session_id join public.vol_roles r on r.id = sr.role_id
     where sr.signup_id = su.id group by s.id, s.label, s.sort_order) x;
  return jsonb_build_object('token', su.edit_token, 'name', su.full_name, 'email', su.email, 'competition', c.name, 'slug', c.slug, 'edited', v_edit, 'lines', v_lines);
end $$;
revoke all on function public.volunteer_signup(jsonb) from public, anon, authenticated;
do $$ begin if exists (select 1 from pg_roles where rolname = 'service_role') then grant execute on function public.volunteer_signup(jsonb) to service_role; end if; end $$;

-- "Email me my link": the Edge Function asks whether this email has signed up, and gets the secret link to send them.
create or replace function public.volunteer_link(p_slug text, p_email text) returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare c public.competitions%rowtype; su public.vol_signups%rowtype;
begin
  select * into c from public.competitions where slug = p_slug;
  if not found then return jsonb_build_object('found', false); end if;
  select * into su from public.vol_signups where competition_id = c.id and email = lower(btrim(coalesce(p_email, '')));
  if not found then return jsonb_build_object('found', false); end if;
  return jsonb_build_object('found', true, 'token', su.edit_token, 'name', su.full_name, 'email', su.email, 'competition', c.name, 'slug', c.slug);
end $$;
revoke all on function public.volunteer_link(text, text) from public, anon, authenticated;
do $$ begin if exists (select 1 from pg_roles where rolname = 'service_role') then grant execute on function public.volunteer_link(text, text) to service_role; end if; end $$;

-- The published rota: names, roles and referee levels only (never emails or mobile numbers).
drop function if exists public.rota_preview(uuid);
create or replace view public.rota_public as
select s.competition_id, s.id as vol_session_id, s.area, s.label, s.when_text, s.sort_order as session_order,
       r.name as role, r.sort_order as role_order, p.position, p.person_name as name, p.level
from public.vol_rota v
join public.competitions c on c.id = v.competition_id and c.published
join public.vol_sessions s on s.competition_id = v.competition_id
join public.vol_places p on p.vol_session_id = s.id and p.person_name <> '' and p.status <> 'cancelled'
join public.vol_roles r on r.id = p.role_id
where v.status = 'published';
grant select on public.rota_public to anon, authenticated;

-- The same for the entries team before it is published (the rota's Preview link), published or not.
create or replace function public.rota_preview(c uuid) returns setof public.rota_public
language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  return query
  select s.competition_id, s.id, s.area, s.label, s.when_text, s.sort_order, r.name, r.sort_order, p.position, p.person_name, p.level
    from public.vol_sessions s
    join public.vol_places p on p.vol_session_id = s.id and p.person_name <> '' and p.status <> 'cancelled'
    join public.vol_roles r on r.id = p.role_id
   where s.competition_id = c;
end $$;
revoke all on function public.rota_preview(uuid) from public, anon;
grant execute on function public.rota_preview(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 18. Volunteer points (stage 2): the ledger, balances, tick-off on the day, adjustments, import
-- ---------------------------------------------------------------------------
-- The ledger is append only (nobody can update or delete a row): corrections are new rows. A balance is worked out, never stored:
-- points are earned in lots that expire 24 months after they were earned, and a spend uses the oldest unexpired lot first.
alter table public.points_ledger add column if not exists kind text not null default 'earned'
  check (kind in ('earned', 'spent', 'adjustment', 'forfeit', 'reversal', 'restore', 'import'));
alter table public.points_ledger add column if not exists competition_id uuid references public.competitions (id) on delete set null;
alter table public.points_ledger add column if not exists place_id uuid references public.vol_places (id) on delete set null;
alter table public.points_ledger add column if not exists created_by text not null default '';
alter table public.points_ledger add column if not exists import_key text;
create unique index if not exists points_ledger_import_key on public.points_ledger (import_key) where import_key is not null;
create index if not exists points_ledger_place on public.points_ledger (place_id);

create or replace function public.points_set_expiry() returns trigger language plpgsql as $$
begin
  if new.delta > 0 and new.expires_at is null then new.expires_at := new.earned_at + interval '24 months'; end if;
  return new;
end $$;
drop trigger if exists points_ledger_expiry on public.points_ledger;
create trigger points_ledger_expiry before insert on public.points_ledger for each row execute function public.points_set_expiry();

-- The lots still left for one person at a moment in time (earned, not spent, not expired).
create or replace function public.points_lots(p_email text, p_at timestamptz default now())
returns table (remaining integer, earned_at timestamptz, expires_at timestamptz)
language plpgsql stable security definer set search_path = public
as $$
declare r record; amt integer[] := '{}'; exp timestamptz[] := '{}'; at_ timestamptz[] := '{}'; i integer; need integer; take integer;
begin
  for r in select l.delta, l.earned_at, coalesce(l.expires_at, l.earned_at + interval '24 months') as ex from public.points_ledger l where l.email = lower(p_email) order by l.earned_at, l.id loop
    if r.delta > 0 then
      amt := amt || r.delta; exp := exp || r.ex; at_ := at_ || r.earned_at;
    else
      need := -r.delta;
      for i in 1 .. coalesce(array_length(amt, 1), 0) loop
        exit when need <= 0;
        if amt[i] > 0 and exp[i] > r.earned_at then take := least(amt[i], need); amt[i] := amt[i] - take; need := need - take; end if;
      end loop;
    end if;
  end loop;
  for i in 1 .. coalesce(array_length(amt, 1), 0) loop
    if amt[i] > 0 and exp[i] > p_at then remaining := amt[i]; earned_at := at_[i]; expires_at := exp[i]; return next; end if;
  end loop;
end $$;
revoke all on function public.points_lots(text, timestamptz) from public, anon, authenticated;

create or replace function public.points_balance(p_email text, p_at timestamptz default now()) returns integer
language sql stable security definer set search_path = public
as $$ select coalesce(sum(remaining), 0)::int from public.points_lots(p_email, p_at) $$;
revoke all on function public.points_balance(text, timestamptz) from public, anon, authenticated;

-- The public points list: names and points only, never anyone's email, and nobody with no points. (A function, not a view, so the public
-- cannot call the balance function for an email address of their choice.)
drop view if exists public.points_public;
create or replace function public.points_public_list() returns table (name text, points integer)
language sql stable security definer set search_path = public
as $$
  select p.full_name, b.points from public.vol_people p
  cross join lateral (select public.points_balance(p.email) as points) b
  where b.points > 0 order by p.full_name
$$;
revoke all on function public.points_public_list() from public;
grant execute on function public.points_public_list() to anon, authenticated;

-- Everyone with points history, for the entries team: balance, what they earned and spent over time, and what is about to expire.
create or replace function public.points_overview() returns table (email text, name text, balance integer, earned integer, spent integer, expiring integer, next_expiry timestamptz)
language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  return query
  select e.email, coalesce(p.full_name, e.email), public.points_balance(e.email),
         (select coalesce(sum(delta) filter (where delta > 0), 0)::int from public.points_ledger l where l.email = e.email),
         (select coalesce(-sum(delta) filter (where delta < 0), 0)::int from public.points_ledger l where l.email = e.email),
         (select coalesce(sum(x.remaining), 0)::int from public.points_lots(e.email) x where x.expires_at <= now() + interval '60 days'),
         (select min(x.expires_at) from public.points_lots(e.email) x)
  from (select distinct l.email from public.points_ledger l) e
  left join public.vol_people p on p.email = e.email
  order by 2;
end $$;
revoke all on function public.points_overview() from public, anon;
grant execute on function public.points_overview() to authenticated;

-- Internal: add one row to the ledger.
create or replace function public.points_insert(p_email text, p_delta integer, p_reason text, p_kind text, p_at timestamptz, p_comp uuid, p_place uuid, p_key text) returns boolean
language plpgsql security definer set search_path = public
as $$
declare who text := 'system';
begin
  if auth.uid() is not null then select coalesce(u.email, 'unknown') into who from auth.users u where u.id = auth.uid(); end if;
  insert into public.points_ledger (email, delta, reason, kind, earned_at, competition_id, place_id, created_by, import_key)
    values (lower(p_email), p_delta, p_reason, p_kind, coalesce(p_at, now()), p_comp, p_place, coalesce(who, 'system'), p_key)
    on conflict (import_key) where import_key is not null do nothing;
  return found;
end $$;
revoke all on function public.points_insert(text, integer, text, text, timestamptz, uuid, uuid, text) from public, anon, authenticated;

-- Tick off a volunteer on the day. arrived: they earn the role's points. no_show: they lose their whole balance. cancelled: they told us in
-- advance, so nothing happens. planned: undo. Moving between states reverses the earlier effect first.
create or replace function public.vol_mark(pl uuid, new_status text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare p public.vol_places%rowtype; s public.vol_sessions%rowtype; c public.competitions%rowtype; r public.vol_roles%rowtype; v_net integer; v_bal integer; v_pts integer := 0;
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if new_status not in ('planned', 'arrived', 'no_show', 'cancelled') then raise exception 'invalid:status'; end if;
  select * into p from public.vol_places where id = pl for update;
  if not found then raise exception 'not_found'; end if;
  select * into s from public.vol_sessions where id = p.vol_session_id;
  select * into c from public.competitions where id = s.competition_id;
  select * into r from public.vol_roles where id = p.role_id;
  if p.status = new_status then return jsonb_build_object('points', 0, 'status', p.status); end if;
  -- undo what the old state did
  select coalesce(sum(delta), 0) into v_net from public.points_ledger where place_id = pl;
  if p.email is not null and v_net <> 0 then
    perform public.points_insert(p.email, -v_net, case when p.status = 'arrived' then 'Reversed: ' else 'Restored: ' end || r.name || ', ' || s.label || ', ' || c.name,
      case when p.status = 'arrived' then 'reversal' else 'restore' end, now(), c.id, pl, null);
  end if;
  -- apply the new one
  if p.email is not null and new_status = 'arrived' then
    v_pts := r.points;
    perform public.points_insert(p.email, v_pts, 'Volunteered: ' || r.name || ', ' || s.label || ', ' || c.name, 'earned', least(c.start_date::timestamptz + interval '12 hours', now()), c.id, pl, null);   -- dated the competition day, never in the future
  elsif p.email is not null and new_status = 'no_show' then
    v_bal := public.points_balance(p.email);
    if v_bal > 0 then
      v_pts := -v_bal;
      perform public.points_insert(p.email, -v_bal, 'Forfeited: did not turn up and did not tell us (' || r.name || ', ' || s.label || ', ' || c.name || ')', 'forfeit', now(), c.id, pl, null);
    end if;
  end if;
  update public.vol_places set status = new_status, updated_at = now() where id = pl;
  return jsonb_build_object('points', v_pts, 'status', new_status, 'no_email', p.email is null);
end $$;
revoke all on function public.vol_mark(uuid, text) from public, anon;
grant execute on function public.vol_mark(uuid, text) to authenticated;

-- Add or take away points by hand: a thank you, a correction, a spend (membership, a discount). p = { email, name, delta, reason, date }
create or replace function public.points_adjust(p jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p->>'email', ''))); v_delta integer := (p->>'delta')::int; v_reason text := btrim(coalesce(p->>'reason', '')); v_at timestamptz; v_bal integer;
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid:email'; end if;
  if v_delta is null or v_delta = 0 or abs(v_delta) > 100 then raise exception 'invalid:delta'; end if;
  if v_reason = '' then raise exception 'invalid:reason'; end if;
  v_at := coalesce(nullif(p->>'date', '')::date::timestamptz + interval '12 hours', now());
  if not exists (select 1 from public.vol_people where email = v_email) then
    if btrim(coalesce(p->>'name', '')) = '' then raise exception 'invalid:name'; end if;
    insert into public.vol_people (email, full_name) values (v_email, btrim(p->>'name'));
  end if;
  if v_delta < 0 then
    v_bal := public.points_balance(v_email);
    if -v_delta > v_bal then raise exception 'insufficient'; end if;
  end if;
  perform public.points_insert(v_email, v_delta, v_reason, case when v_delta > 0 then 'adjustment' else 'spent' end, v_at, null, null, null);
  return jsonb_build_object('balance', public.points_balance(v_email));
end $$;
revoke all on function public.points_adjust(jsonb) from public, anon;
grant execute on function public.points_adjust(jsonb) to authenticated;

-- Bring in the points sheet: p = { rows: [ { key, email, name, date, delta, reason } ] }. A key already imported is skipped, so it is safe to run twice.
create or replace function public.points_import(p jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare r jsonb; v_email text; n_in integer := 0; n_skip integer := 0;
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  for r in select * from jsonb_array_elements(coalesce(p->'rows', '[]'::jsonb)) loop
    v_email := lower(btrim(coalesce(r->>'email', '')));
    if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or coalesce((r->>'delta')::int, 0) = 0 or btrim(coalesce(r->>'key', '')) = '' then n_skip := n_skip + 1; continue; end if;
    insert into public.vol_people (email, full_name) values (v_email, coalesce(nullif(btrim(r->>'name'), ''), v_email)) on conflict (email) do nothing;
    if public.points_insert(v_email, (r->>'delta')::int, left(coalesce(r->>'reason', 'Imported'), 200), 'import', (r->>'date')::date::timestamptz + interval '12 hours', null, null, 'sheet:' || (r->>'key')) then n_in := n_in + 1; else n_skip := n_skip + 1; end if;
  end loop;
  return jsonb_build_object('inserted', n_in, 'skipped', n_skip);
end $$;
revoke all on function public.points_import(jsonb) from public, anon;
grant execute on function public.points_import(jsonb) to authenticated;

-- Points for people who helped at a competition we did not staff (a franchise): p = { competition_id, rows: [ { name, email, points } ] }.
-- One award per person per competition: sending the same email again is skipped.
create or replace function public.points_award_helpers(p jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare c public.competitions%rowtype; r jsonb; v_email text; v_pts integer; n_in integer := 0; n_skip integer := 0;
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  select * into c from public.competitions where id = (p->>'competition_id')::uuid;
  if not found then raise exception 'not_found'; end if;
  for r in select * from jsonb_array_elements(coalesce(p->'rows', '[]'::jsonb)) loop
    v_email := lower(btrim(coalesce(r->>'email', ''))); v_pts := coalesce((r->>'points')::int, 1);
    if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or v_pts < 1 or v_pts > 10 then n_skip := n_skip + 1; continue; end if;
    insert into public.vol_people (email, full_name) values (v_email, coalesce(nullif(btrim(r->>'name'), ''), v_email)) on conflict (email) do nothing;
    if public.points_insert(v_email, v_pts, 'Helped at ' || c.name, 'earned', least(c.start_date::timestamptz + interval '12 hours', now()), c.id, null, 'helper:' || c.id || ':' || v_email) then n_in := n_in + 1; else n_skip := n_skip + 1; end if;
  end loop;
  return jsonb_build_object('awarded', n_in, 'skipped', n_skip);
end $$;
revoke all on function public.points_award_helpers(jsonb) from public, anon;
grant execute on function public.points_award_helpers(jsonb) to authenticated;


-- ---------------------------------------------------------------------------
-- 20. Volunteer points at work (stage 3): priority links from the ledger, points spent when an entry is confirmed, self-service discount codes
-- ---------------------------------------------------------------------------
alter table public.entry_settings add column if not exists priority_from_points boolean not null default true;      -- everyone with a point gets a priority link
alter table public.invites add column if not exists from_points boolean not null default false;                       -- this link costs one point when the entry is confirmed
alter table public.discount_codes add column if not exists points_cost integer not null default 0 check (points_cost >= 0);
alter table public.discount_codes add column if not exists points_spent_at timestamptz;

-- Everyone with at least one unexpired point gets a priority link for each online competition whose priority window has opened and general
-- entry has not. Their rows join the priority list ("waiting to be sent"), and the waitlist function's timer emails the links. Anyone who already
-- has a link (made by hand or earlier) or who has already entered is left alone. Called by the timer.
create or replace function public.priority_fill() returns integer
language plpgsql security definer set search_path = public
as $$
declare c record; n integer := 0; k integer;
begin
  for c in
    select co.id from public.competitions co join public.entry_settings s on s.competition_id = co.id
     where co.published and co.entry_method = 'yne' and s.priority_from_points and not co.entries_closed_manually
       and co.entry_opens is not null and co.entry_opens > now()
       and co.entry_opens - make_interval(hours => s.priority_hours) <= now()
  loop
    insert into public.invites (competition_id, email, full_name, from_points)
      select c.id, e.email, coalesce(p.full_name, ''), true
        from (select distinct l.email from public.points_ledger l) e
        left join public.vol_people p on p.email = e.email
       where public.points_balance(e.email) >= 1 and coalesce(p.priority_emails, true)
         and not exists (select 1 from public.invites i where i.competition_id = c.id and i.email = e.email)
         and not exists (select 1 from public.entries en where en.competition_id = c.id and en.email = e.email and en.status in ('paid', 'comped'));
    get diagnostics k = row_count; n := n + k;
  end loop;
  return n;
end $$;

-- Once an entry is confirmed: a priority link made from points costs one point, and a discount code bought with points costs what it was priced at.
-- Each is spent once (the ledger key stops a second run doubling it), and never more than the person still has.
create or replace function public.points_spend_for_entry(e uuid) returns void
language plpgsql security definer set search_path = public
as $$
declare r record; v_name text; amt integer;
begin
  for r in select i.id, i.email, i.competition_id from public.invites i where i.entry_id = e and i.from_points loop
    select name into v_name from public.competitions where id = r.competition_id;
    if public.points_balance(r.email) >= 1 then
      perform public.points_insert(r.email, -1, 'Priority entry: ' || coalesce(v_name, 'a competition'), 'spent', now(), r.competition_id, null, 'priority:' || r.id);
    end if;
  end loop;
  for r in select d.id, d.code, d.points_cost, d.recipient_email, d.competition_id from public.entries en join public.discount_codes d on d.id = en.discount_code_id
            where en.id = e and d.points_cost > 0 and d.points_spent_at is null and d.recipient_email <> '' loop
    select name into v_name from public.competitions where id = r.competition_id;
    amt := least(r.points_cost, public.points_balance(r.recipient_email));
    if amt > 0 then
      perform public.points_insert(r.recipient_email, -amt, 'Discount used: ' || r.code || ' (' || coalesce(v_name, 'a competition') || ')', 'spent', now(), r.competition_id, null, 'discount:' || r.id);
    end if;
    update public.discount_codes set points_spent_at = now() where id = r.id;
  end loop;
end $$;
revoke all on function public.priority_fill(), public.points_spend_for_entry(uuid) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.priority_fill(), public.points_spend_for_entry(uuid) to service_role;
  end if;
end $$;

-- ---- Spend your own points: an emailed one-time code, then a £20 discount for every 4 points -------------------------------------------------
-- Everything here is called only by the waitlist Edge Function (service role). The code is emailed; only its hash is stored, it works for
-- 15 minutes, five wrong tries lock it, and an address with no points is told nothing different from one that has some.
create table if not exists public.points_login (
  id uuid primary key default gen_random_uuid(),
  email text not null check (email = lower(email)),
  code_hash text not null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  attempts integer not null default 0,
  used_at timestamptz
);
alter table public.points_login enable row level security;

create or replace function public.points_login_start(p_email text, th text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); v_name text;
begin
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then return jsonb_build_object('ok', false, 'error', 'invalid_email'); end if;
  if (select count(*) from public.points_login where email = v_email and created_at > now() - interval '1 hour') >= 5 then return jsonb_build_object('ok', false, 'error', 'rate'); end if;
  if not exists (select 1 from public.points_ledger where email = v_email) then return jsonb_build_object('ok', true, 'send', false); end if;
  insert into public.points_login (email, code_hash, expires_at) values (v_email, th, now() + interval '15 minutes');
  select full_name into v_name from public.vol_people where email = v_email;
  return jsonb_build_object('ok', true, 'send', true, 'name', coalesce(v_name, ''));
end $$;

-- Is this a good code for this address? A wrong one counts against the address (five and it is locked until a new one is asked for).
create or replace function public.points_login_ok(p_email text, th text) returns uuid
language plpgsql security definer set search_path = public
as $$
declare v_id uuid;
begin
  select id into v_id from public.points_login
   where email = lower(btrim(coalesce(p_email, ''))) and code_hash = th and used_at is null and expires_at > now() and attempts < 5
   order by created_at desc limit 1;
  if v_id is null then
    update public.points_login set attempts = attempts + 1 where email = lower(btrim(coalesce(p_email, ''))) and used_at is null and expires_at > now();
  end if;
  return v_id;
end $$;

-- What they have and what they can do with it: points, points already set aside (unused codes, priority links waiting), what is free to spend, and the competitions a code can be for.
create or replace function public.points_options(p_email text, th text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); v_bal integer; v_res integer; v_name text;
begin
  if public.points_login_ok(v_email, th) is null then return jsonb_build_object('ok', false, 'error', 'code'); end if;
  v_bal := public.points_balance(v_email);
  v_res := coalesce((select sum(d.points_cost) from public.discount_codes d where d.recipient_email = v_email and d.points_cost > 0 and d.points_spent_at is null and d.active and (d.expires_at is null or d.expires_at > now())), 0)
         + (select count(*) from public.invites i join public.competitions c on c.id = i.competition_id
             where i.email = v_email and i.from_points and i.used_at is null and not c.entries_closed_manually and coalesce(c.entry_closes, 'infinity') > now());
  select full_name into v_name from public.vol_people where email = v_email;
  return jsonb_build_object('ok', true, 'name', coalesce(v_name, ''), 'balance', v_bal, 'reserved', v_res, 'available', greatest(v_bal - v_res, 0),
    'points_per_step', 4, 'step_pence', 2000,
    'codes', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'code', d.code, 'competition', c.name, 'points', d.points_cost, 'pence', d.value, 'expires_at', d.expires_at) order by d.created_at)
        from public.discount_codes d left join public.competitions c on c.id = d.competition_id
       where d.recipient_email = v_email and d.points_cost > 0 and d.points_spent_at is null and d.active and (d.expires_at is null or d.expires_at > now())
         and not exists (select 1 from public.entries e where e.discount_code_id = d.id and (e.status in ('paid', 'comped') or (e.status = 'held' and e.hold_expires_at > now())))), '[]'::jsonb),
    'competitions', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'slug', c.slug, 'start_date', c.start_date) order by c.start_date)
        from public.competitions c where c.published and c.entry_method = 'yne' and not c.entries_closed_manually and coalesce(c.entry_closes, 'infinity') > now() and c.start_date >= current_date), '[]'::jsonb));
end $$;

-- Turn points into a discount code for one competition: £20 for every 4 points (up to 5 steps at a time). The code is only for this email and can be used once.
-- The points are set aside now and come off the balance when an entry using the code is confirmed. Uses up the emailed code.
create or replace function public.points_redeem(p_email text, th text, comp uuid, steps integer) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); v_login uuid; o jsonb; c public.competitions%rowtype; v_name text; v_prefix text; v_code text; u text; tries integer := 0;
  v_row public.discount_codes%rowtype; v_cost integer; v_pence integer;
  alphabet constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
begin
  if steps is null or steps < 1 or steps > 5 then return jsonb_build_object('ok', false, 'error', 'steps'); end if;
  o := public.points_options(v_email, th);
  if not (o->>'ok')::boolean then return o; end if;
  select * into c from public.competitions where id = comp;
  if not found or not c.published or c.entry_method <> 'yne' or c.entries_closed_manually or coalesce(c.entry_closes, 'infinity') <= now() or c.start_date < current_date then return jsonb_build_object('ok', false, 'error', 'competition'); end if;
  v_cost := steps * 4; v_pence := steps * 2000;
  if (o->>'available')::int < v_cost then return jsonb_build_object('ok', false, 'error', 'points', 'available', (o->>'available')::int); end if;
  v_name := o->>'name';
  v_prefix := left(upper(regexp_replace(v_name, '[^A-Za-z]', '', 'g')), 10); if v_prefix = '' then v_prefix := 'YNE'; end if;
  loop
    u := replace(gen_random_uuid()::text, '-', '');
    v_code := v_prefix || '-' || (v_pence / 100)::text || 'OFF-' || (select string_agg(substr(alphabet, (('x' || substr(u, i * 2 - 1, 2))::bit(8)::int % length(alphabet)) + 1, 1), '') from generate_series(1, 6) i);
    exit when not exists (select 1 from public.discount_codes where code_key = upper(v_code));
    tries := tries + 1; if tries > 20 then raise exception 'could not make a unique code'; end if;
  end loop;
  insert into public.discount_codes (competition_id, code, recipient_name, recipient_email, kind, value, max_uses, expires_at, reason, created_by, points_cost)
    values (c.id, v_code, v_name, v_email, 'amount', v_pence, 1, coalesce(c.entry_closes, (c.start_date + 1)::timestamptz), 'Volunteer points: ' || v_cost || ' points for £' || (v_pence / 100), 'self-service', v_cost)
    returning * into v_row;
  update public.points_login set used_at = now() where email = v_email and code_hash = th and used_at is null;
  perform public.points_insert(v_email, 0, 'Discount code made: ' || v_row.code || ' (' || v_cost || ' points held for ' || c.name || ')', 'note', now(), c.id, null, 'code:' || v_row.id);
  return jsonb_build_object('ok', true, 'code', v_row.code, 'discount_pence', v_pence, 'points', v_cost, 'competition', c.name, 'name', v_name, 'slug', c.slug, 'expires_at', v_row.expires_at,
    'available_after', (o->>'available')::int - v_cost);
end $$;
revoke all on function public.points_login_start(text, text), public.points_login_ok(text, text), public.points_options(text, text), public.points_redeem(text, text, uuid, integer) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.points_login_start(text, text), public.points_login_ok(text, text), public.points_options(text, text), public.points_redeem(text, text, uuid, integer) to service_role;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 21. Edit a volunteer: their name, mobile, T-shirt size or email address (entries team only)
-- ---------------------------------------------------------------------------
-- p = { email (who they are now), full_name, new_email (optional), mobile (optional), tshirt (optional), committee (optional true/false), create (optional: add them if new) }
-- A new name shows everywhere (points list, sign-ups, the rota, the referee roster). A new email moves everything that belongs to the old one: sign-ups,
-- rota places, points (including the history, so nothing is lost), unused priority links and unused discount codes, so they still work. The change is
-- written to the audit log with who made it. If the new address already belongs to someone else it is refused: that is two people to merge, not a rename.
create or replace function public.vol_person_update(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, auth
as $$
declare
  v_old text := lower(btrim(coalesce(p->>'email', ''))); v_new text := lower(btrim(coalesce(nullif(p->>'new_email', ''), p->>'email', '')));
  v_name text := btrim(coalesce(p->>'full_name', '')); had public.vol_people%rowtype; v_mobile text; v_shirt text; who text; n_pts integer; v_committee boolean; v_create boolean := coalesce((p->>'create')::boolean, false); v_had boolean;
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if length(v_name) < 2 or length(v_name) > 120 then raise exception 'invalid:name'; end if;
  if v_new !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(v_new) > 200 then raise exception 'invalid:email'; end if;
  select * into had from public.vol_people where email = v_old;
  v_had := found;
  if not v_had and not v_create and not exists (select 1 from public.points_ledger where email = v_old) and not exists (select 1 from public.vol_signups where email = v_old) then raise exception 'not_found'; end if;
  if not v_had and v_create and v_new <> v_old then raise exception 'invalid:email'; end if;
  if not v_had and v_create and (exists (select 1 from public.points_ledger where email = v_old) or exists (select 1 from public.vol_signups where email = v_old)) then raise exception 'exists'; end if;
  v_mobile := left(case when p ? 'mobile' then btrim(coalesce(p->>'mobile', '')) else coalesce(had.mobile, '') end, 40);
  v_shirt := case when p ? 'tshirt' then btrim(coalesce(p->>'tshirt', '')) else coalesce(had.tshirt, '') end;
  if v_shirt not in ('', 'XS', 'S', 'M', 'L', 'XL', '2XL', '3XL', '4XL', '5XL') then raise exception 'invalid:tshirt'; end if;
  select coalesce(email, 'unknown') into who from auth.users where id = auth.uid();
  if v_new <> v_old and (exists (select 1 from public.vol_people where email = v_new) or exists (select 1 from public.points_ledger where email = v_new) or exists (select 1 from public.vol_signups where email = v_new)) then
    raise exception 'exists';
  end if;
  if not v_had then
    insert into public.vol_people (email, full_name, mobile, tshirt) values (v_old, v_name, v_mobile, v_shirt) on conflict (email) do nothing;
  end if;
  update public.vol_people set full_name = v_name, mobile = v_mobile, tshirt = v_shirt, updated_at = now() where email = v_old;
  -- the committee box: ticking starts it today, unticking ends it yesterday (so they count only if they were part of it on a quarter's last day)
  if p ? 'committee' then
    v_committee := coalesce((p->>'committee')::boolean, false);
    if v_committee and not coalesce(had.committee, false) then update public.vol_people set committee = true, committee_from = current_date, committee_until = null where email = v_old;
    elsif not v_committee and coalesce(had.committee, false) then update public.vol_people set committee = false, committee_until = current_date - 1 where email = v_old; end if;
  end if;
  update public.vol_signups set full_name = v_name, mobile = v_mobile, tshirt = v_shirt where email = v_old;
  update public.vol_places set person_name = v_name where email = v_old;
  update public.vol_referees set name = v_name where email = v_old;
  if v_new <> v_old then
    update public.vol_people set email = v_new where email = v_old;
    update public.vol_signups set email = v_new where email = v_old;
    update public.vol_places set email = v_new where email = v_old;
    update public.vol_referees set email = v_new where email = v_old;
    update public.points_ledger set email = v_new where email = v_old;
    update public.invites set email = v_new where email = v_old and used_at is null;
    update public.discount_codes set recipient_email = v_new where recipient_email = v_old and points_spent_at is null and active;
    delete from public.points_login where email = v_old;
  end if;
  insert into public.audit_log (actor_id, actor_email, table_name, row_id, action, before, after)
    values (auth.uid(), coalesce(who, 'system'), 'vol_people', v_old, 'update',
            jsonb_build_object('email', v_old, 'full_name', coalesce(had.full_name, ''), 'mobile', coalesce(had.mobile, ''), 'tshirt', coalesce(had.tshirt, ''), 'committee', coalesce(had.committee, false)),
            jsonb_build_object('email', v_new, 'full_name', v_name, 'mobile', v_mobile, 'tshirt', v_shirt, 'committee', case when p ? 'committee' then coalesce((p->>'committee')::boolean, false) else coalesce(had.committee, false) end));
  select public.points_balance(v_new) into n_pts;
  return jsonb_build_object('email', v_new, 'name', v_name, 'balance', n_pts, 'email_changed', v_new <> v_old);
end $$;
revoke all on function public.vol_person_update(jsonb) from public, anon;
grant execute on function public.vol_person_update(jsonb) to authenticated;


-- ---------------------------------------------------------------------------
-- 22. Committee and executive points: 3 points at the end of every quarter for everyone ticked "part of the committee"
-- ---------------------------------------------------------------------------
-- Tick the box when editing a volunteer (see vol_person_update). Awards start with the quarter ending 31 December 2026. Someone earns a quarter if they were
-- part of the committee on its last day (31 March, 30 June, 30 September, 31 December). Each person and quarter is awarded once, however often this runs, and
-- anything missed is caught up. The waitlist function's timer calls it and emails competitions@ when it awards anything.
create or replace function public.committee_points_award(p_today date default current_date) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare q date; r record; ins boolean; done jsonb := '[]'::jsonb; d date := date '2026-12-31';
begin
  while d <= p_today loop
    q := d;
    for r in select email, full_name from public.vol_people
              where committee and committee_from is not null and committee_from <= q and (committee_until is null or committee_until >= q) loop
      ins := public.points_insert(r.email, 3, 'Committee service: Q' || extract(quarter from q)::int || ' ' || extract(year from q)::int, 'earned',
                                  ((q::timestamp + interval '12 hours') at time zone 'Europe/London'), null, null, 'committee:' || r.email || ':' || q);
      if ins then done := done || jsonb_build_array(jsonb_build_object('name', r.full_name, 'email', r.email, 'quarter', 'Q' || extract(quarter from q)::int || ' ' || extract(year from q)::int)); end if;
    end loop;
    d := (date_trunc('month', (d + 1)::timestamp) + interval '3 months - 1 day')::date;
  end loop;
  return jsonb_build_object('awarded', jsonb_array_length(done), 'people', done);
end $$;
revoke all on function public.committee_points_award(date) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.committee_points_award(date) to service_role;
  end if;
end $$;


-- ---- Give the points of an unused discount code back --------------------------------------------------------------------------------
-- An unused code only holds its points (they come off when an entry using it is confirmed), so giving them back is just switching the code off. A code that
-- is already on an entry (paid, or held while someone pays) cannot be released, and one that has been spent is never given back. Codes that nobody uses also
-- free their points by themselves when entry closes (they expire), with no ledger change needed. Uses the emailed code, which stays good for more releases.
create or replace function public.points_release(p_email text, th text, p_code uuid) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); d public.discount_codes%rowtype; o jsonb; v_comp text;
begin
  if public.points_login_ok(v_email, th) is null then return jsonb_build_object('ok', false, 'error', 'code'); end if;
  select * into d from public.discount_codes where id = p_code and recipient_email = v_email and points_cost > 0 and points_spent_at is null and active for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  if exists (select 1 from public.entries e where e.discount_code_id = d.id and (e.status in ('paid', 'comped') or (e.status = 'held' and e.hold_expires_at > now()))) then
    return jsonb_build_object('ok', false, 'error', 'in_use');
  end if;
  update public.discount_codes set active = false, reason = left(reason || ' (released by the volunteer)', 300) where id = d.id;
  select name into v_comp from public.competitions where id = d.competition_id;
  o := public.points_options(v_email, th);
  return jsonb_build_object('ok', true, 'code', d.code, 'points', d.points_cost, 'competition', coalesce(v_comp, ''), 'available', (o->>'available')::int, 'balance', (o->>'balance')::int);
end $$;
revoke all on function public.points_release(text, text, uuid) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.points_release(text, text, uuid) to service_role;
  end if;
end $$;


-- ---------------------------------------------------------------------------
-- 23. The points history tells the whole story of a discount code: made (points held), then spent when the entry is confirmed, or released
-- ---------------------------------------------------------------------------
-- A note is a ledger line that moves no points (0), so it never changes a balance. A code being made, and later spent or released, each leave a line.
alter table public.points_ledger drop constraint if exists points_ledger_kind_check;
alter table public.points_ledger add constraint points_ledger_kind_check
  check (kind in ('earned', 'spent', 'adjustment', 'forfeit', 'reversal', 'restore', 'import', 'note'));

-- An unused points code that is switched off or deleted (by the volunteer giving it back, or by you on the Codes tab) leaves a "released" note.
create or replace function public.discount_points_released() returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  if old.points_cost > 0 and old.points_spent_at is null and old.recipient_email <> '' and old.active and (tg_op = 'DELETE' or not new.active) then
    perform public.points_insert(old.recipient_email, 0, 'Discount code released: ' || old.code || ' (' || old.points_cost || ' points no longer held)', 'note', now(), old.competition_id, null, 'codeoff:' || old.id);
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;
drop trigger if exists discount_points_released on public.discount_codes;
create trigger discount_points_released after update or delete on public.discount_codes for each row execute function public.discount_points_released();


-- A points code nobody used before it ran out frees its points by itself; this leaves the "expired" line in the history. The waitlist function's timer
-- calls it. A code that is on an entry (paid, or held while someone pays) is left alone, and each code is only noted once.
create or replace function public.points_codes_expire() returns integer
language plpgsql security definer set search_path = public
as $$
declare r record; n integer := 0;
begin
  for r in select d.id, d.code, d.points_cost, d.recipient_email, d.competition_id, d.expires_at as expired_at from public.discount_codes d
            where d.points_cost > 0 and d.points_spent_at is null and d.active and d.recipient_email <> '' and d.expires_at is not null and d.expires_at <= now()
              and not exists (select 1 from public.entries e where e.discount_code_id = d.id and (e.status in ('paid', 'comped') or (e.status = 'held' and e.hold_expires_at > now()))) loop
    if public.points_insert(r.recipient_email, 0, 'Discount code expired: ' || r.code || ' (' || r.points_cost || ' points no longer held)', 'note', r.expired_at, r.competition_id, null, 'codeoff:' || r.id) then n := n + 1; end if;
  end loop;
  return n;
end $$;
revoke all on function public.points_codes_expire() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.points_codes_expire() to service_role;
  end if;
end $$;


-- ---------------------------------------------------------------------------
-- 24. University competitions: a list of universities, used in place of the club list
-- ---------------------------------------------------------------------------
-- When a competition is marked as a university competition (Details tab), lifters pick the university they represent instead of a club. It is stored
-- in the entry's club field, so it shows wherever the club shows (entries, lifting order). The entries team can add and switch off universities.
create table if not exists public.universities (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  name_key text generated always as (lower(btrim(name))) stored unique,
  active boolean not null default true,
  created_at timestamptz not null default now()
);
alter table public.universities enable row level security;
drop policy if exists "public read" on public.universities;
create policy "public read" on public.universities for select to anon, authenticated using (true);
drop policy if exists "entries write" on public.universities;
create policy "entries write" on public.universities for all to authenticated using (public.is_entries()) with check (public.is_entries());
grant select on public.universities to anon;
grant select, insert, update, delete on public.universities to authenticated;
insert into public.universities (name) values
  ('Newcastle University'), ('Northumbria University'), ('Durham University'), ('Leeds University'), ('Leeds Beckett University'),
  ('Sheffield Hallam University'), ('University of Sheffield'), ('University of York'), ('York St John University'), ('Askham Bryan College'), ('Teesside University')
on conflict (name_key) do nothing;
update public.universities set name = 'Leeds University' where name_key = 'university of leeds' and not exists (select 1 from public.universities where name_key = 'leeds university');       -- the name lifters have used in past years
-- (An earlier version of this file seeded "Aston University" by mistake: it was meant to be Askham Bryan College, York.)
update public.universities set name = 'Askham Bryan College' where name_key = 'aston university' and not exists (select 1 from public.universities where name_key = 'askham bryan college');

-- ---------------------------------------------------------------------------
-- 25. Emails when the lifting order is published or finalised, when entries close, and when the rota is published
-- ---------------------------------------------------------------------------
-- Lifting order: publishing while entries are open emails the provisional order (the entries team chooses). Once entries have closed, the entries
-- team marks the order final, which publishes it if it is not already and emails the final order. This function is the "mark final" step.
create or replace function public.lifting_order_finalise(c uuid) returns text
language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if not exists (select 1 from public.competitions co where co.id = c and (co.entries_closed_manually or (co.entry_closes is not null and co.entry_closes <= now()))) then
    raise exception 'invalid:not_closed';
  end if;
  if not exists (select 1 from public.lo_assignments a join public.lo_flights f on f.id = a.flight_id
                 join public.lo_sessions s on s.id = f.session_id where s.competition_id = c) then
    raise exception 'invalid:empty_order';
  end if;
  update public.lifting_orders set status = 'published', published_as = 'final', published_at = coalesce(published_at, now()), final_at = coalesce(final_at, now()) where competition_id = c;
  return 'final';
end $$;
revoke all on function public.lifting_order_finalise(uuid) from public, anon;
grant execute on function public.lifting_order_finalise(uuid) to authenticated;

-- Entries closed: everyone entered is emailed once, automatically (by the five-minute check). The first time this runs, competitions that have
-- already closed are marked as done, so nobody is emailed about an old closure.
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'competitions' and column_name = 'entries_closed_emailed_at') then
    alter table public.competitions add column entries_closed_emailed_at timestamptz;
    update public.competitions set entries_closed_emailed_at = now() where entries_closed_manually or (entry_closes is not null and entry_closes <= now());
  end if;
end $$;
create or replace function public.entries_closed_pending() returns setof uuid
language sql stable security definer set search_path = public
as $$
  select co.id from public.competitions co
   where co.entries_closed_emailed_at is null and co.entry_method = 'yne' and co.start_date >= current_date
     and (co.entries_closed_manually or (co.entry_closes is not null and co.entry_closes <= now()))
     and exists (select 1 from public.entries e where e.competition_id = co.id and e.status in ('paid', 'comped'));
$$;
create or replace function public.entries_closed_info(c uuid) returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'order_published', coalesce((select lo.status = 'published' from public.lifting_orders lo where lo.competition_id = c), false),
    'people', coalesce((select jsonb_agg(jsonb_build_object('email', g.email, 'name', g.names) order by g.email)
      from (select lower(e.email) as email, string_agg(distinct e.full_name, ' and ') as names
              from public.entries e where e.competition_id = c and e.status in ('paid', 'comped') and coalesce(e.email, '') <> '' group by lower(e.email)) g), '[]'::jsonb));
$$;
create or replace function public.entries_closed_mark(c uuid) returns void
language sql security definer set search_path = public
as $$ update public.competitions set entries_closed_emailed_at = now() where id = c; $$;

-- Rota: publishing emails each volunteer who has a role, once. Unpublishing and publishing again does not email again.
alter table public.vol_rota add column if not exists emailed_at timestamptz;
alter table public.vol_rota add column if not exists emailed_count integer;
create or replace function public.rota_share_info(c uuid) returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'published', r.status = 'published', 'emailed_at', r.emailed_at,
    'people', coalesce((select jsonb_agg(jsonb_build_object('email', g.email, 'name', g.name, 'roles', g.roles) order by g.email)
      from (select lower(p.email) as email, max(nullif(p.person_name, '')) as name,
                   jsonb_agg(jsonb_build_object('session', s.label, 'when', s.when_text, 'role', ro.name) order by s.sort_order, ro.sort_order) as roles
              from public.vol_places p
              join public.vol_sessions s on s.id = p.vol_session_id
              join public.vol_roles ro on ro.id = p.role_id
             where s.competition_id = c and coalesce(p.email, '') <> '' and p.status = 'planned'
             group by lower(p.email)) g), '[]'::jsonb))
  from public.vol_rota r where r.competition_id = c;
$$;
create or replace function public.rota_mark_emailed(c uuid, n integer) returns void
language sql security definer set search_path = public
as $$ update public.vol_rota set emailed_at = now(), emailed_count = n where competition_id = c; $$;

revoke all on function public.entries_closed_pending(), public.entries_closed_info(uuid), public.entries_closed_mark(uuid),
  public.rota_share_info(uuid), public.rota_mark_emailed(uuid, integer) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.entries_closed_pending(), public.entries_closed_info(uuid), public.entries_closed_mark(uuid),
      public.rota_share_info(uuid), public.rota_mark_emailed(uuid, integer) to service_role;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 26. Security hardening (from the security review)
-- ---------------------------------------------------------------------------
-- (a) The volunteer points list used to be one function that handed every volunteer's full name and balance to anyone. It is replaced by a search
--     (at least 3 letters, a few results at a time) and a count, so the whole list cannot be downloaded in one go.
drop function if exists public.points_public_list();
create or replace function public.points_public_search(q text) returns table (name text, points integer)
language sql stable security definer set search_path = public
as $$
  select p.full_name, b.points from public.vol_people p
  cross join lateral (select public.points_balance(p.email) as points) b
  where length(btrim(coalesce(q, ''))) >= 3 and b.points > 0 and p.full_name ilike '%' || replace(replace(replace(btrim(q), '\', '\\'), '%', '\%'), '_', '\_') || '%'
  order by b.points desc, p.full_name limit 25
$$;
create or replace function public.points_public_count() returns integer
language sql stable security definer set search_path = public
as $$ select count(*)::int from public.vol_people p where public.points_balance(p.email) > 0 $$;
revoke all on function public.points_public_search(text), public.points_public_count() from public;
grant execute on function public.points_public_search(text), public.points_public_count() to anon, authenticated;

-- (b) Trigger functions are never called by hand: nobody on the public API needs to run them.
revoke all on function public.audit_row(), public.competition_fee_snapshot(), public.discount_points_released(), public.handle_new_user() from public, anon, authenticated;

-- (c) Defence in depth for tables: row security already limits who sees what, but Supabase also grants the API roles every privilege on new tables.
--     The public never writes to a table directly (writes go through our server), and nobody on the API needs to truncate, reference or add triggers.
revoke insert, update, delete, truncate, references, trigger on all tables in schema public from anon;
revoke truncate, references, trigger on all tables in schema public from authenticated;

-- (d) Only the entries team (and admins) can delete a competition. Content editors can still add and change them, but deleting one also removes its
--     volunteer sign-ups, waiting list and discount codes, which is not a content edit.
drop policy if exists "editors all" on public.competitions;
drop policy if exists "editors read" on public.competitions;
drop policy if exists "editors add" on public.competitions;
drop policy if exists "editors change" on public.competitions;
drop policy if exists "entries delete" on public.competitions;
create policy "editors read" on public.competitions for select to authenticated using (public.is_editor());
create policy "editors add" on public.competitions for insert to authenticated with check (public.is_editor());
create policy "editors change" on public.competitions for update to authenticated using (public.is_editor()) with check (public.is_editor());
create policy "entries delete" on public.competitions for delete to authenticated using (public.is_entries());

-- ---------------------------------------------------------------------------
-- 27. Manage your entry: lifters look at their own entry and ask for changes
-- ---------------------------------------------------------------------------
-- A lifter asks for an emailed one-time code (the same pattern as spending volunteer points), then sees their entries. Small things (name, club or
-- university, Instagram, OpenIPF link, membership number) they change straight away. A different weight class or equipment is a REQUEST the entries
-- team approves or declines, and so is cancelling. Event, date of birth, sex and anything that touches money stay with an email to the team.
-- Once entries have closed there are no changes, only a cancellation request (and no refund). Everything is recorded in entry_requests.
-- All of the lifter functions are called only by the waitlist Edge Function (service role).
create table if not exists public.entry_login (
  id uuid primary key default gen_random_uuid(),
  email text not null check (email = lower(email)),
  code_hash text not null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  attempts integer not null default 0,
  used_at timestamptz
);
alter table public.entry_login enable row level security;

create table if not exists public.entry_requests (
  id uuid primary key default gen_random_uuid(),
  entry_id uuid not null references public.entries (id) on delete cascade,
  kind text not null check (kind in ('change', 'cancel', 'update')),                       -- update = a small change applied straight away
  status text not null default 'pending' check (status in ('pending', 'approved', 'declined', 'withdrawn', 'applied')),
  changes jsonb not null default '{}'::jsonb,                                                 -- what to apply, for the system
  before jsonb not null default '{}'::jsonb,                                                  -- "Weight class": "Men's 93 kg" ... in words, for the desk and the history
  after jsonb not null default '{}'::jsonb,
  note text not null default '',                                                              -- the lifter's note
  decline_reason text not null default '',
  decided_by text not null default '',
  decided_at timestamptz,
  created_at timestamptz not null default now()
);
create unique index if not exists entry_requests_one_pending on public.entry_requests (entry_id) where status = 'pending';
create index if not exists entry_requests_entry on public.entry_requests (entry_id, created_at desc);
alter table public.entry_requests enable row level security;
drop policy if exists "entries team" on public.entry_requests;
create policy "entries team" on public.entry_requests for all to authenticated using (public.is_entries()) with check (public.is_entries());
drop trigger if exists entry_requests_audit on public.entry_requests;
create trigger entry_requests_audit after insert or update or delete on public.entry_requests for each row execute function public.audit_row();

create or replace function public.entry_login_start(p_email text, th text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); v_name text;
begin
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then return jsonb_build_object('ok', false, 'error', 'invalid_email'); end if;
  if (select count(*) from public.entry_login where email = v_email and created_at > now() - interval '1 hour') >= 5 then return jsonb_build_object('ok', false, 'error', 'rate'); end if;
  select e.full_name into v_name from public.entries e join public.competitions c on c.id = e.competition_id
   where e.email = v_email and e.status in ('paid', 'comped') and c.start_date >= current_date order by e.created_at desc limit 1;
  if v_name is null then return jsonb_build_object('ok', true, 'send', false); end if;       -- the same answer whether or not there is an entry
  insert into public.entry_login (email, code_hash, expires_at) values (v_email, th, now() + interval '15 minutes');
  return jsonb_build_object('ok', true, 'send', true, 'name', v_name);
end $$;

create or replace function public.entry_login_ok(p_email text, th text) returns uuid
language plpgsql security definer set search_path = public
as $$
declare v_id uuid;
begin
  select id into v_id from public.entry_login
   where email = lower(btrim(coalesce(p_email, ''))) and code_hash = th and used_at is null and expires_at > now() and attempts < 5
   order by created_at desc limit 1;
  if v_id is null then
    update public.entry_login set attempts = attempts + 1 where email = lower(btrim(coalesce(p_email, ''))) and used_at is null and expires_at > now();
  end if;
  return v_id;
end $$;

-- "Men's 93 kg" for a weight class.
create or replace function public.class_text(sex text, label text) returns text
language sql immutable as $$ select case when sex = 'F' then 'Women''s ' else 'Men''s ' end || label || ' kg' $$;
-- Can this entry still be changed? Not once entries have closed (the closing date has passed, or the team closed them).
create or replace function public.entry_changes_open(c uuid) returns boolean
language sql stable security definer set search_path = public
as $$ select coalesce(not co.entries_closed_manually and (co.entry_closes is null or co.entry_closes > now()), false) from public.competitions co where co.id = c $$;
-- The weight classes this entry may move to: the same sex, and the same age rule as when they entered.
create or replace function public.entry_allowed_classes(eid uuid) returns table (id uuid, label text, text text)
language sql stable security definer set search_path = public
as $$
  select w.id, w.label, public.class_text(w.sex, w.label) from public.entries e join public.competitions c on c.id = e.competition_id
  join public.weight_classes w on w.sex = e.sex and w.active and (w.min_age_category = '' or w.min_age_category = public.age_category_on(e.date_of_birth, c.start_date))
  where e.id = eid order by w.sort_order
$$;

-- Everything the page shows: their upcoming entries, what they can change, and any requests.
create or replace function public.entry_portal(p_email text, th text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, '')));
begin
  if public.entry_login_ok(v_email, th) is null then return jsonb_build_object('ok', false, 'error', 'code'); end if;
  return jsonb_build_object('ok', true,
    'clubs', coalesce((select jsonb_agg(name order by name) from public.clubs where active), '[]'::jsonb),
    'universities', coalesce((select jsonb_agg(name order by name) from public.universities where active), '[]'::jsonb),
    'entries', coalesce((select jsonb_agg(jsonb_build_object(
        'entry_id', e.id, 'status', e.status, 'name', e.full_name, 'event', e.event, 'equipment', e.equipment, 'sex', e.sex,
        'weight_class_id', e.weight_class_id, 'weight_class', case when w.id is null then '' else public.class_text(w.sex, w.label) end,
        'club', e.club, 'instagram', e.instagram, 'openipf_url', e.openipf_url, 'bp_number', e.bp_number, 'price_pence', e.price_pence,
        'competition', jsonb_build_object('name', c.name, 'slug', c.slug, 'start_date', c.start_date, 'entry_closes', c.entry_closes, 'is_university', c.is_university),
        'open', public.entry_changes_open(c.id),
        'equipment_options', coalesce((select to_jsonb(s.equipment) from public.entry_settings s where s.competition_id = c.id), '["classic","equipped"]'::jsonb),
        'classes', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'text', a.text)) from public.entry_allowed_classes(e.id) a), '[]'::jsonb),
        'requests', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'kind', r.kind, 'status', r.status, 'before', r.before, 'after', r.after, 'changes', r.changes,
            'note', r.note, 'decline_reason', r.decline_reason, 'created_at', r.created_at, 'decided_at', r.decided_at) order by r.created_at desc)
          from (select * from public.entry_requests x where x.entry_id = e.id and x.kind <> 'update' order by x.created_at desc limit 5) r), '[]'::jsonb)
      ) order by c.start_date, e.created_at)
      from public.entries e join public.competitions c on c.id = e.competition_id left join public.weight_classes w on w.id = e.weight_class_id
      where e.email = v_email and e.status in ('paid', 'comped') and c.start_date >= current_date), '[]'::jsonb));
end $$;

-- Small changes, applied straight away (and recorded).
create or replace function public.entry_update(p_email text, th text, eid uuid, p jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); e public.entries%rowtype; c public.competitions%rowtype; s public.entry_settings%rowtype;
  v_name text; v_club text; v_ig text; v_url text; v_bp text; b jsonb := '{}'::jsonb; a jsonb := '{}'::jsonb;
begin
  if public.entry_login_ok(v_email, th) is null then return jsonb_build_object('ok', false, 'error', 'code'); end if;
  select * into e from public.entries where id = eid and email = v_email and status in ('paid', 'comped');
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  select * into c from public.competitions where id = e.competition_id;
  if not public.entry_changes_open(c.id) then return jsonb_build_object('ok', false, 'error', 'closed'); end if;
  select * into s from public.entry_settings where competition_id = c.id;
  if p ? 'full_name' then
    v_name := btrim(regexp_replace(coalesce(p->>'full_name', ''), '\s+', ' ', 'g'));
    if length(v_name) < 2 or length(v_name) > 120 then return jsonb_build_object('ok', false, 'error', 'invalid:full_name'); end if;
    if v_name <> e.full_name then b := b || jsonb_build_object('Name', e.full_name); a := a || jsonb_build_object('Name', v_name); end if;
  end if;
  if p ? 'club' then
    v_club := btrim(coalesce(p->>'club', ''));
    if lower(v_club) = 'unattached' then v_club := ''; end if;
    if c.is_university then
      if v_club = '' or length(v_club) > 120 then return jsonb_build_object('ok', false, 'error', 'invalid:university'); end if;
      select coalesce((select name from public.universities where name_key = lower(v_club) and active), v_club) into v_club;
    elsif v_club <> '' then
      select name into v_club from public.clubs where name_key = lower(v_club) and active;
      if not found then return jsonb_build_object('ok', false, 'error', 'invalid:club'); end if;
    end if;
    if v_club <> e.club then b := b || jsonb_build_object(case when c.is_university then 'University' else 'Club' end, case when e.club = '' then '(none)' else e.club end);
      a := a || jsonb_build_object(case when c.is_university then 'University' else 'Club' end, case when v_club = '' then '(none)' else v_club end); end if;
  end if;
  if p ? 'instagram' then
    v_ig := regexp_replace(btrim(coalesce(p->>'instagram', '')), '^@', '');
    if v_ig !~ '^[A-Za-z0-9._]{0,30}$' then return jsonb_build_object('ok', false, 'error', 'invalid:instagram'); end if;
    if v_ig <> e.instagram then b := b || jsonb_build_object('Instagram', case when e.instagram = '' then '(none)' else '@' || e.instagram end);
      a := a || jsonb_build_object('Instagram', case when v_ig = '' then '(none)' else '@' || v_ig end); end if;
  end if;
  if p ? 'openipf_url' then
    v_url := btrim(coalesce(p->>'openipf_url', ''));
    if v_url <> '' and v_url !~* '^https://(www\.)?openipf\.org/.+' then return jsonb_build_object('ok', false, 'error', 'invalid:openipf'); end if;
    if v_url = '' and (s.openipf_mode = 'required' or s.qualification_mode in ('glp', 'totals')) then return jsonb_build_object('ok', false, 'error', 'invalid:openipf'); end if;
    if length(v_url) > 300 then return jsonb_build_object('ok', false, 'error', 'invalid:openipf'); end if;
    if v_url <> e.openipf_url then b := b || jsonb_build_object('OpenIPF link', case when e.openipf_url = '' then '(none)' else e.openipf_url end);
      a := a || jsonb_build_object('OpenIPF link', case when v_url = '' then '(none)' else v_url end); end if;
  end if;
  if p ? 'bp_number' then
    v_bp := btrim(coalesce(p->>'bp_number', ''));
    if v_bp = '' or length(v_bp) > 30 then return jsonb_build_object('ok', false, 'error', 'invalid:bp_number'); end if;
    if v_bp <> e.bp_number then b := b || jsonb_build_object('Membership number', e.bp_number); a := a || jsonb_build_object('Membership number', v_bp); end if;
  end if;
  if a = '{}'::jsonb then return jsonb_build_object('ok', true, 'unchanged', true); end if;
  update public.entries set full_name = coalesce(v_name, full_name), club = coalesce(v_club, club), instagram = coalesce(v_ig, instagram),
         openipf_url = coalesce(v_url, openipf_url), bp_number = coalesce(v_bp, bp_number),
         membership_checked = case when v_bp is not null and v_bp <> e.bp_number and e.is_guest then false else membership_checked end
   where id = e.id;
  insert into public.entry_requests (entry_id, kind, status, changes, before, after, decided_by, decided_at) values (e.id, 'update', 'applied', p - 'x', b, a, 'the lifter', now());
  return jsonb_build_object('ok', true, 'applied', a);
end $$;

-- Ask for a different weight class or equipment, or to cancel. The team decides.
create or replace function public.entry_request_create(p_email text, th text, eid uuid, p jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); e public.entries%rowtype; c public.competitions%rowtype; s public.entry_settings%rowtype;
  v_kind text := coalesce(p->>'kind', ''); v_note text := left(btrim(coalesce(p->>'note', '')), 500); v_class uuid; v_equip text;
  w public.weight_classes%rowtype; cur public.weight_classes%rowtype; b jsonb := '{}'::jsonb; a jsonb := '{}'::jsonb; ch jsonb := '{}'::jsonb; v_open boolean; v_id uuid;
begin
  if public.entry_login_ok(v_email, th) is null then return jsonb_build_object('ok', false, 'error', 'code'); end if;
  select * into e from public.entries where id = eid and email = v_email and status in ('paid', 'comped');
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  select * into c from public.competitions where id = e.competition_id;
  if c.start_date < current_date then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  v_open := public.entry_changes_open(c.id);
  if exists (select 1 from public.entry_requests where entry_id = e.id and status = 'pending') then return jsonb_build_object('ok', false, 'error', 'pending'); end if;
  if v_kind = 'cancel' then
    ch := jsonb_build_object('refund_possible', v_open);
    a := jsonb_build_object('Cancellation', case when v_open then 'Requested (a refund is possible until entries close)' else 'Requested after entries closed (no refund)' end);
  elsif v_kind = 'change' then
    if not v_open then return jsonb_build_object('ok', false, 'error', 'closed'); end if;
    select * into s from public.entry_settings where competition_id = c.id;
    v_class := nullif(p->>'weight_class_id', '')::uuid; v_equip := nullif(p->>'equipment', '');
    if v_class is not null and v_class is distinct from e.weight_class_id then
      select * into w from public.weight_classes x where x.id = v_class and x.sex = e.sex and x.active
         and (x.min_age_category = '' or x.min_age_category = public.age_category_on(e.date_of_birth, c.start_date));
      if not found then return jsonb_build_object('ok', false, 'error', 'invalid:weight_class'); end if;
      select * into cur from public.weight_classes where id = e.weight_class_id;
      ch := ch || jsonb_build_object('weight_class_id', v_class);
      b := b || jsonb_build_object('Weight class', coalesce(public.class_text(cur.sex, cur.label), '(none)')); a := a || jsonb_build_object('Weight class', public.class_text(w.sex, w.label));
    end if;
    if v_equip is not null and v_equip is distinct from e.equipment then
      if v_equip not in ('classic', 'equipped') or (s.equipment is not null and not (v_equip = any (s.equipment))) then return jsonb_build_object('ok', false, 'error', 'invalid:equipment'); end if;
      ch := ch || jsonb_build_object('equipment', v_equip);
      b := b || jsonb_build_object('Equipment', initcap(coalesce(e.equipment, ''))); a := a || jsonb_build_object('Equipment', initcap(v_equip));
    end if;
    if ch = '{}'::jsonb then return jsonb_build_object('ok', false, 'error', 'nothing'); end if;
  else
    return jsonb_build_object('ok', false, 'error', 'invalid:kind');
  end if;
  insert into public.entry_requests (entry_id, kind, changes, before, after, note) values (e.id, v_kind, ch, b, a, v_note) returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id, 'kind', v_kind, 'before', b, 'after', a, 'note', v_note, 'open', v_open,
    'name', e.full_name, 'email', e.email, 'competition', c.name, 'competition_id', c.id, 'slug', c.slug, 'start_date', c.start_date);
end $$;

create or replace function public.entry_request_withdraw(p_email text, th text, rid uuid) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); n integer;
begin
  if public.entry_login_ok(v_email, th) is null then return jsonb_build_object('ok', false, 'error', 'code'); end if;
  update public.entry_requests r set status = 'withdrawn', decided_at = now(), decided_by = 'the lifter'
   from public.entries e where r.id = rid and r.status = 'pending' and r.entry_id = e.id and e.email = v_email and r.kind <> 'update';
  get diagnostics n = row_count;
  return jsonb_build_object('ok', n = 1, 'error', case when n = 1 then null else 'not_found' end);
end $$;

-- The entries team decides a request (called by the waitlist function after it has checked they are on the team).
-- Approving a change makes it. Approving a cancellation only records it: the entry is cancelled first through Cancel or refund, so the money is handled there.
create or replace function public.entry_request_decide(rid uuid, approve boolean, reason text, actor text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare r public.entry_requests%rowtype; e public.entries%rowtype; c public.competitions%rowtype; v_class uuid; v_equip text; v_qual text; v_order jsonb := null;
begin
  select * into r from public.entry_requests where id = rid and kind <> 'update' for update;
  if not found or r.status <> 'pending' then return jsonb_build_object('ok', false, 'error', 'not_pending'); end if;
  select * into e from public.entries where id = r.entry_id for update;
  select * into c from public.competitions where id = e.competition_id;
  if not approve then
    if btrim(coalesce(reason, '')) = '' then return jsonb_build_object('ok', false, 'error', 'reason'); end if;
    update public.entry_requests set status = 'declined', decline_reason = left(btrim(reason), 500), decided_by = coalesce(actor, ''), decided_at = now() where id = r.id;
  elsif r.kind = 'cancel' then
    if e.status not in ('cancelled', 'refunded') then return jsonb_build_object('ok', false, 'error', 'entry_not_cancelled'); end if;
    update public.entry_requests set status = 'approved', decided_by = coalesce(actor, ''), decided_at = now() where id = r.id;
  else
    if e.status not in ('paid', 'comped') then return jsonb_build_object('ok', false, 'error', 'entry_not_live'); end if;
    v_class := nullif(r.changes->>'weight_class_id', '')::uuid; v_equip := nullif(r.changes->>'equipment', '');
    if v_class is not null and not exists (select 1 from public.entry_allowed_classes(e.id) a where a.id = v_class) then return jsonb_build_object('ok', false, 'error', 'invalid:weight_class'); end if;
    update public.entries set weight_class_id = coalesce(v_class, weight_class_id), equipment = coalesce(v_equip, equipment) where id = e.id;
    update public.entries set qualification = public.qualification_of(e.id) where id = e.id;
    update public.entry_requests set status = 'approved', decided_by = coalesce(actor, ''), decided_at = now() where id = r.id;
  end if;
  select jsonb_build_object('session_no', s.session_no, 'day', s.day, 'flight', f.letter) into v_order
    from public.lo_assignments a join public.lo_flights f on f.id = a.flight_id join public.lo_sessions s on s.id = f.session_id where a.entry_id = e.id;
  select qualification into v_qual from public.entries where id = e.id;
  return jsonb_build_object('ok', true, 'kind', r.kind, 'status', case when approve then 'approved' else 'declined' end, 'before', r.before, 'after', r.after,
    'reason', coalesce(reason, ''), 'name', e.full_name, 'email', e.email, 'competition', c.name, 'slug', c.slug, 'start_date', c.start_date,
    'lifting_order', v_order, 'qualification', v_qual, 'refund_possible', coalesce((r.changes->>'refund_possible')::boolean, false));
end $$;

revoke all on function public.entry_login_start(text, text), public.entry_login_ok(text, text), public.entry_portal(text, text), public.entry_update(text, text, uuid, jsonb),
  public.entry_request_create(text, text, uuid, jsonb), public.entry_request_withdraw(text, text, uuid), public.entry_request_decide(uuid, boolean, text, text),
  public.entry_allowed_classes(uuid), public.entry_changes_open(uuid) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.entry_login_start(text, text), public.entry_login_ok(text, text), public.entry_portal(text, text), public.entry_update(text, text, uuid, jsonb),
      public.entry_request_create(text, text, uuid, jsonb), public.entry_request_withdraw(text, text, uuid), public.entry_request_decide(uuid, boolean, text, text),
      public.entry_allowed_classes(uuid), public.entry_changes_open(uuid) to service_role;
  end if;
end $$;
-- New tables get open privileges from Supabase by default: take the public's away (row security would stop them anyway).
revoke all on public.entry_login, public.entry_requests from anon;
revoke truncate, references, trigger on public.entry_login, public.entry_requests from authenticated;
revoke all on public.entry_login from authenticated;
grant select, insert, update, delete on public.entry_requests to authenticated;                  -- row security limits it to the entries team

-- ---------------------------------------------------------------------------
-- 28. Gym day passes: spend 2 volunteer points for a day pass at a partner gym
-- ---------------------------------------------------------------------------
-- The volunteer gets an email with a QR code; the gym gets an email naming them. At the gym, scanning the code opens a page showing whether
-- the pass is valid, with a button to mark it used. Only a hash of each pass's secret is kept, so the pass can be checked but never read back.
-- The points are taken when the pass is claimed (a pass is a promise to the gym). An unused pass can be given back for its points, by the
-- volunteer or by the entries team. A pass lasts 90 days.
create table if not exists public.gyms (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(btrim(name)) between 2 and 120),
  address text not null default '' check (length(address) <= 300),
  contact_email text not null check (contact_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),                 -- always: this is where the gym is told a volunteer is coming
  details text not null default '' check (length(details) <= 600),            -- what the pass covers, opening times, anything to bring
  active boolean not null default true,
  sort_order integer not null default 100,
  created_at timestamptz not null default now()
);
create table if not exists public.day_passes (
  id uuid primary key default gen_random_uuid(),
  gym_id uuid not null references public.gyms (id),
  email text not null check (email = lower(email)),
  full_name text not null default '',
  points integer not null default 2 check (points > 0),
  token_hash text not null unique,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  used_at timestamptz,
  cancelled_at timestamptz
);
create index if not exists day_passes_email on public.day_passes (email);
create index if not exists day_passes_gym on public.day_passes (gym_id);
alter table public.gyms enable row level security;
alter table public.day_passes enable row level security;
drop policy if exists "entries manage" on public.gyms;
create policy "entries manage" on public.gyms for all to authenticated using (public.is_entries()) with check (public.is_entries());
drop policy if exists "entries read" on public.day_passes;
create policy "entries read" on public.day_passes for select to authenticated using (public.is_entries());
revoke all on public.gyms, public.day_passes from anon;
revoke all on public.day_passes from authenticated;
revoke truncate, references, trigger on public.gyms from authenticated;
grant select, insert, update, delete on public.gyms to authenticated;                 -- row security limits it to the entries team
grant select on public.day_passes to authenticated;                                    -- changes only through the functions below
drop trigger if exists gyms_audit on public.gyms;
create trigger gyms_audit after insert or update or delete on public.gyms for each row execute function public.audit_row();
drop trigger if exists day_passes_audit on public.day_passes;
create trigger day_passes_audit after insert or update or delete on public.day_passes for each row execute function public.audit_row();

-- What the volunteer sees: the gyms they can choose and their own passes. (Called with the emailed code, like the points options.)
create or replace function public.pass_options(p_email text, th text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, '')));
begin
  if public.points_login_ok(v_email, th) is null then return jsonb_build_object('ok', false, 'error', 'code'); end if;
  return jsonb_build_object('ok', true, 'pass_points', 2,
    'gyms', coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'name', g.name, 'address', g.address, 'details', g.details) order by g.sort_order, g.name)
                        from public.gyms g where g.active), '[]'::jsonb),
    'passes', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'gym', g.name, 'created_at', d.created_at, 'expires_at', d.expires_at, 'used_at', d.used_at,
                          'state', case when d.used_at is not null then 'used' when d.expires_at <= now() then 'expired' else 'valid' end) order by d.created_at desc)
                        from public.day_passes d join public.gyms g on g.id = d.gym_id
                       where d.email = v_email and d.cancelled_at is null and d.created_at > now() - interval '12 months'), '[]'::jsonb));
end $$;

-- Claim a pass: 2 points now, one pass per gym at a time. p_token_hash is the hash of the secret the server made for the QR code.
create or replace function public.pass_claim(p_email text, th text, p_gym uuid, p_token_hash text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); o jsonb; g public.gyms%rowtype; v_name text; v_row public.day_passes%rowtype; v_cost constant integer := 2;
begin
  if coalesce(p_token_hash, '') !~ '^[0-9a-f]{64}$' then return jsonb_build_object('ok', false, 'error', 'bad_request'); end if;
  o := public.points_options(v_email, th);
  if not (o->>'ok')::boolean then return o; end if;
  select * into g from public.gyms where id = p_gym and active;
  if not found then return jsonb_build_object('ok', false, 'error', 'gym'); end if;
  if exists (select 1 from public.day_passes d where d.email = v_email and d.gym_id = g.id and d.used_at is null and d.cancelled_at is null and d.expires_at > now()) then
    return jsonb_build_object('ok', false, 'error', 'have_one');
  end if;
  if (o->>'available')::int < v_cost then return jsonb_build_object('ok', false, 'error', 'points', 'available', (o->>'available')::int); end if;
  v_name := coalesce(o->>'name', '');
  insert into public.day_passes (gym_id, email, full_name, points, token_hash, expires_at)
    values (g.id, v_email, v_name, v_cost, p_token_hash, now() + interval '90 days') returning * into v_row;
  update public.points_login set used_at = now() where email = v_email and code_hash = th and used_at is null;
  perform public.points_insert(v_email, -v_cost, 'Gym day pass: ' || g.name, 'spent', now(), null, null, 'pass:' || v_row.id);
  return jsonb_build_object('ok', true, 'pass_id', v_row.id, 'name', v_name, 'expires_at', v_row.expires_at, 'points', v_cost, 'available_after', (o->>'available')::int - v_cost,
    'gym', jsonb_build_object('name', g.name, 'address', g.address, 'details', g.details, 'contact_email', g.contact_email));
end $$;

-- Give an unused pass back: the points return. (By the volunteer, with the emailed code.)
create or replace function public.pass_release(p_email text, th text, p_pass uuid) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); d public.day_passes%rowtype; g public.gyms%rowtype;
begin
  if public.points_login_ok(v_email, th) is null then return jsonb_build_object('ok', false, 'error', 'code'); end if;
  select * into d from public.day_passes where id = p_pass and email = v_email for update;
  if not found or d.cancelled_at is not null then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  if d.used_at is not null then return jsonb_build_object('ok', false, 'error', 'used'); end if;
  if d.expires_at <= now() then return jsonb_build_object('ok', false, 'error', 'expired'); end if;
  select * into g from public.gyms where id = d.gym_id;
  update public.day_passes set cancelled_at = now() where id = d.id;
  perform public.points_insert(v_email, d.points, 'Gym day pass given back: ' || g.name, 'restore', now(), null, null, 'pass-back:' || d.id);
  return jsonb_build_object('ok', true, 'gym', g.name, 'contact_email', g.contact_email, 'name', d.full_name, 'points', d.points, 'balance', public.points_balance(v_email));
end $$;

-- The gym scans the code: is this pass good? (Called by the server for anyone holding the secret.)
create or replace function public.pass_lookup(p_token_hash text) returns jsonb
language sql stable security definer set search_path = public
as $$
  select coalesce((select jsonb_build_object('ok', true, 'name', d.full_name, 'gym', g.name, 'expires_at', d.expires_at, 'used_at', d.used_at,
           'status', case when d.cancelled_at is not null then 'cancelled' when d.used_at is not null then 'used' when d.expires_at <= now() then 'expired' else 'valid' end)
         from public.day_passes d join public.gyms g on g.id = d.gym_id where d.token_hash = p_token_hash),
         jsonb_build_object('ok', false, 'status', 'unknown'))
$$;

-- The gym marks it used. One pass, one use: the update only happens while it is still good.
create or replace function public.pass_use(p_token_hash text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare d public.day_passes%rowtype;
begin
  update public.day_passes set used_at = now()
   where token_hash = p_token_hash and used_at is null and cancelled_at is null and expires_at > now() returning * into d;
  if found then
    return public.pass_lookup(p_token_hash) || jsonb_build_object('just_used', true, 'email', d.email);
  end if;
  return public.pass_lookup(p_token_hash) || jsonb_build_object('just_used', false);
end $$;

-- If the pass email could not be sent, the server undoes the claim: the pass is cancelled and the points come back.
create or replace function public.pass_unclaim(p_pass uuid) returns void
language plpgsql security definer set search_path = public
as $$
declare d public.day_passes%rowtype;
begin
  select * into d from public.day_passes where id = p_pass and used_at is null and cancelled_at is null for update;
  if not found then return; end if;
  update public.day_passes set cancelled_at = now() where id = d.id;
  perform public.points_insert(d.email, d.points, 'Gym day pass undone: the email could not be sent', 'restore', now(), null, null, 'pass-back:' || d.id);
end $$;

-- The entries team can cancel an unused pass and give the points back.
create or replace function public.pass_cancel(p_pass uuid) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare d public.day_passes%rowtype; g public.gyms%rowtype;
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  select * into d from public.day_passes where id = p_pass for update;
  if not found or d.cancelled_at is not null then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  if d.used_at is not null then return jsonb_build_object('ok', false, 'error', 'used'); end if;
  select * into g from public.gyms where id = d.gym_id;
  update public.day_passes set cancelled_at = now() where id = d.id;
  perform public.points_insert(d.email, d.points, 'Gym day pass cancelled: ' || g.name, 'restore', now(), null, null, 'pass-back:' || d.id);
  return jsonb_build_object('ok', true, 'points', d.points);
end $$;

revoke all on function public.pass_options(text, text), public.pass_claim(text, text, uuid, text), public.pass_release(text, text, uuid), public.pass_lookup(text), public.pass_use(text), public.pass_unclaim(uuid), public.pass_cancel(uuid) from public, anon, authenticated;
grant execute on function public.pass_cancel(uuid) to authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.pass_options(text, text), public.pass_claim(text, text, uuid, text), public.pass_release(text, text, uuid), public.pass_lookup(text), public.pass_use(text), public.pass_unclaim(uuid) to service_role;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 29. Tidy names: a name typed all in lower case, or all in capitals, gets capital letters
-- ---------------------------------------------------------------------------
-- "nathanael anthony das" -> "Nathanael Anthony Das", "JOHN SMITH" -> "John Smith", "mary-jane o'neill" -> "Mary-Jane O'Neill", "mcdonald" -> "McDonald".
-- A name with both capitals and lower case in it is left exactly as typed ("McDonald", "de la Cruz", "John SMITH"): the person probably meant it.
-- Particles in a lazily typed name are capitalised too ("juan de la cruz" -> "Juan De La Cruz"), because "van" is also a Vietnamese name.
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

-- ---------------------------------------------------------------------------
-- 30. Paid course registrations (the referees course and exam)
-- ---------------------------------------------------------------------------
-- A calendar event (kind 'event') can take paid registrations through ONE private link: the page only opens with the event's secret key in the address,
-- so it is never listed anywhere public. Each person who registers fills in a form, is checked (18 or over on the day of the exam, a membership number,
-- a declaration of two years' British Powerlifting membership), and pays through Stripe. The entries team sees everyone in the editor and can refund.
create table if not exists public.course_settings (
  event_id uuid primary key references public.competitions (id) on delete cascade,
  open boolean not null default false,                                    -- registration is switched on
  price_pence integer not null default 5000 check (price_pence >= 100 and price_pence <= 100000),
  capacity integer check (capacity is null or capacity > 0),             -- places; empty = no limit
  whatsapp_url text not null default '' check (whatsapp_url = '' or whatsapp_url ~* '^https://'),   -- the course group, sent only once someone has paid
  note text not null default '' check (length(note) <= 1500),            -- anything else to tell people, in the emails and on the page
  link_key text not null default '',                                      -- the secret in the private link; empty until the link is made
  invited_count integer not null default 0, last_invited_at timestamptz,
  updated_at timestamptz not null default now()
);
create table if not exists public.course_registrations (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.competitions (id) on delete restrict,
  email text not null check (email = lower(email)),
  full_name text not null,
  bp_number text not null,
  date_of_birth date not null,
  age_on_day integer not null,                                            -- age on the day of the exam
  membership_declared boolean not null default false,                     -- they ticked "two years' unbroken membership"
  membership_checked boolean not null default false,                      -- the team has checked their British Powerlifting record
  status text not null default 'pending' check (status in ('pending', 'paid', 'refunded', 'failed', 'expired')),
  amount_pence integer not null check (amount_pence >= 0),
  stripe_session_id text unique, stripe_payment_intent text unique,
  stripe_fee_pence integer not null default 0, card_brand text not null default '', card_last4 text not null default '', receipt_url text not null default '',
  paid_at timestamptz,
  refunded_pence integer not null default 0, refunded_at timestamptz, refunded_by text not null default '', refund_reason text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists course_registrations_event on public.course_registrations (event_id, status);
create index if not exists course_registrations_email on public.course_registrations (event_id, email);
alter table public.course_settings enable row level security;
alter table public.course_registrations enable row level security;
drop policy if exists "entries manage" on public.course_settings;
create policy "entries manage" on public.course_settings for all to authenticated using (public.is_entries()) with check (public.is_entries());
drop policy if exists "entries read" on public.course_registrations;
create policy "entries read" on public.course_registrations for select to authenticated using (public.is_entries());
drop policy if exists "entries update" on public.course_registrations;
create policy "entries update" on public.course_registrations for update to authenticated using (public.is_entries()) with check (public.is_entries());
revoke all on public.course_settings, public.course_registrations from anon;
revoke all on public.course_registrations from authenticated;
revoke truncate, references, trigger on public.course_settings from authenticated;
grant select, insert, update, delete on public.course_settings to authenticated;           -- row security limits it to the entries team
grant select on public.course_registrations to authenticated;
grant update (membership_checked) on public.course_registrations to authenticated;         -- the only thing the team edits by hand: ticking that the membership has been checked
drop trigger if exists course_settings_audit on public.course_settings;
create trigger course_settings_audit after insert or update or delete on public.course_settings for each row execute function public.audit_row();

-- A new secret link for a course (the first one, or a replacement: the old link stops working at once). Returns the secret.
create or replace function public.course_link_new(p_event uuid) returns text
language plpgsql security definer set search_path = public
as $$
declare k text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
begin
  if not public.is_entries() then raise exception 'forbidden'; end if;
  if not exists (select 1 from public.competitions where id = p_event and kind = 'event') then raise exception 'invalid:event'; end if;
  insert into public.course_settings (event_id, link_key) values (p_event, k)
    on conflict (event_id) do update set link_key = k, updated_at = now();
  return k;
end $$;

-- What the private page shows. Only answers when the key matches: a wrong key looks exactly like a course that does not exist.
create or replace function public.course_info(p_slug text, p_key text) returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare c public.competitions%rowtype; s public.course_settings%rowtype; taken integer; today date := (now() at time zone 'Europe/London')::date;
begin
  select * into c from public.competitions where slug = coalesce(p_slug, '') and kind = 'event';
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  select * into s from public.course_settings where event_id = c.id;
  if not found or s.link_key = '' or s.link_key <> coalesce(p_key, '') then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  select count(*) into taken from public.course_registrations where event_id = c.id and (status = 'paid' or (status = 'pending' and created_at > now() - interval '30 minutes'));
  return jsonb_build_object('ok', true, 'name', c.name, 'start_date', c.start_date, 'end_date', c.end_date, 'start_time', c.start_time, 'end_time', c.end_time,
    'venue_name', c.venue_name, 'venue_address', c.venue_address, 'map_url', c.map_url, 'price_pence', s.price_pence, 'note', s.note,
    'open', s.open and c.start_date >= today, 'past', c.start_date < today, 'full', s.capacity is not null and taken >= s.capacity,
    'places_left', case when s.capacity is null then null else greatest(s.capacity - taken, 0) end);
end $$;

-- A registration is made (pending) once everything checks out; it is paid when Stripe says so. Errors come back as { ok: false, error }.
create or replace function public.course_register(p_slug text, p_key text, p jsonb) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare c public.competitions%rowtype; s public.course_settings%rowtype; taken integer; v_id uuid; v_age integer; v_dob date;
  today date := (now() at time zone 'Europe/London')::date;
  v_email text := lower(btrim(coalesce(p->>'email', ''))); v_name text := public.tidy_name(btrim(coalesce(p->>'full_name', '')));
  v_bp text := upper(regexp_replace(btrim(coalesce(p->>'bp_number', '')), '\s+', '', 'g'));
begin
  select * into c from public.competitions where slug = coalesce(p_slug, '') and kind = 'event';
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  select * into s from public.course_settings where event_id = c.id;
  if not found or s.link_key = '' or s.link_key <> coalesce(p_key, '') then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  if not s.open or c.start_date < today then return jsonb_build_object('ok', false, 'error', 'closed'); end if;
  if v_name = '' or length(v_name) > 120 then return jsonb_build_object('ok', false, 'error', 'invalid_name'); end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(v_email) > 254 then return jsonb_build_object('ok', false, 'error', 'invalid_email'); end if;
  if v_bp !~ '^[A-Z0-9/-]{3,20}$' then return jsonb_build_object('ok', false, 'error', 'invalid_bp_number'); end if;
  begin v_dob := (p->>'date_of_birth')::date; exception when others then v_dob := null; end;
  if v_dob is null or v_dob > today or v_dob < date '1900-01-01' then return jsonb_build_object('ok', false, 'error', 'invalid_dob'); end if;
  v_age := public.age_on(v_dob, c.start_date);
  if v_age < 18 then return jsonb_build_object('ok', false, 'error', 'under_18', 'eligible_from', (v_dob + interval '18 years')::date, 'exam_date', c.start_date); end if;
  if coalesce(p->>'membership_declared', '') <> 'true' then return jsonb_build_object('ok', false, 'error', 'membership_not_confirmed'); end if;
  if exists (select 1 from public.course_registrations where event_id = c.id and status = 'paid' and (email = v_email or upper(bp_number) = v_bp)) then
    return jsonb_build_object('ok', false, 'error', 'already_registered');
  end if;
  select count(*) into taken from public.course_registrations where event_id = c.id and (status = 'paid' or (status = 'pending' and created_at > now() - interval '30 minutes'));
  if s.capacity is not null and taken >= s.capacity then return jsonb_build_object('ok', false, 'error', 'full'); end if;
  update public.course_registrations set status = 'expired' where event_id = c.id and email = v_email and status = 'pending';       -- an earlier unfinished attempt
  insert into public.course_registrations (event_id, email, full_name, bp_number, date_of_birth, age_on_day, membership_declared, amount_pence)
    values (c.id, v_email, v_name, v_bp, v_dob, v_age, true, s.price_pence) returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id, 'amount_pence', s.price_pence, 'name', v_name, 'email', v_email, 'course', c.name, 'slug', c.slug);
end $$;

create or replace function public.course_attach_session(p_id uuid, p_session text) returns void
language sql security definer set search_path = public
as $$ update public.course_registrations set stripe_session_id = p_session where id = p_id and status = 'pending' $$;

-- Everything the emails need about one registration and its course.
create or replace function public.course_bundle(p_id uuid) returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'registration', jsonb_build_object('id', r.id, 'email', r.email, 'full_name', r.full_name, 'bp_number', r.bp_number, 'age_on_day', r.age_on_day, 'amount_pence', r.amount_pence,
      'receipt_url', r.receipt_url, 'paid_at', r.paid_at, 'refunded_pence', r.refunded_pence, 'status', r.status),
    'course', jsonb_build_object('id', c.id, 'name', c.name, 'slug', c.slug, 'start_date', c.start_date, 'end_date', c.end_date, 'start_time', c.start_time, 'end_time', c.end_time,
      'venue_name', c.venue_name, 'venue_address', c.venue_address, 'map_url', c.map_url, 'whatsapp_url', s.whatsapp_url, 'note', s.note, 'price_pence', s.price_pence))
  from public.course_registrations r join public.competitions c on c.id = r.event_id left join public.course_settings s on s.event_id = c.id where r.id = p_id
$$;

-- Stripe says it is paid. Safe to call again for the same session: the second time says "already".
create or replace function public.course_paid(p_session text, p_pi text, p_fee integer, p_brand text, p_last4 text, p_receipt text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare r public.course_registrations%rowtype;
begin
  select * into r from public.course_registrations where stripe_session_id = p_session for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'unknown'); end if;
  if r.status in ('paid', 'refunded') then return jsonb_build_object('ok', true, 'already', true); end if;
  update public.course_registrations set status = 'paid', paid_at = now(), stripe_payment_intent = nullif(p_pi, ''), stripe_fee_pence = coalesce(p_fee, 0),
    card_brand = coalesce(p_brand, ''), card_last4 = coalesce(p_last4, ''), receipt_url = coalesce(p_receipt, '') where id = r.id;
  return jsonb_build_object('ok', true, 'already', false) || public.course_bundle(r.id);
end $$;

create or replace function public.course_expired(p_session text) returns void
language sql security definer set search_path = public
as $$ update public.course_registrations set status = 'expired' where stripe_session_id = p_session and status = 'pending' $$;

-- Our own refund (from the editor): the money has been sent back, so record it. Returns the details for the email.
create or replace function public.course_mark_refunded(p_id uuid, p_pence integer, p_by text, p_reason text) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare r public.course_registrations%rowtype;
begin
  select * into r from public.course_registrations where id = p_id for update;
  if not found or r.status <> 'paid' then return jsonb_build_object('ok', false, 'error', 'not_paid'); end if;
  update public.course_registrations set status = 'refunded', refunded_pence = p_pence, refunded_at = now(), refunded_by = coalesce(p_by, ''), refund_reason = left(coalesce(p_reason, ''), 300) where id = r.id;
  return jsonb_build_object('ok', true) || public.course_bundle(r.id);
end $$;

-- Stripe says a payment was refunded (we did it, or someone did in the Stripe dashboard). "newly" is true only when this is news to us.
create or replace function public.course_refunded(p_pi text, p_total integer) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare r public.course_registrations%rowtype;
begin
  select * into r from public.course_registrations where stripe_payment_intent = p_pi for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'unknown'); end if;
  if r.status = 'refunded' then return jsonb_build_object('ok', true, 'newly', false); end if;
  if r.status <> 'paid' then return jsonb_build_object('ok', false, 'error', 'not_paid'); end if;
  if p_total >= r.amount_pence then
    update public.course_registrations set status = 'refunded', refunded_pence = p_total, refunded_at = now(), refunded_by = 'Stripe dashboard' where id = r.id;
    return jsonb_build_object('ok', true, 'newly', true) || public.course_bundle(r.id);
  end if;
  update public.course_registrations set refunded_pence = p_total where id = r.id;
  return jsonb_build_object('ok', true, 'newly', false, 'partial', true);
end $$;

create or replace function public.course_invited(p_event uuid, p_n integer) returns void
language sql security definer set search_path = public
as $$ update public.course_settings set invited_count = invited_count + greatest(p_n, 0), last_invited_at = now() where event_id = p_event $$;

revoke all on function public.course_link_new(uuid), public.course_info(text, text), public.course_register(text, text, jsonb), public.course_attach_session(uuid, text), public.course_bundle(uuid),
  public.course_paid(text, text, integer, text, text, text), public.course_expired(text), public.course_mark_refunded(uuid, integer, text, text), public.course_refunded(text, integer),
  public.course_invited(uuid, integer) from public, anon, authenticated;
grant execute on function public.course_link_new(uuid) to authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.course_info(text, text), public.course_register(text, text, jsonb), public.course_attach_session(uuid, text), public.course_bundle(uuid),
      public.course_paid(text, text, integer, text, text, text), public.course_expired(text), public.course_mark_refunded(uuid, integer, text, text), public.course_refunded(text, integer),
      public.course_invited(uuid, integer) to service_role;
  end if;
end $$;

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
