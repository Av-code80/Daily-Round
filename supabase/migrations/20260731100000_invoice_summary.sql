-- ============================================================
-- Invoice summary — aggregates computed in SQL, never in JS
-- ============================================================
-- Motivation:
--   The list view is paginated (25 rows). Deriving "total overdue"
--   from those 25 rows silently produces a wrong number as soon as a
--   driver has more invoices than one page. An aggregate must be
--   computed over the whole set.
--
--   Doing it in SQL also keeps the arithmetic in `numeric`, which is
--   exact — summing the float64 values PostgREST returns would drift.
--
--   Amounts are returned in CENTS (bigint) so the client never has to
--   touch a decimal float. See features/invoicing/utils.ts.
-- ============================================================

create or replace function invoice_summary(p_user_id uuid)
returns table (
  pending_cents    bigint,
  pending_count    integer,
  overdue_cents    bigint,
  overdue_count    integer,
  collected_cents  bigint,
  collected_count  integer
)
language sql
stable
security definer
set search_path = public
as $$
  select
    -- Pending: finalised, unpaid, not yet past due
    coalesce(sum(total_incl_vat * 100)
      filter (where status = 'finalised'
                and payment_status = 'unpaid'
                and (due_on is null or due_on >= current_date)), 0)::bigint,
    count(*) filter (where status = 'finalised'
                and payment_status = 'unpaid'
                and (due_on is null or due_on >= current_date))::integer,

    -- Overdue: derived, never stored — unpaid AND past its due date
    coalesce(sum(total_incl_vat * 100)
      filter (where status = 'finalised'
                and payment_status = 'unpaid'
                and due_on < current_date), 0)::bigint,
    count(*) filter (where status = 'finalised'
                and payment_status = 'unpaid'
                and due_on < current_date)::integer,

    -- Collected this calendar month
    coalesce(sum(total_incl_vat * 100)
      filter (where payment_status = 'paid'
                and paid_on >= date_trunc('month', current_date)), 0)::bigint,
    count(*) filter (where payment_status = 'paid'
                and paid_on >= date_trunc('month', current_date))::integer
  from invoices
  where user_id = p_user_id
    and kind = 'invoice';  -- credit notes are excluded from receivables
$$;

-- Called only through the service role key (Auth.js, not Supabase Auth),
-- exactly like finalise_invoice.
revoke all on function invoice_summary(uuid) from public;
revoke all on function invoice_summary(uuid) from authenticated;
revoke all on function invoice_summary(uuid) from anon;
