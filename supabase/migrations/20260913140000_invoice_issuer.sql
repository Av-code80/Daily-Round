-- ============================================================
-- ISSUER — the driver's own billing identity
-- ============================================================
-- A French invoice is only valid if it says who issues it: legal name,
-- address and SIRET. None of that existed anywhere: `profiles` holds a
-- username and an avatar, and the `siret` column in the initial schema
-- belongs to `employers`, which powers employer reviews.
--
-- Deliberately NOT stored on `profiles`: that table carries a
-- "profiles: public read" policy, and an auto-entrepreneur usually
-- invoices from their home address. Putting a SIRET and a home address
-- behind a public-read policy would publish them.
--
-- user_id is the primary key, so one identity per driver is enforced by
-- the schema rather than by convention.
create table invoice_issuers (
  user_id       uuid primary key references profiles(id) on delete cascade,
  company_name  text not null,
  siret         text not null,
  vat_number    text,
  address_line  text not null,
  postal_code   text not null,
  city          text not null,
  email         text,
  phone         text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),

  constraint invoice_issuers_siret_format
    check (siret ~ '^[0-9]{14}$'),
  constraint invoice_issuers_vat_format
    check (vat_number is null or vat_number ~ '^FR[0-9]{11}$'),
  constraint invoice_issuers_postal_format
    check (postal_code ~ '^[0-9]{5}$')
);

alter table invoice_issuers enable row level security;

create trigger invoice_issuers_updated_at
  before update on invoice_issuers
  for each row execute function set_updated_at();

-- This project authenticates with Auth.js, so auth.uid() is NULL and
-- these policies never match: every access goes through the service
-- role, which bypasses RLS, and ownership is checked in the domain
-- layer. They are kept as defence in depth, and as the ready-made rules
-- should the app ever move to Supabase Auth — same convention as the
-- other invoicing tables.
create policy "invoice_issuers: owner read"
  on invoice_issuers for select using (auth.uid() = user_id);

create policy "invoice_issuers: owner insert"
  on invoice_issuers for insert with check (auth.uid() = user_id);

create policy "invoice_issuers: owner update"
  on invoice_issuers for update using (auth.uid() = user_id);
