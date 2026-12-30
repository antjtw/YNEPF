-- Paid course registrations (the referees course and exam).
-- Run this once in the Supabase SQL editor. It is safe to run again. It is the same as section 30 of supabase/entry-system.sql,
-- so you do NOT need to run it if you re-run the all-in-one file. Needs the rest of the entry system to be there already.
-- Adds: course_settings (price, places, WhatsApp link, private link key), course_registrations (who registered and paid), and the functions
-- the course Edge Function and the Stripe webhook use. Visitors cannot read or change any of it directly.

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
