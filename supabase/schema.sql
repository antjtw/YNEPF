-- ============================================================================
-- YNEPF site schema. Run once in the Supabase SQL editor (safe to re-run).
--
-- Model:
--   * The public (anon) can READ published content and nothing else.
--   * Writing is limited to people on the `editors` allow-list (below), matched
--     by their VERIFIED email address. Two roles: `admin` (can also manage the
--     list) and `editor`.
--   * Anyone can create a login (email/password, Google, Apple), but a login
--     that is not on the list can change nothing. Removing someone from the list
--     takes their access away immediately. So leave "Allow new users to sign up"
--     ON in Supabase: the allow-list is the gate, not sign-up.
--   * The first admin is ynepfentries@gmail.com (added at the bottom of this file).
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Profiles: a display name for each editor (used as the post author)
-- ---------------------------------------------------------------------------
create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  display_name text not null default '',
  created_at timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, display_name)
  values (
    new.id,
    coalesce(nullif(new.raw_user_meta_data ->> 'display_name', ''),
             nullif((select e.display_name from public.editors e where e.email = lower(new.email)), ''),
             split_part(new.email, '@', 1))
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Back-fill profiles for anyone who already exists.
insert into public.profiles (id, display_name)
select id, split_part(email, '@', 1) from auth.users
on conflict (id) do nothing;

-- ---------------------------------------------------------------------------
-- Editors: the allow-list. Email is stored lower-case.
-- ---------------------------------------------------------------------------
create table if not exists public.editors (
  id uuid primary key default gen_random_uuid(),
  email text not null unique check (email = lower(email) and email like '%_@_%'),
  display_name text not null default '',
  role text not null default 'editor' check (role in ('admin', 'entries', 'editor', 'contributor')),
  added_by text not null default '',
  created_at timestamptz not null default now()
);
-- Older databases were created with only admin and editor; widen the list.
alter table public.editors drop constraint if exists editors_role_check;
alter table public.editors add constraint editors_role_check
  check (role in ('admin', 'entries', 'editor', 'contributor'));

-- The caller's role, or null if they are not allowed in. Requires a CONFIRMED
-- email on the login, so nobody can sign up with someone else's address.
create or replace function public.my_role()
returns text
language sql
stable
security definer
set search_path = public, auth
as $$
  select e.role
  from public.editors e
  join auth.users u on lower(u.email) = e.email
  where u.id = auth.uid() and u.email_confirmed_at is not null
  limit 1
$$;

create or replace function public.is_editor() returns boolean
language sql stable security definer set search_path = public, auth
as $$ select coalesce(public.my_role() in ('admin', 'editor'), false) $$;

-- Roles: admin (everything), entries (entries desk), editor (site content),
-- contributor (news posts only). is_editor() means "manages site content".
create or replace function public.is_entries() returns boolean
language sql stable security definer set search_path = public, auth
as $$ select coalesce(public.my_role() in ('admin', 'entries'), false) $$;

create or replace function public.can_post() returns boolean
language sql stable security definer set search_path = public, auth
as $$ select coalesce(public.my_role() in ('admin', 'editor', 'contributor'), false) $$;

grant execute on function public.is_entries(), public.can_post() to anon, authenticated;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public, auth
as $$ select coalesce(public.my_role() = 'admin', false) $$;

-- There must always be at least one admin.
create or replace function public.protect_last_admin()
returns trigger
language plpgsql
as $$
begin
  if old.role = 'admin' and (tg_op = 'DELETE' or new.role <> 'admin') then
    if not exists (select 1 from public.editors where role = 'admin' and id <> old.id) then
      raise exception 'There must always be at least one admin.';
    end if;
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end;
$$;

drop trigger if exists editors_protect_last_admin on public.editors;
create trigger editors_protect_last_admin
  before update or delete on public.editors
  for each row execute function public.protect_last_admin();

-- ---------------------------------------------------------------------------
-- Organisation (the committee page): sections of people
-- ---------------------------------------------------------------------------
create table if not exists public.org_sections (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  description text not null default '',
  sort_order integer not null default 0
);

create table if not exists public.people (
  id uuid primary key default gen_random_uuid(),
  section_id uuid not null references public.org_sections (id) on delete cascade,
  name text not null,
  role text not null default '',
  instagram text not null default '',   -- handle only, no @ and no URL
  blurb text not null default '',
  sort_order integer not null default 0
);
create index if not exists people_section_idx on public.people (section_id, sort_order);
-- A vacant role is shown as a card with no name and an "Express interest" button. time_commitment is a line about what the role involves in time, put in the email people send.
alter table public.people add column if not exists vacant boolean not null default false;
alter table public.people add column if not exists time_commitment text not null default '';

-- ---------------------------------------------------------------------------
-- FAQs: categories of questions
-- ---------------------------------------------------------------------------
create table if not exists public.faq_categories (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  sort_order integer not null default 0
);

create table if not exists public.faqs (
  id uuid primary key default gen_random_uuid(),
  category_id uuid not null references public.faq_categories (id) on delete cascade,
  question text not null,
  answer_md text not null default '',
  sort_order integer not null default 0
);
create index if not exists faqs_category_idx on public.faqs (category_id, sort_order);

-- ---------------------------------------------------------------------------
-- Footer: groups of links. A group can be a column of links, the links in the
-- bottom row (privacy policy and so on), or the social links under the logo.
-- Edited under Footer in the site editor.
-- ---------------------------------------------------------------------------
create table if not exists public.footer_groups (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  placement text not null default 'column' check (placement in ('column', 'bottom', 'social')),
  sort_order integer not null default 0
);

create table if not exists public.footer_links (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null references public.footer_groups (id) on delete cascade,
  label text not null,
  url text not null,
  sort_order integer not null default 0
);
create index if not exists footer_links_group_idx on public.footer_links (group_id, sort_order);

-- ---------------------------------------------------------------------------
-- Records: each row points at one published Google Sheet (e.g. "Men's classic").
-- The page fetches the sheet's CSV in the visitor's browser, so changing the
-- link here repoints the page with no deploy.
-- ---------------------------------------------------------------------------
create table if not exists public.record_sources (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  url text not null default '',
  sort_order integer not null default 0
);

-- ---------------------------------------------------------------------------
-- Site settings: a few single values editors can change (one row per setting).
-- Anyone can read them, so NEVER store anything secret here.
--   records_submit_url   where the "Submit a record" button on the Records page goes
--                        (blank hides the button)
-- ---------------------------------------------------------------------------
create table if not exists public.site_settings (
  key text primary key,
  value text not null default '',
  updated_at timestamptz not null default now()
);
insert into public.site_settings (key, value) values
  ('records_submit_url', 'https://docs.google.com/forms/d/e/1FAIpQLScXK1vfOAfL0xJLbhIyLrcrOh2i4tu7sm2LW8xNrDRR2yyoug/viewform')
on conflict (key) do nothing;

-- The home page. The editor's Home tab stores each block's wording as JSON in site_settings
-- (keys home.hero, home.events, home.resources, home.cards, home.news, home.cta; a missing key
-- means "use the standard wording"). The hero photos are rows here; the home page picks one at
-- random on every visit.
create table if not exists public.hero_images (
  id uuid primary key default gen_random_uuid(),
  url text not null,                       -- the picture (about 1000px wide)
  small_url text not null default '',      -- a smaller copy (about 640px) for phones
  alt text not null,                       -- what the picture shows, for screen readers
  active boolean not null default true,    -- untick to take it out of the rotation without deleting it
  sort_order integer not null default 0,
  created_at timestamptz not null default now()
);
-- The two photos that ship with the site, added once (only while the table is empty).
insert into public.hero_images (url, small_url, alt, sort_order)
select v.url, v.small_url, v.alt, v.sort_order
from (values
  ('assets/img/hero.webp', 'assets/img/hero-640.webp', 'A lifter benching at a YNEPF competition, with spotters either side of the bar', 10),
  ('assets/img/hero-deadlift.webp', 'assets/img/hero-deadlift-640.webp', 'A lifter pulling a deadlift in a maroon kit, with a spotter standing behind the bar', 20)
) as v(url, small_url, alt, sort_order)
where not exists (select 1 from public.hero_images);

-- ---------------------------------------------------------------------------
-- Contact form: messages are emailed (see supabase/functions/send-contact), not
-- stored. Earlier versions kept them in a table; remove it and its rules.
-- ---------------------------------------------------------------------------
drop table if exists public.contact_messages cascade;
drop function if exists public.contact_rate_limit();

-- ---------------------------------------------------------------------------
-- News posts
-- ---------------------------------------------------------------------------
create table if not exists public.posts (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  slug text not null unique,
  body_md text not null default '',
  post_date timestamptz not null default now(),
  author_id uuid references auth.users (id) on delete set null,
  author_name text not null default '',
  published boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists posts_date_idx on public.posts (post_date desc);
-- Files attached to a post (PDFs): a list of { name, url, size }. At most 10. The files themselves live in the news-files bucket below.
alter table public.posts add column if not exists attachments jsonb not null default '[]'::jsonb;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'posts_attachments_ok') then
    alter table public.posts add constraint posts_attachments_ok check (jsonb_typeof(attachments) = 'array' and jsonb_array_length(attachments) <= 10);
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- Competitions
--   Dates are plain dates. Entry open/close are instants (timestamptz); the
--   admin screen enters them as UK time (GMT/BST) and converts.
-- ---------------------------------------------------------------------------
create table if not exists public.competitions (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  description text not null default '',       -- light markdown
  label text not null default '',             -- optional tag, e.g. "Sponsor TBD"
  start_date date not null,
  end_date date,                               -- null = single day
  venue_name text not null default '',
  venue_address text not null default '',      -- optional, sharpens the Maps link
  map_url text not null default '',            -- optional override of the Maps link
  capacity integer,
  entry_url text not null default '',
  entry_opens timestamptz,
  entry_closes timestamptz,
  entries_full boolean not null default false,  -- full before entry closes: shows the waiting list instead
  waitlist_url text not null default '',       -- Google Form for the waiting list
  lifting_order_url text not null default '',  -- published Google Sheet (CSV) of the lifting order
  openipf_url text not null default '',        -- link to the results page on OpenIPF
  slug text not null default '',               -- web address, e.g. 2027-yne-march-open (made for you if blank)
  published boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
-- Upgrades for databases created by an earlier version of this file.
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'competitions' and column_name = 'entry_manually_closed') then
    alter table public.competitions rename column entry_manually_closed to entries_full;
  end if;
end $$;
alter table public.competitions add column if not exists entries_full boolean not null default false;
alter table public.competitions add column if not exists waitlist_url text not null default '';
alter table public.competitions add column if not exists lifting_order_url text not null default '';
alter table public.competitions add column if not exists openipf_url text not null default '';
alter table public.competitions add column if not exists slug text not null default '';
-- Other calendar events (AGM, EGM, referee courses...) share this table. They
-- have no entry window, waiting list, lifting order or results link.
alter table public.competitions add column if not exists kind text not null default 'competition';
alter table public.competitions add column if not exists start_time time;   -- optional, UK clock time
alter table public.competitions add column if not exists end_time time;     -- optional, same day as the first day
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'competitions_kind_check') then
    alter table public.competitions add constraint competitions_kind_check check (kind in ('competition', 'event'));
  end if;
