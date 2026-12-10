-- ============================================================
-- Operation category — mandatory mention from 1 September 2026
-- ============================================================
-- The e-invoicing reform requires every invoice to state whether it
-- covers a delivery of goods, a supply of services, or both. A missing
-- mention is fined per occurrence and, worse, gets the document
-- rejected by the directory — which blocks payment.
--
-- It is stored per invoice rather than derived at render time because a
-- finalised invoice is immutable: whatever is not captured now can
-- never be added to it afterwards, and the archive has to be kept for
-- ten years.
--
-- The default is 'services': this product bills delivery rounds, which
-- are a supply of services. Unlike the issuer identity, this is not an
-- invented value — it is the only category a delivery round can have,
-- so backfilling existing rows with it states a fact rather than a
-- guess. ADD COLUMN ... DEFAULT is metadata-only in modern Postgres, so
-- no row is rewritten and the immutability trigger never fires.
create type operation_category as enum ('goods', 'services', 'mixed');

alter table invoices
  add column operation_category operation_category not null default 'services';

comment on column invoices.operation_category is
  'Mandatory mention from 2026-09-01: goods, services, or both. Frozen with the rest of the document at finalisation.';

-- The mention is part of the frozen document, so it must be protected
-- like every other finalised field.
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
       or new.operation_category is distinct from old.operation_category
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
