// The Words screen: saved vocabulary, and the dictionaries used to look words up.
import { $, call, el, toast, dialog } from './api.js'
import { group, field } from './settings.js'

const LANGS = { en: 'English', ja: 'Japanese', zh: 'Chinese', es: 'Spanish', fr: 'French', de: 'German', it: 'Italian', pt: 'Portuguese', ru: 'Russian', any: 'Any language' }

export async function drawWords() {
  const [words, dicts] = await Promise.all([call('vocabulary', { query: '' }), call('dictionaries')])
  if (!words || !dicts) return
  const list = el('div', {})
  const draw = () => {
    const q = search.value.trim().toLowerCase()
    const shown = words.filter(w => !q || w.term.toLowerCase().includes(q) || (w.definition ?? '').toLowerCase().includes(q))
    list.replaceChildren(...(shown.length ? shown.map(row) : [el('p', { className: 'muted', textContent: words.length ? 'No match.' : 'Nothing saved yet. Select a word in the reader and press Look up.' })]))
  }
  const row = w => el('div', { className: 'note' },
    el('b', { textContent: w.term + (w.reading ? `  [${w.reading}]` : '') }),
    w.definition ? el('div', { className: 'def', textContent: w.definition }) : null,
    w.sentence ? el('blockquote', { textContent: w.sentence }) : null,
    el('div', { className: 'row' }, w.book ? el('span', { className: 'muted', textContent: w.book }) : null,
      el('button', { className: 'danger', textContent: 'Delete', onclick: async () => { await call('delete_word', { id: w.id }); words.splice(words.indexOf(w), 1); draw() } })))
  const search = el('input', { type: 'search', placeholder: 'Search your words', oninput: draw })
  const exportBtn = el('button', { type: 'button', textContent: 'Save for Anki (CSV)…', disabled: !words.length, onclick: async () => {
    const to = await dialog.save({ defaultPath: 'kikiyomu-vocabulary.csv', filters: [{ name: 'CSV', extensions: ['csv'] }] })
    if (to && (await call('export_vocabulary', { to })) === null) toast('Saved ' + to)
  } })
  draw()

  const lang = el('select', {}, ...Object.entries(LANGS).map(([k, v]) => el('option', { value: k, textContent: v })))
  const status = el('span', { className: 'muted' })
  const add = el('button', { type: 'button', className: 'primary', textContent: 'Add a dictionary…', onclick: async () => {
    const files = await dialog.open({ multiple: true, title: 'Pick the dictionary files (all of them together for StarDict)' })
    if (!files?.length) return
    status.textContent = 'Indexing. A big dictionary can take a few minutes…'
    add.disabled = true
    const msg = await call('import_dictionary', { files, lang: lang.value })
    add.disabled = false
    status.textContent = ''
    if (msg) { toast(msg); drawWords() }
  } })
  const dictRows = dicts.map(d => el('div', { className: 'row' },
    el('label', {}, el('input', { type: 'checkbox', checked: d.enabled, onchange: e => call('set_dictionary_enabled', { id: d.id, on: e.target.checked }) }),
      el('span', { textContent: `${d.name} · ${LANGS[d.lang] ?? d.lang} · ${d.entries.toLocaleString()} entries` })),
    d.license ? el('span', { className: 'muted', textContent: d.license }) : null,
    el('button', { type: 'button', className: 'danger', textContent: 'Remove', onclick: async () => { if (await dialog.ask(`Remove ${d.name}?`, { kind: 'warning' })) { await call('remove_dictionary', { id: d.id }); drawWords() } } })))

  $('#words-form').replaceChildren(
    group('Dictionaries', ...(dictRows.length ? dictRows : [el('p', { className: 'muted', textContent: 'None yet. Works with StarDict, Yomitan (zip), Wiktionary from kaikki.org (.jsonl) and CC-CEDICT.' })]),
      field('Language of the next one', lang), el('div', { className: 'row' }, add, status)),
    group('Saved words', el('div', { className: 'row' }, search, exportBtn), list))
}