end $$;

-- A blank slug becomes "<year>-<name>", made unique with -2, -3... if needed.
create or replace function public.competition_slug()
returns trigger
language plpgsql
as $$
declare
  base text;
  candidate text;
  n integer := 1;
begin
  if coalesce(new.slug, '') <> '' then
    return new;
  end if;
  base := trim(both '-' from regexp_replace(lower(extract(year from new.start_date)::text || ' ' || new.name), '[^a-z0-9]+', '-', 'g'));
  if base = '' then base := 'competition'; end if;
  candidate := base;
  while exists (select 1 from public.competitions where slug = candidate and id <> new.id) loop
    n := n + 1;
    candidate := base || '-' || n;
  end loop;
  new.slug := candidate;
  return new;
end;
$$;

drop trigger if exists competitions_slug on public.competitions;
create trigger competitions_slug before insert or update on public.competitions
  for each row execute function public.competition_slug();

-- Give existing competitions an address (one at a time so each is unique).
do $$
declare r record;
begin
  for r in select id from public.competitions where slug = '' order by start_date, created_at loop
    update public.competitions set slug = '' where id = r.id;
  end loop;
end $$;
create unique index if not exists competitions_slug_key on public.competitions (slug);

create index if not exists competitions_start_idx on public.competitions (start_date);

