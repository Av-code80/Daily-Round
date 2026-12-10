-- ============================================================
-- Freeze the client's identity onto the invoice at finalisation
-- ============================================================
-- A finalised invoice is immutable, but until now it stored only
-- `client_id` and read the client's name and address through a live
-- join. Renaming a client therefore rewrote the content of invoices
-- that had already been issued and sent — the copy kept by the driver
-- stopped matching the copy held by the client.
--
-- The fix is to copy the client's identity INTO the invoice at the
-- exact moment it becomes a legal document. Drafts keep reading the
-- live join on purpose: while editing, a corrected client address must
-- still flow through, otherwise a typo would be frozen in.
--
-- `client_id` stays as the link for reporting and filtering. It is the
-- displayed identity that is frozen, not the relationship.
-- ============================================================

alter table invoices
  add column client_name         text,
  add column client_siret        text,
  add column client_vat_number   text,
  add column client_address_line text,
  add column client_postal_code  text,
  add column client_city         text;

comment on column invoices.client_name is
  'Client identity as it stood when the invoice was finalised. Never read invoice_clients for a finalised invoice.';

-- Backfill invoices finalised before this migration. Their values at
-- issue time are lost, so the current client row is the best available
-- approximation — and still better than a NULL the document cannot render.
update invoices i
   set client_name         = c.name,
       client_siret        = c.siret,
       client_vat_number   = c.vat_number,
       client_address_line = c.address_line,
       client_postal_code  = c.postal_code,
       client_city         = c.city
  from invoice_clients c
 where c.id = i.client_id
   and i.status = 'finalised';

-- Same shape as invoices_number_iff_finalised: the snapshot exists if
-- and only if the invoice is finalised. Only the name is required —
-- siret, VAT number and address are nullable on invoice_clients itself.
alter table invoices
  add constraint invoices_client_snapshot_iff_finalised
  check (status = 'draft' or client_name is not null);

-- ------------------------------------------------------------
-- FINALISATION — takes the snapshot in the same transaction
-- ------------------------------------------------------------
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
  v_owner_id     uuid;
  v_kind         invoice_kind;
  v_status       invoice_status;
  v_terms        smallint;
  v_year         smallint;
  v_next         integer;
  v_number       text;
  v_line_count   integer;
  v_total        numeric(12, 2);
  v_vat          numeric(12, 2);
  v_name         text;
  v_siret        text;
  v_vat_number   text;
  v_address_line text;
  v_postal_code  text;
  v_city         text;
begin
  -- Read and lock the invoice row, and capture the client identity in
  -- the same read: it must be the one in force at this instant.
  select i.user_id, i.kind, i.status, i.vat_amount, c.payment_terms_days,
         c.name, c.siret, c.vat_number, c.address_line, c.postal_code, c.city
    into v_owner_id, v_kind, v_status, v_vat, v_terms,
         v_name, v_siret, v_vat_number, v_address_line, v_postal_code, v_city
  from invoices i
  join invoice_clients c on c.id = i.client_id
  where i.id = p_invoice_id
  for update of i;

  if v_owner_id is null then
    raise exception 'invoice not found' using errcode = 'no_data_found';
  end if;

  -- The caller asserted the identity; we verify it against the row
  if v_owner_id <> p_user_id then
    raise exception 'invoice does not belong to this user'
      using errcode = 'insufficient_privilege';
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

  v_year := extract(year from current_date)::smallint;

  -- Consume the next number under a row lock: two concurrent
  -- finalisations queue instead of colliding, and a rollback never
  -- burns a value (which a Postgres SEQUENCE would).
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
     set status              = 'finalised',
         number              = v_number,
         fiscal_year         = v_year,
         issued_on           = current_date,
         due_on              = current_date + (v_terms || ' days')::interval,
         total_excl_vat      = v_total,
         total_incl_vat      = v_total + v_vat,
         finalised_at        = now(),
         client_name         = v_name,
         client_siret        = v_siret,
         client_vat_number   = v_vat_number,
         client_address_line = v_address_line,
         client_postal_code  = v_postal_code,
         client_city         = v_city
   where id = p_invoice_id;

  return v_number;
end;
$$;

revoke all on function finalise_invoice(uuid, uuid) from public;
revoke all on function finalise_invoice(uuid, uuid) from authenticated;
revoke all on function finalise_invoice(uuid, uuid) from anon;

-- ------------------------------------------------------------
-- IMMUTABILITY — the snapshot is part of the frozen document
-- ------------------------------------------------------------
-- Without this, the snapshot could be edited after the fact, which
-- would defeat the whole point of taking it.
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
