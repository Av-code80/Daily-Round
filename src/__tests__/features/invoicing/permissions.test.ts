import { describe, it, expect } from 'vitest'
import {
  canEdit,
  canDelete,
  canChangePayment,
  canFinalise,
} from '@/features/invoicing/utils'

// These helpers mirror database triggers (guard_finalised_invoice, the
// delete-draft RLS policy, invoices_payment_requires_finalised): the UI
// asks them BEFORE acting so it can announce the constraint instead of
// letting the server refuse. A silent drift here is a button that
// should work and no longer does — or the opposite.

describe('canEdit', () => {
  it('allows editing only while draft', () => {
    expect(canEdit('draft')).toBe(true)
    expect(canEdit('finalised')).toBe(false)
  })
})

describe('canDelete', () => {
  // The DB keeps finalised invoices for 10 years and refuses the delete
  // ("invoices: owner delete draft only"); the UI must not even offer it.
  it('allows deletion only while draft', () => {
    expect(canDelete('draft')).toBe(true)
    expect(canDelete('finalised')).toBe(false)
  })
})

describe('canChangePayment', () => {
  // Only finalised invoices carry a payment. A draft's payment_status
  // is a schema constraint, not an interaction.
  it('allows marking payment only once finalised', () => {
    expect(canChangePayment('draft')).toBe(false)
    expect(canChangePayment('finalised')).toBe(true)
  })
})

describe('canFinalise', () => {
  it('allows finalisation on a draft that has at least one line', () => {
    expect(canFinalise({ status: 'draft', lineCount: 1 })).toBe(true)
  })

  // An invoice with no lines has no legal meaning — the finalise RPC
  // raises 'cannot finalise an invoice without lines'.
  it('refuses to finalise an empty draft', () => {
    expect(canFinalise({ status: 'draft', lineCount: 0 })).toBe(false)
  })

  it('refuses to finalise a finalised invoice', () => {
    expect(canFinalise({ status: 'finalised', lineCount: 3 })).toBe(false)
  })
})
