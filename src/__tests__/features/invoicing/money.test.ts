import { describe, it, expect } from 'vitest'
import {
  parseAmountToCents,
  sumLineTotalsCents,
  dbAmountToCents,
  centsToDbAmount,
  lineTotalCents,
} from '@/features/invoicing/utils'

describe('money', () => {
  it('accepts the French comma', () => {
    expect(parseAmountToCents('65,00')).toBe(6500)
    expect(parseAmountToCents('65.00')).toBe(6500)
  })

  it('rejects more than two decimals', () => {
    expect(parseAmountToCents('65,001')).toBeNull()
  })

  it('does not drift where floats would', () => {
    // 0.1 + 0.2 !== 0.3 in float arithmetic
    const lines = [
      { quantity: '1', unit_price: '0,10' },
      { quantity: '1', unit_price: '0,20' },
    ]
    expect(sumLineTotalsCents(lines)).toBe(30)
  })

  it('recovers exact cents from a float coming from the DB', () => {
    expect(dbAmountToCents(64.99999999999999)).toBe(6500)
  })
})

// Every line total on a finalised invoice is this function's output,
// stored as-is and never recomputed on read — so its rounding IS the
// amount the client legally owes.
describe('lineTotalCents', () => {
  it('multiplies a whole quantity by a unit price', () => {
    expect(lineTotalCents('4', '65,00')).toBe(26000)
  })

  it('accepts the French comma on both sides', () => {
    expect(lineTotalCents('3,5', '28,00')).toBe(9800)
  })

  // The rounding happens once, here. A half cent has to land somewhere,
  // and this pins which way — silently flipping it would change invoices.
  it('rounds a half cent up', () => {
    expect(lineTotalCents('1,5', '0,05')).toBe(8)
  })

  it('refuses a quantity that is not a usable number', () => {
    expect(lineTotalCents('', '65,00')).toBeNull()
    expect(lineTotalCents('abc', '65,00')).toBeNull()
  })

  it('refuses a quantity of zero or less', () => {
    expect(lineTotalCents('0', '65,00')).toBeNull()
    expect(lineTotalCents('-2', '65,00')).toBeNull()
  })

  it('refuses a price it cannot parse, rather than billing zero', () => {
    expect(lineTotalCents('4', '')).toBeNull()
    expect(lineTotalCents('4', '65,001')).toBeNull()
  })

  it('survives the round trip to the decimal the database stores', () => {
    const cents = lineTotalCents('3', '19,99')
    expect(cents).toBe(5997)
    expect(centsToDbAmount(cents!)).toBe(59.97)
    expect(dbAmountToCents(centsToDbAmount(cents!))).toBe(5997)
  })
})