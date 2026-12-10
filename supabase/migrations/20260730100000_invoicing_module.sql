-- ============================================================
-- F1 — Invoicing module (clients, invoices, lines, legal sequence)
-- ============================================================
-- Motivation:
--   Independent drivers with DIRECT clients (shops, pharmacies,
--   restaurants) must issue legal French invoices. Drivers working
--   for a platform receive autofacturation and are out of scope.
--
--   A French invoice is a LEGAL object, not a PDF. Three rules
--   drive this whole schema:
--
--   1. Numbering is sequential, continuous and gapless. The number
--      can never be computed client-side, and never from
--      `max(number) + 1` (two concurrent finalisations would read
--      the same max). A dedicated counter row is locked per user.
--
--   2. A finalised invoice is IMMUTABLE. Its content is frozen
--      forever; corrections go through a credit note (avoir), never
--      an UPDATE. Enforced here by a trigger, not by the UI.
--
--   3. Status has TWO orthogonal axes. `status` is the legal state
--      (draft -> finalised, one-way). `payment_status` is the only
--      mutable field after finalisation. "Overdue" is NOT stored —
--      it is derived from (unpaid + due_date passed), because a
--      computed value must never be settable by hand.
--
--   Money is `numeric(12, 2)`. Never float: 0.1 + 0.2 != 0.3 in
--   binary floating point, and accounting cannot tolerate drift.
-- ============================================================

-- ============================================================
-- CLIENTS
-- ============================================================
-- Mandatory: no legal invoice without an identified recipient.
-- Clients are SEARCHED, never listed in full (see the trigram
-- index below) — the server never returns more than 8 rows.
create table invoice_clients (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null references profiles(id) on delete cascade,
  name            text not null,
  siret           text,
  vat_number      text,
  address_line     text,
  postal_code     text,
  city            text,
  email           text,
  payment_terms_days  smallint not null default 30,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
--
  -- SIRET is exactly 14 digits when present (French company id)
  constraint invoice_clients_siret_format
    check (siret is null or siret ~ '^[0-9]{14}$'),
  -- Same SIRET cannot be registered twice by the same driver
  constraint invoice_clients_unique_siret_per_user
    unique (user_id, siret)
);

create index invoice_clients_user_id_idx on invoice_clients(user_id);

-- Trigram index powers the debounced "search as you type" combobox.
-- Without it, `name ilike '%pha%'` would scan the whole table.
create extension if not exists pg_trgm;
create index invoice_clients_name_trgm_idx
  on invoice_clients using gin (name gin_trgm_ops);

alter table invoice_clients enable row level security;

create trigger invoice_clients_updated_at
  before update on invoice_clients
  for each row execute function set_updated_at();

create policy "invoice_clients: owner read"
  on invoice_clients for select using (auth.uid() = user_id);

create policy "invoice_clients: owner insert"
  on invoice_clients for insert with check (auth.uid() = user_id);

create policy "invoice_clients: owner update"
  on invoice_clients for update using (auth.uid() = user_id);

create policy "invoice_clients: owner delete"
  on invoice_clients for delete using (auth.uid() = user_id);

-- ============================================================
-- LEGAL NUMBERING SEQUENCE
-- ============================================================
-- One counter row per (user, document kind, fiscal year).
-- Deliberately NOT a Postgres SEQUENCE: sequences are
-- non-transactional — a rolled-back transaction still consumes a
-- value, which would leave a GAP. Illegal here. A locked row
-- guarantees the value is only consumed if the invoice is really
-- created.
create table invoice_sequences (
  user_id       uuid not null references profiles(id) on delete cascade,
  kind          text not null,
  fiscal_year   smallint not null,
  last_value    integer not null default 0,

  primary key (user_id, kind, fiscal_year),
  constraint invoice_sequences_kind_valid
    check (kind in ('invoice', 'credit_note'))
);

alter table invoice_sequences enable row level security;

create policy "invoice_sequences: owner read"
  on invoice_sequences for select using (auth.uid() = user_id);

-- ============================================================
-- INVOICES
-- ============================================================
create type invoice_status as enum ('draft', 'finalised');
create type invoice_payment_status as enum ('unpaid', 'paid');
create type invoice_kind as enum ('invoice', 'credit_note');
create type vat_regime as enum ('franchise', 'standard');
create type billing_unit as enum ('tournee', 'parcel', 'hour');

