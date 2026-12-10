-- ============================================================
-- Fix — finalise_invoice must not rely on auth.uid()
-- ============================================================
-- Motivation:
--   This project authenticates with Auth.js v5, not Supabase Auth,
--   and every server action goes through `createServiceClient()`
--   (service role key). In that context `auth.uid()` is always NULL,
--   so the previous version of `finalise_invoice()` rejected every
--   call with "not your invoice".
--
--   The caller identity therefore has to be passed explicitly. The
--   server action authenticates the session with Auth.js first, then
--   hands the user id down. The function still verifies that the
--   invoice belongs to that user — defense in depth, so a wrong id
--   can never finalise someone else's invoice.
--
--   Because the function now TRUSTS its caller for identity, it must
--   never be reachable by a browser: execute is granted to no role.
--   Only the service role (which bypasses grants) can call it.
-- ============================================================

drop function if exists finalise_invoice(uuid);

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
begin
  -- Read and lock the invoice row
  select i.user_id, i.kind, i.status, i.vat_amount, c.payment_terms_days
    into v_owner_id, v_kind, v_status, v_vat, v_terms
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

-- Reachable only through the service role key, never from a browser.
revoke all on function finalise_invoice(uuid, uuid) from public;
revoke all on function finalise_invoice(uuid, uuid) from authenticated;
revoke all on function finalise_invoice(uuid, uuid) from anon;
