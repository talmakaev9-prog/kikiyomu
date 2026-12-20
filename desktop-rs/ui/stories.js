// The Stories screen: add a web story (Archive of Our Own, Syosetu) by link, and check followed ones for new chapters.
import { $, call, el, toast, listen } from './api.js'
import { loadLibrary } from './library.js'

let statusLine = null
const SITES = { ao3: 'Archive of Our Own', syosetu: '小説家になろう' }

export async function drawStories() {
  const url = el('input', { type: 'url', placeholder: 'https://archiveofourown.org/works/…  or  https://ncode.syosetu.com/n…', size: 56 })
  const found = el('div', {})
  const status = el('p', { className: 'muted' })
  const go = el('button', { type: 'button', className: 'primary', textContent: 'Look up', onclick: async () => {
    found.replaceChildren()
    const p = await call('story_preview', { url: url.value.trim() })
    if (p) found.replaceChildren(preview(p))
  } })
  url.addEventListener('keydown', e => e.key === 'Enter' && go.click())

  const rows = (await call('stories')) ?? []
  const list = rows.length ? rows.map(row) : [el('p', { className: 'muted', textContent: 'No web stories yet. Paste a link above.' })]
  $('#stories-form').replaceChildren(
    el('fieldset', {}, el('legend', { textContent: 'Add a story' }), el('div', { className: 'row' }, url, go), found, status),
    el('fieldset', {}, el('legend', { textContent: 'Your web stories' }), ...list))
  statusLine = status
}

function preview(p) {
  const follow = el('input', { type: 'checkbox', checked: true })
  const start = urls => async () => {
    if ((await call('story_download', { urls, follow: follow.checked, autoAudio: false })) === null) show('Starting…')
  }
  const box = el('div', { className: 'hit' })
  if (p.meta) {
    const m = p.meta
    box.append(el('b', { textContent: m.title }), el('div', { className: 'muted', textContent: [m.author, SITES[p.site], m.chapters ? `${m.chapters} chapters` : '', m.complete ? 'complete' : 'ongoing', m.updated].filter(Boolean).join(' · ') }),
      el('p', { textContent: m.summary.slice(0, 400) }), el('p', { className: 'muted', textContent: m.tags.slice(0, 12).join(' · ') }),
      p.existing_book ? el('p', { textContent: 'Already in your library. Downloading again updates it and keeps your place and notes.' }) : null,
      el('label', {}, follow, el('span', { textContent: 'Follow: check for new chapters' })),
      el('div', { className: 'row' }, el('button', { type: 'button', className: 'primary', textContent: p.existing_book ? 'Download again' : 'Download', onclick: start([m.url]) })))
  } else {
    box.append(el('b', { textContent: `A series with ${p.works.length} works` }),
      el('label', {}, follow, el('span', { textContent: 'Follow them: check for new chapters' })),
      el('div', { className: 'row' }, el('button', { type: 'button', className: 'primary', textContent: `Download all ${p.works.length}`, onclick: start(p.works) })))
  }
  return box
}

function row(s) {
  const when = s.last_check ? new Date(s.last_check).toLocaleString() : 'never'
  const follow = el('input', { type: 'checkbox', checked: s.followed, onchange: e => call('story_follow', { id: s.id, followed: e.target.checked, autoAudio: s.auto_audio, includeNotes: s.include_notes }) })
  return el('div', { className: 'note' },
    el('b', { textContent: s.title ?? s.url }),
    el('div', { className: 'muted', textContent: `${SITES[s.site] ?? s.site} · ${s.chapters} chapters · ${s.status ?? ''} · checked ${when}` }),
    el('div', { className: 'row' }, el('label', {}, follow, el('span', { textContent: 'Follow' })),
      el('button', { type: 'button', textContent: 'Check now', onclick: async () => { if ((await call('story_check', { id: s.id })) === null) show('Checking…') } })))
}

const show = text => { if (statusLine) statusLine.textContent = text }

export function initStories() {
  $('#stop-story').onclick = () => call('story_cancel')
  listen('story-progress', e => { const { message, done, total } = e.payload; show(total ? `${message} ${done} of ${total}` : message) })
  listen('story-done', e => {
    show('')
    toast(e.payload.message, !e.payload.ok)
    loadLibrary()
    if (!$('#view-stories').hidden) drawStories()
  })
  // A quiet check when the app starts: followed stories not looked at for a day.
  call('story_check_due')
}