create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists posts_touch on public.posts;
create trigger posts_touch before update on public.posts
  for each row execute function public.touch_updated_at();

drop trigger if exists competitions_touch on public.competitions;
create trigger competitions_touch before update on public.competitions
  for each row execute function public.touch_updated_at();

-- ---------------------------------------------------------------------------
-- Public view of competitions.
--   The entry link is only returned while entry is genuinely open, so the
--   link "goes live" at the entry-open time and disappears at the close time
--   (or when closed by hand), enforced by the database, not just the page.
--   This view deliberately runs with its owner's rights so anon can use it
--   without having any access to the underlying table.
-- ---------------------------------------------------------------------------
-- How entries are taken: 'external' (the entry link) or 'yne' (the entry form on this website).
alter table public.competitions add column if not exists entry_method text not null default 'external'
  check (entry_method in ('yne', 'external'));
alter table public.competitions add column if not exists entries_closed_manually boolean not null default false;

drop view if exists public.competitions_public;
create view public.competitions_public as
select
  id, name, description, label, kind, start_date, end_date, start_time, end_time,
  venue_name, venue_address, map_url, capacity,
  entry_opens, entry_closes, entries_full,
  -- The way in: our own entry form for online entry, otherwise the entry link. Only while entry is open.
  case
    when not entries_full
     and not entries_closed_manually
     and (entry_opens is null or entry_opens <= now())
     and (entry_closes is null or entry_closes > now())
    then case when entry_method = 'yne' and slug <> '' then '/enter?c=' || slug
              when entry_method = 'external' then entry_url
              else '' end
    else ''
  end as entry_url,
  entry_method,
  -- The waiting list only appears once the competition is marked full.
  case when entries_full then waitlist_url else '' end as waitlist_url,
  lifting_order_url,
  openipf_url,
  slug
