-- ============================================================
-- Freeze the issuer's identity onto the invoice, and require it
-- ============================================================
-- Same reasoning as freeze_client_on_finalise: a finalised invoice must
-- not change if the driver later edits their own billing identity
-- (moves, incorporates). The identity is copied in at the exact moment
-- the document becomes legal.
--
-- This migration also makes the issuer MANDATORY at finalisation: a
-- French invoice without the issuer's name, address and SIRET is not a
-- valid document. Until now nothing enforced that — an invoice could be
-- finalised with no issuer identity on file at all.
-- ============================================================

alter table invoices
  add column issuer_company_name  text,
  add column issuer_siret         text,
  add column issuer_vat_number    text,
  add column issuer_address_line  text,
  add column issuer_postal_code   text,
  add column issuer_city          text,
  add column issuer_email         text,
  add column issuer_phone         text;

comment on column invoices.issuer_company_name is
  'Issuer identity as it stood when the invoice was finalised. Never read invoice_issuers for a finalised invoice.';

-- NOT VALID: invoices finalised before this migration predate any
-- issuer identity, and nothing exists to backfill them with — inventing
-- a placeholder would mean writing fake data onto a legal document. The
-- constraint still applies to every future write; it is simply not
-- checked against the rows that already violate it.
alter table invoices
  add constraint invoices_issuer_snapshot_iff_finalised
  check (status = 'draft' or issuer_company_name is not null)
  not valid;

create or replace function finalise_invoice(
  p_invoice_id uuid,
  p_user_id    uuid
)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_owner_id           uuid;
  v_kind               invoice_kind;
  v_status             invoice_status;
  v_terms              smallint;
  v_year               smallint;
  v_next               integer;
  v_number             text;
  v_line_count         integer;
  v_total              numeric(12, 2);
  v_vat                numeric(12, 2);
  v_client_name         text;
  v_client_siret        text;
  v_client_vat_number   text;
  v_client_address_line text;
  v_client_postal_code  text;
  v_client_city         text;
  v_issuer_company_name text;
  v_issuer_siret        text;
  v_issuer_vat_number   text;
  v_issuer_address_line text;
  v_issuer_postal_code  text;
  v_issuer_city         text;
  v_issuer_email        text;
  v_issuer_phone        text;
begin
  select i.user_id, i.kind, i.status, i.vat_amount, c.payment_terms_days,
         c.name, c.siret, c.vat_number, c.address_line, c.postal_code, c.city
    into v_owner_id, v_kind, v_status, v_vat, v_terms,
         v_client_name, v_client_siret, v_client_vat_number,
         v_client_address_line, v_client_postal_code, v_client_city
  from invoices i
  join invoice_clients c on c.id = i.client_id
  where i.id = p_invoice_id
  for update of i;

  if v_owner_id is null then
    raise exception 'invoice not found' using errcode = 'no_data_found';
  end if;

  if v_owner_id <> p_user_id then
    raise exception 'invoice does not belong to this user'
      using errcode = 'insufficient_privilege';
  end if;

  if v_status = 'finalised' then
    raise exception 'invoice already finalised' using errcode = 'check_violation';
  end if;

  select count(*), coalesce(sum(line_total), 0)
    into v_line_count, v_total
  from invoice_lines
  where invoice_id = p_invoice_id;

  if v_line_count = 0 then
    raise exception 'cannot finalise an invoice without lines'
      using errcode = 'check_violation';
  end if;

  -- A French invoice without the issuer's identity is not a valid
  -- document. This is checked here, not only by the NOT NULL-style
  -- constraint below, so the caller gets a distinct, actionable error
  -- instead of a generic constraint violation.
  select company_name, siret, vat_number, address_line, postal_code, city, email, phone
    into v_issuer_company_name, v_issuer_siret, v_issuer_vat_number,
         v_issuer_address_line, v_issuer_postal_code, v_issuer_city,
         v_issuer_email, v_issuer_phone
  from invoice_issuers
  where user_id = v_owner_id;

  if v_issuer_company_name is null then
    raise exception 'issuer identity missing' using errcode = 'check_violation';
  end if;

  v_year := extract(year from current_date)::smallint;

  insert into invoice_sequences (user_id, kind, fiscal_year, last_value)
  values (v_owner_id, v_kind::text, v_year, 0)
  on conflict (user_id, kind, fiscal_year) do nothing;

  update invoice_sequences
     set last_value = last_value + 1
   where user_id = v_owner_id
     and kind = v_kind::text
     and fiscal_year = v_year
  returning last_value into v_next;

  v_number := case when v_kind = 'credit_note' then 'AV-' else 'F-' end
              || v_year::text || '-' || lpad(v_next::text, 4, '0');

  update invoices
     set status               = 'finalised',
         number               = v_number,
         fiscal_year          = v_year,
         issued_on            = current_date,
         due_on               = current_date + (v_terms || ' days')::interval,
         total_excl_vat       = v_total,
         total_incl_vat       = v_total + v_vat,
         finalised_at         = now(),
         client_name          = v_client_name,
         client_siret         = v_client_siret,
         client_vat_number    = v_client_vat_number,
         client_address_line  = v_client_address_line,
         client_postal_code   = v_client_postal_code,
         client_city          = v_client_city,
         issuer_company_name  = v_issuer_company_name,
         issuer_siret         = v_issuer_siret,
         issuer_vat_number    = v_issuer_vat_number,
         issuer_address_line  = v_issuer_address_line,
         issuer_postal_code   = v_issuer_postal_code,
         issuer_city          = v_issuer_city,
         issuer_email         = v_issuer_email,
         issuer_phone         = v_issuer_phone
   where id = p_invoice_id;

  return v_number;
end;
$$;

revoke all on function finalise_invoice(uuid, uuid) from public;
revoke all on function finalise_invoice(uuid, uuid) from authenticated;
revoke all on function finalise_invoice(uuid, uuid) from anon;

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
       or new.client_name is distinct from old.client_name
       or new.client_siret is distinct from old.client_siret
       or new.client_vat_number is distinct from old.client_vat_number
       or new.client_address_line is distinct from old.client_address_line
       or new.client_postal_code is distinct from old.client_postal_code
       or new.client_city is distinct from old.client_city
       or new.issuer_company_name is distinct from old.issuer_company_name
       or new.issuer_siret is distinct from old.issuer_siret
       or new.issuer_vat_number is distinct from old.issuer_vat_number
       or new.issuer_address_line is distinct from old.issuer_address_line
       or new.issuer_postal_code is distinct from old.issuer_postal_code
       or new.issuer_city is distinct from old.issuer_city
       or new.issuer_email is distinct from old.issuer_email
       or new.issuer_phone is distinct from old.issuer_phone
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
