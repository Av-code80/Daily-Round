-- ============================================================
-- Fix — the draft RPCs must not rely on auth.uid()
-- ============================================================
-- Same root cause as fix_finalise_invoice_auth: this project
-- authenticates with Auth.js v5, not Supabase Auth, and every server
-- call goes through `createServiceClient()` (service role key). In that
-- context `auth.uid()` is always NULL, so both functions rejected every
-- call with "client not found" / "invoice not found".
--
-- The caller identity is therefore passed explicitly. The route handler
-- authenticates the session with Auth.js first, then hands the user id
-- down. The functions still verify that the client and the invoice
-- belong to that user — defense in depth, so a wrong id can never
-- touch someone else's data.
--
-- Because the functions now TRUST their caller for identity, they must
-- never be reachable from a browser: execute is granted to no role.
-- Only the service role (which bypasses grants) can call them.
-- ============================================================

drop function if exists create_invoice_draft(uuid, vat_regime, billing_unit, text, jsonb);
drop function if exists update_invoice_draft(uuid, uuid, vat_regime, billing_unit, text, jsonb);

-- ------------------------------------------------------------
-- CREATE
-- ------------------------------------------------------------
create or replace function create_invoice_draft(
  p_user_id      uuid,
  p_client_id    uuid,
  p_vat_regime   vat_regime,
  p_billing_unit billing_unit,
  p_notes        text,
  p_lines        jsonb
)
returns table (id uuid, status invoice_status)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_invoice_id uuid;
begin
  perform 1 from invoice_clients
   where invoice_clients.id = p_client_id
     and invoice_clients.user_id = p_user_id;

  if not found then
    raise exception 'client not found' using errcode = 'no_data_found';
  end if;

  insert into invoices (
    user_id, client_id, status, payment_status,
    vat_regime, billing_unit, notes
  )
  values (
    p_user_id, p_client_id, 'draft', 'unpaid',
    p_vat_regime, p_billing_unit, p_notes
  )
  returning invoices.id into v_invoice_id;

  insert into invoice_lines (
    invoice_id, order_index, description, quantity, unit_price, line_total
  )
  select
    v_invoice_id,
    (line ->> 'order_index')::smallint,
    line ->> 'description',
    (line ->> 'quantity')::numeric,
    (line ->> 'unit_price')::numeric,
    (line ->> 'line_total')::numeric
  from jsonb_array_elements(p_lines) as line;

  update invoice_clients
     set updated_at = now()
   where invoice_clients.id = p_client_id;

  return query select v_invoice_id, 'draft'::invoice_status;
end;
$$;

-- ------------------------------------------------------------
-- UPDATE
-- ------------------------------------------------------------
create or replace function update_invoice_draft(
  p_user_id      uuid,
  p_invoice_id   uuid,
  p_client_id    uuid,
  p_vat_regime   vat_regime,
  p_billing_unit billing_unit,
  p_notes        text,
  p_lines        jsonb
)
returns table (id uuid, status invoice_status)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status invoice_status;
begin
  -- `for update` holds the row for the whole transaction, so a
  -- concurrent finalisation queues instead of racing this check.
  select invoices.status into v_status
  from invoices
  where invoices.id = p_invoice_id
    and invoices.user_id = p_user_id
  for update;

  if not found then
    raise exception 'invoice not found' using errcode = 'no_data_found';
  end if;

  if v_status = 'finalised' then
    raise exception 'invoice already finalised' using errcode = 'check_violation';
  end if;

  perform 1 from invoice_clients
   where invoice_clients.id = p_client_id
     and invoice_clients.user_id = p_user_id;

  if not found then
    raise exception 'client not found' using errcode = 'no_data_found';
  end if;

  update invoices
     set client_id    = p_client_id,
         vat_regime   = p_vat_regime,
         billing_unit = p_billing_unit,
         notes        = p_notes
   where invoices.id = p_invoice_id;

  delete from invoice_lines
   where invoice_lines.invoice_id = p_invoice_id;

  insert into invoice_lines (
    invoice_id, order_index, description, quantity, unit_price, line_total
  )
  select
    p_invoice_id,
    (line ->> 'order_index')::smallint,
    line ->> 'description',
    (line ->> 'quantity')::numeric,
    (line ->> 'unit_price')::numeric,
    (line ->> 'line_total')::numeric
  from jsonb_array_elements(p_lines) as line;

  update invoice_clients
     set updated_at = now()
   where invoice_clients.id = p_client_id;

  return query select p_invoice_id, 'draft'::invoice_status;
end;
$$;

revoke all on function create_invoice_draft(uuid, uuid, vat_regime, billing_unit, text, jsonb) from public;
revoke all on function update_invoice_draft(uuid, uuid, uuid, vat_regime, billing_unit, text, jsonb) from public;
