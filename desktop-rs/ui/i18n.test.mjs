import test from 'node:test'
import assert from 'node:assert/strict'
import { pick, translate, LANGUAGES } from './i18n.js'
import { readFileSync, readdirSync } from 'node:fs'

test('the system language is matched by its first part, and falls back to English', () => {
  assert.equal(pick('system', ['pt-PT', 'en']), 'pt')
  assert.equal(pick('system', ['zh-TW']), 'zh')
  assert.equal(pick('system', ['it-IT', 'ja']), 'ja')
  assert.equal(pick('system', ['it-IT']), 'en')
  assert.equal(pick('system', []), 'en')
  assert.equal(pick('de', ['ja']), 'de')
  assert.equal(pick('xx', ['ja']), 'en')
})

test('a missing translation stays English and spaces are kept', () => {
  const d = { Queue: 'Warteschlange' }
  assert.equal(translate(d, ' Queue '), ' Warteschlange ')
  assert.equal(translate(d, 'Voices'), 'Voices')
  assert.equal(translate(d, ''), '')
})

test('texts with a number or name in them are translated by their pattern', () => {
  const d = { '{n} waiting': '{n} wartend', 'Made in {a} · {b} of audio': 'Fertig in {a} · {b} Audio' }
  assert.equal(translate(d, '3 waiting'), '3 wartend')
  assert.equal(translate(d, 'Made in 1:02 · 4:52 of audio'), 'Fertig in 1:02 · 4:52 Audio')
  assert.equal(translate(d, 'waiting'), 'waiting')
})

test('every language file is valid, covers the same texts and leaves none empty', () => {
  const files = readdirSync(new URL('./lang/', import.meta.url)).filter(f => f.endsWith('.json'))
  assert.deepEqual(files.map(f => f.slice(0, -5)).sort(), Object.keys(LANGUAGES).filter(c => c !== 'en').sort())
  const keys = Object.keys(JSON.parse(readFileSync(new URL('./lang/de.json', import.meta.url))))
  for (const f of files) {
    const d = JSON.parse(readFileSync(new URL('./lang/' + f, import.meta.url)))
    assert.deepEqual(Object.keys(d), keys, f)
    assert.ok(Object.values(d).every(v => v.trim()), f)
  }
})
