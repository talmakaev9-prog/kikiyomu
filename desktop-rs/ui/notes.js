// The list of bookmarks, highlights and notes for one book.
import { $, call, el, clock, askText } from './api.js'

/** `go(annotation)` jumps to it; the dialog closes first. */
export async function showNotes(bookId, go) {
  const draw = async () => {
    const list = (await call('annotations', { id: bookId })) ?? []
    $('#notes-list').replaceChildren(...(list.length ? list.map(row) : [el('p', { className: 'muted', textContent: 'Nothing yet. Select text in the reader to highlight it, or press B to bookmark.' })]))
  }
  const row = a => el('div', { className: 'note' },
    el('b', { textContent: label(a) }),
    a.text ? el('blockquote', { textContent: a.text }) : null,
    a.note ? el('div', { textContent: a.note }) : null,
    el('div', { className: 'row' },
      el('button', { textContent: 'Go to', onclick: () => { $('#notes').close(); go(a) } }),
      a.kind === 'bookmark' || a.kind === 'audio' ? null : el('button', { textContent: a.note ? 'Edit note' : 'Add note', onclick: async () => { const n = await askText('Note', a.note ?? ''); if (n !== null) { await call('set_annotation_note', { id: a.id, note: n }); draw() } } }),
      el('button', { className: 'danger', textContent: 'Delete', onclick: async () => { await call('delete_annotation', { id: a.id }); draw() } })))
  await draw()
  $('#notes').showModal()
}

const label = a => (a.kind === 'audio' ? `Audio bookmark at ${clock(a.locator.audioMs ?? 0)}` : (a.kind === 'bookmark' ? 'Bookmark' : a.kind === 'note' ? 'Note' : 'Highlight') + (a.locator.chapterTitle ? ' in ' + a.locator.chapterTitle : ''))