from public.competitions
where published;

-- ---------------------------------------------------------------------------
-- Row level security
-- ---------------------------------------------------------------------------
alter table public.profiles        enable row level security;
alter table public.editors         enable row level security;
alter table public.org_sections    enable row level security;
alter table public.people          enable row level security;
alter table public.faq_categories  enable row level security;
alter table public.faqs            enable row level security;
alter table public.record_sources  enable row level security;
alter table public.site_settings    enable row level security;
alter table public.hero_images      enable row level security;
alter table public.footer_groups   enable row level security;
alter table public.footer_links    enable row level security;
alter table public.posts           enable row level security;
alter table public.competitions    enable row level security;

-- Profiles: editors can see everyone's name, and edit only their own.
drop policy if exists "profiles read" on public.profiles;
create policy "profiles read" on public.profiles
  for select to authenticated using (id = auth.uid() or public.is_editor());
drop policy if exists "profiles update own" on public.profiles;
create policy "profiles update own" on public.profiles
  for update to authenticated using (id = auth.uid() and public.is_editor()) with check (id = auth.uid());

-- The allow-list: only admins can see or change it.
drop policy if exists "admins manage editors" on public.editors;
create policy "admins manage editors" on public.editors
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Public read + editor write for the simple content tables.
do $$
declare t text;
begin
  foreach t in array array['org_sections','people','faq_categories','faqs','record_sources','footer_groups','footer_links','site_settings','hero_images'] loop
    execute format('drop policy if exists "public read" on public.%I', t);
    execute format('create policy "public read" on public.%I for select to anon, authenticated using (true)', t);
    execute format('drop policy if exists "editors write" on public.%I', t);
    execute format('create policy "editors write" on public.%I for all to authenticated using (public.is_editor()) with check (public.is_editor())', t);
  end loop;
end $$;

-- Posts: the public sees published posts whose date has arrived. Editors see all.
drop policy if exists "public read" on public.posts;
create policy "public read" on public.posts
  for select to anon, authenticated using (published and post_date <= now());
drop policy if exists "editors all" on public.posts;
drop policy if exists "posters all" on public.posts;
create policy "posters all" on public.posts
  for all to authenticated using (public.can_post()) with check (public.can_post());

-- Competitions: the public reads only through competitions_public. Editors use the table.
drop policy if exists "editors all" on public.competitions;
create policy "editors all" on public.competitions
  for all to authenticated using (public.is_editor()) with check (public.is_editor());

-- ---------------------------------------------------------------------------
-- News images: a public Storage bucket. Anyone can view a picture; only editors
-- can add, replace or remove them. The editor shrinks every picture in the browser
-- before upload (WebP or JPEG, about 200 KB), and the bucket refuses anything else
-- or anything over 2 MB. Skipped quietly on a database with no Storage.
-- ---------------------------------------------------------------------------
do $$
begin
  if to_regclass('storage.buckets') is null or to_regclass('storage.objects') is null then return; end if;
  begin
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('news-images', 'news-images', true, 2097152, array['image/webp', 'image/jpeg'])
    on conflict (id) do update set public = true, file_size_limit = 2097152, allowed_mime_types = array['image/webp', 'image/jpeg'];
  exception when undefined_column then      -- an older Storage without size and type limits
    insert into storage.buckets (id, name, public) values ('news-images', 'news-images', true)
    on conflict (id) do update set public = true;
  end;
  drop policy if exists "news images public read" on storage.objects;
  create policy "news images public read" on storage.objects
    for select to anon, authenticated using (bucket_id = 'news-images');
  drop policy if exists "news images editors add" on storage.objects;
  create policy "news images editors add" on storage.objects
    for insert to authenticated with check (bucket_id = 'news-images' and public.is_editor());
  drop policy if exists "news images editors change" on storage.objects;
  create policy "news images editors change" on storage.objects
    for update to authenticated using (bucket_id = 'news-images' and public.is_editor())
    with check (bucket_id = 'news-images' and public.is_editor());
  drop policy if exists "news images editors remove" on storage.objects;
  create policy "news images editors remove" on storage.objects
    for delete to authenticated using (bucket_id = 'news-images' and public.is_editor());
