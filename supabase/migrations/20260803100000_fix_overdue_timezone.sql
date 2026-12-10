-- ============================================================
-- Fix — "today" must be the user's day, not the server's
-- ============================================================
-- Motivation:
--   Two places decided whether an invoice was overdue, and they used
--   two different clocks:
--     - utils.ts        -> todayIso() in the Node process timezone
--     - invoice_summary -> current_date in the Postgres timezone (UTC)
--
--   Between 00:00 and 02:00 Paris time (UTC+2 in summer) UTC is still
--   on the previous day. An invoice due 2026-08-02 was then counted as
--   "pending" by the SQL aggregate while the list rendered it as
--   "overdue" — the header showed 0 € owed above a red "Retard 1 j"
--   badge on the same screen.
--
--   Worse, it only reproduced locally: Vercel and Supabase both run in
--   UTC, so the two clocks agreed in production. A bug nobody can
--   reproduce is a bug nobody fixes.
--
--   The business owns the timezone, not the machine: a French driver's
--   invoice is due on their calendar day. Both sides are now anchored
--   to Europe/Paris — see todayIso() in features/invoicing/utils.ts.
--
--   Note: `at time zone` handles DST automatically (UTC+1 in winter,
--   UTC+2 in summer). Never hardcode the offset.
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
  with today as (
    -- One clock, declared once, reused everywhere below.
    select (now() at time zone 'Europe/Paris')::date as d
  )
  select
    -- Pending: finalised, unpaid, not yet past due
    coalesce(sum(i.total_incl_vat * 100)
      filter (where i.status = 'finalised'
                and i.payment_status = 'unpaid'
                and (i.due_on is null or i.due_on >= t.d)), 0)::bigint,
    count(*) filter (where i.status = 'finalised'
                and i.payment_status = 'unpaid'
                and (i.due_on is null or i.due_on >= t.d))::integer,

    -- Overdue: derived, never stored — unpaid AND past its due date
    coalesce(sum(i.total_incl_vat * 100)
      filter (where i.status = 'finalised'
                and i.payment_status = 'unpaid'
                and i.due_on < t.d), 0)::bigint,
    count(*) filter (where i.status = 'finalised'
                and i.payment_status = 'unpaid'
                and i.due_on < t.d)::integer,

    -- Collected during the current calendar month, user's timezone
    coalesce(sum(i.total_incl_vat * 100)
      filter (where i.payment_status = 'paid'
                and i.paid_on >= date_trunc('month', t.d)), 0)::bigint,
    count(*) filter (where i.payment_status = 'paid'
                and i.paid_on >= date_trunc('month', t.d))::integer
  from invoices i
  cross join today t
  where i.user_id = p_user_id
    and i.kind = 'invoice';  -- credit notes are excluded from receivables
$$;

revoke all on function invoice_summary(uuid) from public;
revoke all on function invoice_summary(uuid) from authenticated;
revoke all on function invoice_summary(uuid) from anon;
