import test from 'node:test'
import assert from 'node:assert/strict'
import { isRtlLang, THEMES, resolveTheme, bookCss } from './reader-style.js'

test('"app" follows the window and unknown ids fall back to it', () => {
  assert.equal(resolveTheme('app', 'dark'), THEMES.dark)
  assert.equal(resolveTheme('app', 'light'), THEMES.light)
  assert.equal(resolveTheme('nonsense', 'dark'), THEMES.dark)
  assert.equal(resolveTheme('sepia', 'dark'), THEMES.sepia)
})

test('book CSS carries the colours, the size and the dark colour scheme', () => {
  const css = bookCss(THEMES.black, { fontPct: 120, lineHeight: 1.7, justify: false })
  assert.match(css, /background: #000000 !important/)
  assert.match(css, /font-size: 120%/)
  assert.match(css, /color-scheme: dark/)
  assert.doesNotMatch(css, /justify/)
  assert.match(bookCss(THEMES.light), /color-scheme: light/)
})

test('right-to-left languages are recognised by their code, with or without a region', () => {
  assert.ok(isRtlLang('ar') && isRtlLang('he-IL') && isRtlLang('FA'))
  assert.ok(!isRtlLang('ja') && !isRtlLang('') && !isRtlLang(undefined))
  assert.match(bookCss(THEMES.light, { rtl: true }), /direction: rtl/)
  assert.doesNotMatch(bookCss(THEMES.light), /direction/)
})
