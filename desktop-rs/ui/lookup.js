// The dictionary pop-up: what the selected word means, with a button to keep it in the vocabulary list.
import { $, call, el, toast } from './api.js'

/** `ctx`: { text, following, sentence, lang, bookId, locator } from the reader. */
export async function showLookup(ctx) {
  const r = await call('lookup', { selected: ctx.text, following: ctx.following, lang: ctx.lang })
  if (!r) return
  $('#lookup-title').textContent = r.query || ctx.text
  const save = h => el('button', { textContent: 'Save to word list', onclick: async e => {
    const ok = await call('save_word', { word: { term: h.term, reading: h.reading, definition: plain(h), sentence: ctx.sentence, book_id: ctx.bookId, locator: ctx.locator, lang: r.lang } })
    if (ok) { e.target.disabled = true; toast('Saved to Words.') }
  } })
  const body = r.hits.length ? r.hits.map(h => el('div', { className: 'hit' },
    el('b', { textContent: h.term }), h.reading ? el('span', { className: 'muted', textContent: `  ${h.reading}` }) : null,
    el('div', { className: 'muted', textContent: h.dict + ' · offline' }),
    el('div', { className: 'def', textContent: plain(h) }), save(h)))
    : [el('p', { textContent: 'No dictionary has this word. Add one in the Words tab.' })]
  $('#lookup-body').replaceChildren(...body)
  $('#lookup').showModal()
}

/** Dictionaries in HTML form show as plain text; the markup would only add noise here. */
export function plain(h) {
  if (!h.html) return h.definition
  const d = new DOMParser().parseFromString(h.definition.replace(/<br\s*\/?>|<\/(p|div|li)>/gi, '\n'), 'text/html')
  return d.body.textContent.replace(/\n{3,}/g, '\n\n').trim()
}