end $$;

-- News attachments: PDFs, in a third bucket, news-files. Public to read, only editors can add, replace or remove, and the bucket refuses anything
-- that is not a PDF or is over 10 MB. Skipped quietly on a database with no Storage.
do $$
begin
  if to_regclass('storage.buckets') is null or to_regclass('storage.objects') is null then return; end if;
  begin
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('news-files', 'news-files', true, 10485760, array['application/pdf'])
    on conflict (id) do update set public = true, file_size_limit = 10485760, allowed_mime_types = array['application/pdf'];
  exception when undefined_column then
    insert into storage.buckets (id, name, public) values ('news-files', 'news-files', true)
    on conflict (id) do update set public = true;
  end;
  drop policy if exists "news files public read" on storage.objects;
  create policy "news files public read" on storage.objects
    for select to anon, authenticated using (bucket_id = 'news-files');
  drop policy if exists "news files editors add" on storage.objects;
  create policy "news files editors add" on storage.objects
    for insert to authenticated with check (bucket_id = 'news-files' and public.is_editor());
  drop policy if exists "news files editors change" on storage.objects;
  create policy "news files editors change" on storage.objects
    for update to authenticated using (bucket_id = 'news-files' and public.is_editor())
    with check (bucket_id = 'news-files' and public.is_editor());
  drop policy if exists "news files editors remove" on storage.objects;
  create policy "news files editors remove" on storage.objects
    for delete to authenticated using (bucket_id = 'news-files' and public.is_editor());
end $$;

-- Home page photos: the same arrangement in a second bucket, site-images (hero photos are
-- stored at two sizes, and are limited to WebP or JPEG up to 2 MB each).
do $$
begin
  if to_regclass('storage.buckets') is null or to_regclass('storage.objects') is null then return; end if;
  begin
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('site-images', 'site-images', true, 2097152, array['image/webp', 'image/jpeg'])
    on conflict (id) do update set public = true, file_size_limit = 2097152, allowed_mime_types = array['image/webp', 'image/jpeg'];
  exception when undefined_column then
    insert into storage.buckets (id, name, public) values ('site-images', 'site-images', true)
    on conflict (id) do update set public = true;
  end;
  drop policy if exists "site images public read" on storage.objects;
  create policy "site images public read" on storage.objects
    for select to anon, authenticated using (bucket_id = 'site-images');
  drop policy if exists "site images editors add" on storage.objects;
  create policy "site images editors add" on storage.objects
    for insert to authenticated with check (bucket_id = 'site-images' and public.is_editor());
  drop policy if exists "site images editors change" on storage.objects;
  create policy "site images editors change" on storage.objects
    for update to authenticated using (bucket_id = 'site-images' and public.is_editor())
    with check (bucket_id = 'site-images' and public.is_editor());
  drop policy if exists "site images editors remove" on storage.objects;
  create policy "site images editors remove" on storage.objects
    for delete to authenticated using (bucket_id = 'site-images' and public.is_editor());
end $$;

-- ---------------------------------------------------------------------------
-- Grants
-- ---------------------------------------------------------------------------
grant usage on schema public to anon, authenticated;

grant select on public.org_sections, public.people, public.faq_categories,
                public.faqs, public.posts, public.competitions_public, public.record_sources,
                public.footer_groups, public.footer_links, public.site_settings, public.hero_images
  to anon;

grant select, insert, update, delete on
  public.org_sections, public.people, public.faq_categories, public.faqs,
  public.posts, public.competitions, public.record_sources, public.editors,
  public.footer_groups, public.footer_links, public.site_settings, public.hero_images
  to authenticated;

grant select on public.competitions_public to authenticated;
grant select, update on public.profiles to authenticated;

grant execute on function public.my_role(), public.is_editor(), public.is_admin() to anon, authenticated;

-- ---------------------------------------------------------------------------
-- First admin. Sign in as this address (Google, or create a password) to get in.
-- ---------------------------------------------------------------------------
insert into public.editors (email, display_name, role, added_by)
values ('ynepfentries@gmail.com', 'YNEPF Entries', 'admin', 'setup')
on conflict (email) do nothing;
