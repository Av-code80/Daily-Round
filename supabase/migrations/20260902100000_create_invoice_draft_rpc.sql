-- ============================================================
-- Atomic invoice-draft creation
-- ============================================================
-- createInvoiceDraft() used to insert `invoices` then `invoice_lines`
-- as two separate round trips: a crash between them left an orphan
-- draft with zero lines. This RPC does both inside one transaction.
--
-- It also bumps invoice_clients.updated_at, so "recently billed"
-- (the ordering used by listRecentClients) reflects actual billing
-- activity instead of only client-record edits.
create or replace function create_invoice_draft(
  p_client_id uuid,
  p_vat_regime vat_regime,
  p_billing_unit billing_unit,
  p_notes text,
  p_lines jsonb
)
returns table (id uuid, status invoice_status)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user_id     uuid := auth.uid();
  v_invoice_id  uuid;
begin
  -- Ownership check: SECURITY DEFINER bypasses RLS, so this replaces it.
  perform 1 from invoice_clients
   where invoice_clients.id = p_client_id
     and invoice_clients.user_id = v_user_id;

  if not found then
    raise exception 'client not found' using errcode = 'no_data_found';
  end if;

  insert into invoices (
    user_id, client_id, status, payment_status,
    vat_regime, billing_unit, notes
  )
  values (
    v_user_id, p_client_id, 'draft', 'unpaid',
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

revoke all on function create_invoice_draft(uuid, vat_regime, billing_unit, text, jsonb) from public;
grant execute on function create_invoice_draft(uuid, vat_regime, billing_unit, text, jsonb) to authenticated;