create table invoices (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null references profiles(id) on delete cascade,
  client_id       uuid not null references invoice_clients(id) on delete restrict,

  kind            invoice_kind not null default 'invoice',
  status          invoice_status not null default 'draft',
  payment_status  invoice_payment_status not null default 'unpaid',
  vat_regime      vat_regime not null default 'franchise',
  billing_unit    billing_unit not null default 'tournee',

  -- NULL while draft; assigned atomically at finalisation
  number          text,
  fiscal_year     smallint,

  issued_on       date,
  due_on          date,
  paid_on         date,

  -- Recomputed from lines while draft, then frozen
  total_excl_vat  numeric(12, 2) not null default 0,
  vat_amount      numeric(12, 2) not null default 0,
  total_incl_vat  numeric(12, 2) not null default 0,

  -- A credit note always points at the invoice it corrects
  corrects_invoice_id  uuid references invoices(id) on delete restrict,

  notes           text,
  finalised_at    timestamptz,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),

  -- A number exists if and only if the invoice is finalised
  constraint invoices_number_iff_finalised check (
    (status = 'draft'     and number is null and finalised_at is null)
    or
    (status = 'finalised' and number is not null and finalised_at is not null
                          and issued_on is not null and due_on is not null)
  ),
  -- Payment can only be tracked on a finalised document
  constraint invoices_payment_requires_finalised check (
    status = 'finalised' or payment_status = 'unpaid'
  ),
  -- paid_on is set exactly when paid
  constraint invoices_paid_on_iff_paid check (
    (payment_status = 'paid' and paid_on is not null)
    or
    (payment_status = 'unpaid' and paid_on is null)
  ),
  -- Franchise regime (art. 293 B CGI) charges no VAT
  constraint invoices_franchise_has_no_vat check (
    vat_regime <> 'franchise' or vat_amount = 0
  ),
  -- Only a credit note may correct an invoice
  constraint invoices_correction_only_for_credit_note check (
    corrects_invoice_id is null or kind = 'credit_note'
  ),
  constraint invoices_due_after_issue check (
    due_on is null or issued_on is null or due_on >= issued_on
  ),
  -- The heart of the legal rule: no duplicate number, ever
  constraint invoices_unique_number_per_user unique (user_id, number)
);

create index invoices_user_id_idx on invoices(user_id);
create index invoices_client_id_idx on invoices(client_id);
create index invoices_status_idx on invoices(user_id, status);
-- Supports the "unpaid / overdue" tab and cursor pagination
create index invoices_due_on_idx on invoices(user_id, due_on)
  where status = 'finalised' and payment_status = 'unpaid';
create index invoices_created_at_idx on invoices(user_id, created_at desc, id desc);

alter table invoices enable row level security;

create trigger invoices_updated_at
  before update on invoices
  for each row execute function set_updated_at();

create policy "invoices: owner read"
  on invoices for select using (auth.uid() = user_id);

create policy "invoices: owner insert"
  on invoices for insert with check (auth.uid() = user_id);

create policy "invoices: owner update"
  on invoices for update using (auth.uid() = user_id);

-- Only a draft may be deleted. Finalised invoices are kept 10 years.
create policy "invoices: owner delete draft only"
  on invoices for delete using (auth.uid() = user_id and status = 'draft');

-- ============================================================
-- INVOICE LINES
-- ============================================================
-- An invoice covers several distinct services, hence several lines:
--   "Tournée camionnette  4 x 65,00 = 260,00"
--   "Supplément attente   2 x 30,00 =  60,00"
create table invoice_lines (
  id            uuid primary key default gen_random_uuid(),
  invoice_id    uuid not null references invoices(id) on delete cascade,
  order_index   smallint not null,
  description   text not null,
  quantity      numeric(10, 2) not null,
  unit_price    numeric(12, 2) not null,
  -- Stored, not computed on read: the frozen invoice must keep the
  -- exact amount that was issued, even if rounding rules change.
  line_total    numeric(12, 2) not null,
  created_at    timestamptz not null default now(),

  constraint invoice_lines_quantity_positive check (quantity > 0),
  constraint invoice_lines_unit_price_non_negative check (unit_price >= 0),
  constraint invoice_lines_unique_order unique (invoice_id, order_index)
);

create index invoice_lines_invoice_id_idx on invoice_lines(invoice_id);

alter table invoice_lines enable row level security;

-- Lines inherit access from their parent invoice (owner only)
create policy "invoice_lines: owner read"
  on invoice_lines for select using (
    exists (
      select 1 from invoices
      where invoices.id = invoice_lines.invoice_id
        and invoices.user_id = auth.uid()
    )
  );

create policy "invoice_lines: owner insert"
  on invoice_lines for insert with check (
    exists (
      select 1 from invoices
      where invoices.id = invoice_lines.invoice_id
        and invoices.user_id = auth.uid()
        and invoices.status = 'draft'
    )
  );

create policy "invoice_lines: owner update"
  on invoice_lines for update using (
    exists (
      select 1 from invoices
      where invoices.id = invoice_lines.invoice_id
        and invoices.user_id = auth.uid()
        and invoices.status = 'draft'
    )
  );

