-- ============================================================================
-- TEST FIXTURE ONLY — never apply to a real Supabase project.
--
-- Minimal stand-ins for objects that already exist in the live database but
-- are not created by this repository's migrations (Supabase roles and auth
-- helpers, gfa_ui identity spine, pre-existing gfa_residence tables, and the
-- RBAC helpers is_admin() / operates_residence() / my_participant_id()).
--
-- These are shaped from how the repo's migrations use them, NOT copied from
-- the live schema (the live project was paused when this was written). They
-- exist so supabase/tests/*.sql can run against a throwaway local Postgres.
-- Contains no real people: every row the tests create is synthetic.
-- ============================================================================

create extension if not exists pgcrypto;

-- Supabase API roles -------------------------------------------------------
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticator') then create role authenticator nologin; end if;
end $$;

-- auth helpers (same claim source Supabase uses) ------------------------------
create schema if not exists auth;
create or replace function auth.jwt() returns jsonb language sql stable as $$
  select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb
$$;
create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(auth.jwt() ->> 'sub', '')::uuid
$$;
grant usage on schema auth to anon, authenticated, service_role;

-- public RBAC (server-controlled role) ----------------------------------------
create table if not exists public.app_users (
  user_id uuid primary key,
  role    text not null check (role in ('admin','coach','participant'))
);
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.app_users where user_id = auth.uid() and role = 'admin')
$$;

-- gfa_ui identity spine -------------------------------------------------------
create schema if not exists gfa_ui;
create table if not exists gfa_ui.participant_profiles (
  id      uuid primary key default gen_random_uuid(),
  user_id uuid unique
);
create or replace function gfa_ui.my_participant_id() returns uuid
language sql stable security definer set search_path = gfa_ui, public as $$
  select id from gfa_ui.participant_profiles where user_id = auth.uid()
$$;
create table if not exists gfa_ui.check_in_records (
  id             uuid primary key default gen_random_uuid(),
  participant_id uuid references gfa_ui.participant_profiles(id),
  created_at     timestamptz not null default now()
);
alter table gfa_ui.check_in_records enable row level security;

-- pre-existing gfa_residence tables ------------------------------------------
create schema if not exists gfa_residence;
create table if not exists gfa_residence.providers (
  id uuid primary key default gen_random_uuid(),
  name text not null, entity_type text, contact_phone text, contact_email text, website text
);
create table if not exists gfa_residence.provider_members (
  provider_id uuid not null references gfa_residence.providers(id),
  user_id     uuid not null,
  role        text not null check (role in ('operator','house_manager','staff')),
  active      boolean not null default true,
  primary key (provider_id, user_id)
);
create table if not exists gfa_residence.residences (
  id uuid primary key default gen_random_uuid(),
  provider_id uuid references gfa_residence.providers(id),
  name text not null, operator_entity text, program_operator text, address text, city text, state text,
  population_served text, narr_level text,
  narr_cert_status text not null default 'pending' check (narr_cert_status in ('certified','pending','not_certified')),
  shared_room_fee numeric, private_room_fee numeric, accepts_mat boolean, accepts_supervision boolean,
  contact_phone text, warmline text, contact_email text,
  public_listed boolean not null default false, active boolean not null default true, notes text
);
create or replace function gfa_residence.operates_residence(p_residence uuid) returns boolean
language sql stable security definer set search_path = gfa_residence, public as $$
  select exists (
    select 1 from gfa_residence.residences r
    join gfa_residence.provider_members m on m.provider_id = r.provider_id
    where r.id = p_residence and m.user_id = auth.uid() and m.active
  )
$$;
create table if not exists gfa_residence.public_profiles (
  id uuid primary key default gen_random_uuid(),
  residence_id uuid references gfa_residence.residences(id)
);
create table if not exists gfa_residence.beds (
  id uuid primary key default gen_random_uuid(),
  residence_id uuid references gfa_residence.residences(id),
  label text, room_type text, status text, resident_id uuid references gfa_ui.participant_profiles(id)
);
create table if not exists gfa_residence.drug_tests (
  id uuid primary key default gen_random_uuid(),
  resident_id uuid references gfa_ui.participant_profiles(id),
  residence_id uuid references gfa_residence.residences(id),
  result text
);
create table if not exists gfa_residence.supervision_reports (
  id uuid primary key default gen_random_uuid(),
  resident_id uuid references gfa_ui.participant_profiles(id),
  residence_id uuid references gfa_residence.residences(id),
  referral_partner text,
  status text not null default 'draft'
);
create table if not exists gfa_residence.incidents (
  id uuid primary key default gen_random_uuid(),
  residence_id uuid references gfa_residence.residences(id)
);

do $$
declare t text;
begin
  foreach t in array array['providers','provider_members','residences','public_profiles','beds',
                           'drug_tests','supervision_reports','incidents'] loop
    execute format('alter table gfa_residence.%I enable row level security', t);
  end loop;
end $$;
