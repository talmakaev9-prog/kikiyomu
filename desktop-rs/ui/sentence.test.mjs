// Run with: node --test ui
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { normalize, buildIndex, find, sentenceAround, entryFor } from './sentence.js'

const page = [
  { text: 'It was a “bright” cold day', block: 'p1' }, { text: ' in April —', block: 'p1' }, { text: ' and the clocks were striking thirteen.', block: 'p1' },
  { text: 'Winston   Smith,\n slipped', block: 'p2' }, { text: 'second', block: 'h' },
]

test('quotes, dashes and white space are folded the same on both sides', () => {
  assert.equal(normalize('It was a “bright”\u00a0cold  day — yes'), 'It was a "bright" cold day - yes')
  assert.equal(normalize('co\u00adop\u200b'), 'coop')
})

test('a sentence is found across text pieces and traced back to the page', () => {
  const idx = buildIndex(page)
  const hit = find(idx, 'It was a "bright" cold day in April - and the clocks were striking thirteen.')
  assert.deepEqual(hit, { start: 0, end: idx.text.indexOf('thirteen.') + 9 })
  assert.deepEqual(idx.at(hit.start), { chunk: 0, offset: 0 })
  const last = idx.at(hit.end - 1)
  assert.equal(page[last.chunk].text[last.offset], '.')
})

test('a new paragraph counts as a space, text pieces inside one do not', () => {
  const idx = buildIndex([{ text: 'foo', block: 'a' }, { text: 'bar', block: 'a' }, { text: 'baz', block: 'b' }])
  assert.equal(idx.text, 'foobar baz')
})

test('a long sentence with a mark in the middle is still found by its start and end', () => {
  const idx = buildIndex([{ text: 'Intro. The river ran quietly past the old stone bridge while the town slept 1 and nobody saw the lamps go out one by one.', block: 'p' }])
  const spoken = 'The river ran quietly past the old stone bridge while the town slept and nobody saw the lamps go out one by one.'
  const hit = find(idx, spoken)
  assert.ok(hit && idx.text.slice(hit.start).startsWith('The river ran quietly past the old'))
  assert.ok(idx.text.slice(hit.start, hit.end).endsWith('one by one.'))
})

test('a repeated sentence is found after the position we are at, and a missing one is null', () => {
  const idx = buildIndex([{ text: 'Go on. Go on. End.', block: 'p' }])
  assert.equal(find(idx, 'Go on.', 0).start, 0)
  assert.equal(find(idx, 'Go on.', 3).start, 7)
  assert.equal(find(idx, 'Nowhere to be seen'), null)
  assert.equal(find(idx, '   '), null)
})

test('the sentence around a click, and the timing entry it belongs to', () => {
  const idx = buildIndex([{ text: 'First one. Second one here! Third?', block: 'p' }])
  const k = idx.text.indexOf('one here')
  assert.equal(sentenceAround(idx, k).text, 'Second one here!')
  const entries = [{ s: 0, t: 'First one.' }, { s: 1000, t: 'Second one here!' }, { s: 2000, t: 'Third?' }, { s: 3000, t: 'Second one here!' }]
  assert.equal(entryFor(entries, 'Second one here!', 0), 1)
  assert.equal(entryFor(entries, 'Second one here!', 3), 3)
  assert.equal(entryFor(entries, 'Not there at all', 0), -1)
})
