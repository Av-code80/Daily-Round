-- ============================================================
-- Minimum billable quantity — a contract term, per client
-- ============================================================
-- Motivation:
--   Some clients agree a floor: below N parcels on a round, the round
--   is still billed as N. A driver who delivers 30 against a floor of
--   40 invoices 40. Automating it prevents silent under-billing, which
--   is real money lost every month.
--
--   The floor belongs to the CLIENT, not the invoice: it is a contract
--   clause, exactly like `payment_terms_days`. Putting it on the
--   invoice would force the driver to retype it every time and let two
--   invoices for the same client disagree.
--
--   The invoice LINE stores the BILLED quantity (40), never the
--   delivered one (30). An invoice is a legal statement of what is
--   charged: a line reading 30 with a total computed on 40 would be
--   unauditable. The delivered figure goes in the description, so the
--   document stays readable for an accountant or an inspector.
--
--   V1 limit, accepted knowingly: one floor per client, expressed as a
--   quantity. Contracts that set a floor per service, or a floor in
--   euros rather than in units, are out of scope until a real client
--   needs one.
-- ============================================================

alter table invoice_clients
  add column min_billable_quantity numeric(10, 2);

comment on column invoice_clients.min_billable_quantity is
  'Contractual floor: a line below this quantity is billed at this quantity. NULL = no floor.';

alter table invoice_clients
  add constraint invoice_clients_min_billable_positive
  check (min_billable_quantity is null or min_billable_quantity > 0);
