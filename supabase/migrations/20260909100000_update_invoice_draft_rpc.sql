-- ============================================================
-- Atomic invoice-draft update
-- ============================================================
-- Editing a draft rewrites the invoice header AND its whole set of
-- lines. Doing that as separate round trips would let a concurrent
-- finalisation slip between the status check and the write, and would
-- leave the invoice half-updated if one statement failed.
--
-- The status check therefore lives here, behind `for update`: the row
-- stays locked for the whole transaction, so `finalise_invoice()` on
-- the same invoice queues instead of racing.
--
-- Lines are REPLACED wholesale rather than diffed: the
-- unique (invoice_id, order_index) constraint would force a diff to
-- juggle collision-avoiding intermediate indexes for no real gain on
-- a handful of rows.
create or replace function update_invoice_draft(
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
  v_user_id uuid := auth.uid();
  v_status  invoice_status;
begin
  -- Ownership + existence, scoped to the caller: SECURITY DEFINER
  -- bypasses RLS, so this replaces it.
  select invoices.status into v_status
  from invoices
  where invoices.id = p_invoice_id
    and invoices.user_id = v_user_id
  for update;

  if not found then
    raise exception 'invoice not found' using errcode = 'no_data_found';
  end if;

  -- A finalised invoice is immutable: corrections go through a credit
  -- note. The `guard_finalised_invoice` trigger would refuse the UPDATE
  -- anyway; raising here gives the API a clean 409 instead of a 500.
  if v_status = 'finalised' then
    raise exception 'invoice already finalised' using errcode = 'check_violation';
  end if;

  -- The client can be reassigned while the invoice is a draft, so it
  -- must be re-checked against the caller on every update.
  perform 1 from invoice_clients
   where invoice_clients.id = p_client_id
     and invoice_clients.user_id = v_user_id;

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

  -- Same reason as create_invoice_draft: "recently billed" must track
  -- billing activity, not only edits to the client record itself.
  update invoice_clients
     set updated_at = now()
   where invoice_clients.id = p_client_id;

  return query select p_invoice_id, 'draft'::invoice_status;
end;
$$;

revoke all on function update_invoice_draft(uuid, uuid, vat_regime, billing_unit, text, jsonb) from public;
grant execute on function update_invoice_draft(uuid, uuid, vat_regime, billing_unit, text, jsonb) to authenticated;