create policy "invoice_lines: owner delete"
  on invoice_lines for delete using (
    exists (
      select 1 from invoices
      where invoices.id = invoice_lines.invoice_id
        and invoices.user_id = auth.uid()
        and invoices.status = 'draft'
    )
  );

-- ============================================================
-- IMMUTABILITY GUARD
-- ============================================================
-- The UI disables editing, but the UI is not a security boundary.
-- Once finalised, only payment fields may ever change.
create or replace function guard_finalised_invoice()
returns trigger
language plpgsql
as $$
begin
  if old.status = 'finalised' then
    if new.status is distinct from old.status
       or new.kind is distinct from old.kind
       or new.client_id is distinct from old.client_id
       or new.number is distinct from old.number
       or new.fiscal_year is distinct from old.fiscal_year
       or new.issued_on is distinct from old.issued_on
       or new.due_on is distinct from old.due_on
       or new.vat_regime is distinct from old.vat_regime
       or new.billing_unit is distinct from old.billing_unit
       or new.total_excl_vat is distinct from old.total_excl_vat
       or new.vat_amount is distinct from old.vat_amount
       or new.total_incl_vat is distinct from old.total_incl_vat
       or new.corrects_invoice_id is distinct from old.corrects_invoice_id
       or new.finalised_at is distinct from old.finalised_at
    then
      raise exception
        'invoice % is finalised: only payment_status and paid_on may change (use a credit note to correct it)',
        old.number
      using errcode = 'check_violation';
    end if;
  end if;
  return new;
end;
$$;

create trigger invoices_immutable_when_finalised
  before update on invoices
  for each row execute function guard_finalised_invoice();

-- ============================================================
-- FINALISATION — the atomic number assignment
-- ============================================================
-- Runs as SECURITY DEFINER so it can touch invoice_sequences
-- (which has no write policy: only this function may increment it).
-- `for update` locks the counter row, so two concurrent
-- finalisations queue instead of colliding.
create or replace function finalise_invoice(p_invoice_id uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user_id      uuid;
  v_kind         invoice_kind;
  v_status       invoice_status;
  v_terms        smallint;
  v_year         smallint;
  v_next         integer;
  v_number       text;
  v_line_count   integer;
  v_total        numeric(12, 2);
  v_vat          numeric(12, 2);
begin
  -- Read and lock the invoice, scoped to the caller (defense in depth:
  -- SECURITY DEFINER bypasses RLS, so we check ownership ourselves)
  select i.user_id, i.kind, i.status, c.payment_terms_days
    into v_user_id, v_kind, v_status, v_terms
  from invoices i
  join invoice_clients c on c.id = i.client_id
  where i.id = p_invoice_id
  for update of i;

  if v_user_id is null then
    raise exception 'invoice not found' using errcode = 'no_data_found';
  end if;

  if v_user_id <> auth.uid() then
    raise exception 'not your invoice' using errcode = 'insufficient_privilege';
  end if;

  if v_status = 'finalised' then
    raise exception 'invoice already finalised' using errcode = 'check_violation';
  end if;

  -- An invoice with no lines has no legal meaning
  select count(*), coalesce(sum(line_total), 0)
    into v_line_count, v_total
  from invoice_lines
  where invoice_id = p_invoice_id;

  if v_line_count = 0 then
    raise exception 'cannot finalise an invoice without lines'
      using errcode = 'check_violation';
  end if;

  -- Read the VAT explicitly: referencing `vat_amount` inside the UPDATE
  -- below would silently mean "the old value", which is fragile to read.
  select vat_amount into v_vat from invoices where id = p_invoice_id;

  v_year := extract(year from current_date)::smallint;

  -- Consume the next number under a row lock
  insert into invoice_sequences (user_id, kind, fiscal_year, last_value)
  values (v_user_id, v_kind::text, v_year, 0)
  on conflict (user_id, kind, fiscal_year) do nothing;

  update invoice_sequences
     set last_value = last_value + 1
   where user_id = v_user_id
     and kind = v_kind::text
     and fiscal_year = v_year
  returning last_value into v_next;

  v_number := case when v_kind = 'credit_note' then 'AV-' else 'F-' end
              || v_year::text || '-' || lpad(v_next::text, 4, '0');

  update invoices
     set status         = 'finalised',
         number         = v_number,
         fiscal_year    = v_year,
         issued_on      = current_date,
         due_on         = current_date + (v_terms || ' days')::interval,
         total_excl_vat = v_total,
         total_incl_vat = v_total + v_vat,
         finalised_at   = now()
   where id = p_invoice_id;

  return v_number;
end;
$$;

revoke all on function finalise_invoice(uuid) from public;
grant execute on function finalise_invoice(uuid) to authenticated;
