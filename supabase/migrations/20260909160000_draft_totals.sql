-- ============================================================
-- Fix — a draft must carry its running total
-- ============================================================
-- The schema comments describe the header totals as "recomputed from
-- lines while draft, then frozen", but nothing ever recomputed them:
-- create/update wrote the lines and left total_excl_vat and
-- total_incl_vat at 0. The invoice list reads total_incl_vat, so every
-- draft showed 0,00 € no matter what was typed.
--
-- vat_amount is read rather than assumed: under the franchise regime a
-- CHECK constraint pins it to 0, and no VAT rate is modelled yet for
-- the standard regime, so inventing one here would be worse than
-- carrying the stored value forward.
-- ============================================================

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
  v_total      numeric(12, 2);
  v_vat        numeric(12, 2);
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

  select coalesce(sum(line_total), 0) into v_total
    from invoice_lines where invoice_id = v_invoice_id;

  select vat_amount into v_vat from invoices where invoices.id = v_invoice_id;

  update invoices
     set total_excl_vat = v_total,
         total_incl_vat = v_total + v_vat
   where invoices.id = v_invoice_id;

  update invoice_clients
     set updated_at = now()
   where invoice_clients.id = p_client_id;

  return query select v_invoice_id, 'draft'::invoice_status;
end;
$$;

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
  v_total  numeric(12, 2);
  v_vat    numeric(12, 2);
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

  select coalesce(sum(line_total), 0) into v_total
    from invoice_lines where invoice_id = p_invoice_id;

  select vat_amount into v_vat from invoices where invoices.id = p_invoice_id;

  update invoices
     set client_id      = p_client_id,
         vat_regime     = p_vat_regime,
         billing_unit   = p_billing_unit,
         notes          = p_notes,
         total_excl_vat = v_total,
         total_incl_vat = v_total + v_vat
   where invoices.id = p_invoice_id;

  update invoice_clients
     set updated_at = now()
   where invoice_clients.id = p_client_id;

  return query select p_invoice_id, 'draft'::invoice_status;
end;
$$;

revoke all on function create_invoice_draft(uuid, uuid, vat_regime, billing_unit, text, jsonb) from public;
revoke all on function update_invoice_draft(uuid, uuid, uuid, vat_regime, billing_unit, text, jsonb) from public;
