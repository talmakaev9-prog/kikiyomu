// Run with: node --test ui
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { entryAt } from './timing.js'

const e = [{ s: 0 }, { s: 1000 }, { s: 2500 }]

test('finds the sentence being spoken', () => {
  assert.equal(entryAt(e, 0), 0)
  assert.equal(entryAt(e, 999), 0)
  assert.equal(entryAt(e, 1000), 1)
  assert.equal(entryAt(e, 99999), 2)
})

test('nothing before the first entry, and no entries at all', () => {
  assert.equal(entryAt([{ s: 500 }], 100), -1)
  assert.equal(entryAt([], 100), -1)
})
