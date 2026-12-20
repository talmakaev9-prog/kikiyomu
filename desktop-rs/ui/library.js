// Library grid, the book page, and importing.
import { $, call, el, url, state, toast, dialog, askText, clock, listen, saveSetting } from './api.js'
import { openReader } from './reader.js'
import { playBook, seekBook } from './player.js'
import { showNotes } from './notes.js'
import { show } from './app.js'
import { ensureFeatures } from './features.js'

const BOOK_TYPES = ['epub', 'pdf', 'mobi', 'azw3', 'azw', 'fb2', 'fbz', 'cbz', 'txt', 'md', 'html', 'mp3', 'm4b', 'm4a', 'zip']

let filter = 'all', making = new Set()

export async function loadLibrary() {
  state.books = (await call('books')) ?? []
  making = new Set(((await call('jobs')) ?? []).filter(j => j.status === 'running' || j.status === 'queued').map(j => j.book_id))
  drawGrid()
}

const FILTERS = [['all', 'All books', () => true], ['reading', 'Reading', b => b.progress > 0 && !b.finished], ['ready', 'Audiobook ready', b => b.has_audio], ['making', 'Being made', b => making.has(b.id)]]

function drawGrid() {
  const q = $('#search').value.trim().toLowerCase()
  const match = FILTERS.find(f => f[0] === filter)[2]
  const shown = state.books.filter(b => match(b) && (!q || (b.title + ' ' + b.author).toLowerCase().includes(q)))
  const any = state.books.length > 0
  $('#first-run').hidden = any
  $('#filters').hidden = !any
  $('#filter-pills').replaceChildren(...FILTERS.map(([id, label, f]) => el('button', { role: 'tab', ariaSelected: String(id === filter), textContent: `${label} · ${state.books.filter(f).length}`, onclick: () => { filter = id; drawGrid() } })))
  $('#grid').replaceChildren(...shown.map(card))
  if (any && !shown.length) $('#grid').append(el('p', { className: 'muted', textContent: q ? 'No book matches that search.' : 'No books here yet.' }))
  drawHero()
}

/** The book you were in the middle of, with the quickest way back into it. */
async function drawHero() {
  const b = state.books.filter(x => x.last_at && x.progress > 0 && !x.finished).sort((x, y) => y.last_at - x.last_at)[0]
  $('#hero').hidden = !b || !!$('#search').value.trim()
  if ($('#hero').hidden) return
  const files = await call('book_files', { id: b.id })
  if (!files) return
  const ab = files.audio
  const chapters = ab?.chapters ?? []
  const where = ab ? [chapters.length ? `chapter ${Math.min(ab.chapter + 1, chapters.length)} of ${chapters.length}` : null, ab.duration_ms ? `${clock(Math.max(0, ab.duration_ms - (chapters[ab.chapter]?.startMs ?? 0) - ab.position_ms))} left` : null] : [`${Math.round(b.progress * 100)}% read`]
  const open = () => openBook(b.id)
  $('#hero').replaceChildren(el('small', { textContent: ab ? 'Continue listening' : 'Continue reading' }), el('h2', { textContent: b.title }),
    el('p', { textContent: [b.author, ...where].filter(Boolean).join(' · ') }),
    el('div', { className: 'bar' }, el('i', { style: `width:${Math.round(b.progress * 100)}%` })),
    el('div', { className: 'row' },
      ab ? el('button', { className: 'primary', textContent: 'Resume audiobook', onclick: () => playBook(b, files) }) : null,
      !b.kind.includes('audio') ? el('button', { className: ab ? '' : 'primary', textContent: 'Open text', onclick: () => openReader(b, files) }) : null,
      el('button', { textContent: 'Details', onclick: open })))
}

/** A soft colour from the title, so books without a cover are told apart at a glance. */
function tint(title) {
  const warm = [14, 28, 38, 46, 172, 186, 350]
  const hue = warm[[...title].reduce((h, ch) => (h * 31 + ch.charCodeAt(0)) % 997, 7) % warm.length]
  return `linear-gradient(160deg, hsl(${hue} 55% 42%), hsl(${(hue + 25) % 360} 50% 22%))`
}

function card(b) {
  const status = making.has(b.id) ? ['Being made', ''] : b.has_audio ? ['Audiobook ready', 'ready'] : b.progress > 0 && !b.finished ? ['Reading', ''] : null
  const cover = el('div', { className: 'cover' }, b.cover ? null : b.title, status ? el('span', { className: 'st ' + status[1], textContent: status[0] }) : null)
  if (!b.cover) cover.style.backgroundImage = tint(b.title)
  if (b.cover) call('book_files', { id: b.id }).then(f => f && f.cover && (cover.style.backgroundImage = `url("${url(f.cover)}")`))
  const bar = el('div', { className: 'bar' }, el('i', { style: `width:${Math.round(b.progress * 100)}%` }))
  return el('button', { className: 'card', title: b.title, onclick: () => openBook(b.id) }, cover, el('div', { className: 't', textContent: b.title }), el('div', { className: 'a', textContent: [b.author, b.format.toUpperCase()].filter(Boolean).join(' · ') }), bar)
}

async function openBook(id) {
  const b = state.books.find(x => x.id === id)
  const files = await call('book_files', { id })
  if (!b || !files) return
  const cover = el('div', { className: 'cover' })
  if (files.cover) cover.style.backgroundImage = `url("${url(files.cover)}")`
  const isAudio = b.kind === 'audio'
  const actions = el('div', { className: 'actions' })
  const add = (label, fn, cls = '') => actions.append(el('button', { textContent: label, className: cls, onclick: fn }))
  if (!isAudio) add('Read', () => openReader(b, files), 'primary')
  if (files.audio) add('Listen', () => playBook(b, files), isAudio ? 'primary' : '')
  if (files.partial) add(`Listen to the ${files.partial.chapters.length} chapters ready`, () => playBook(b, { ...files, audio: files.partial }))
  if (!isAudio && !files.audio) add('Make audiobook', () => makeAudiobook(b), 'primary')
  if (files.audio) add('Save audiobook as ZIP', () => saveZip(b))
  add('Notes and bookmarks', () => showNotes(b.id, a => (a.kind === 'audio' ? playBook(b, files).then(() => seekBook(a.locator.audioMs ?? 0)) : openReader(b, files, a.locator.cfi))))
  add('Remove from library', () => remove(b), 'danger')
  const info = el('div', {}, el('h1', { textContent: b.title }), el('p', { className: 'muted', textContent: [b.author, b.format.toUpperCase(), b.has_audio ? 'has audio' : ''].filter(Boolean).join(' · ') }), actions)
  $('#book-detail').replaceChildren(cover, info)
  show('book')
}

/** Asks which voice to use, suggesting some by genre, then queues the book. */
async function makeAudiobook(b) {
  const missing = await call('generate_needs', { bookIds: [b.id] })
  if (!missing || !(await ensureFeatures(missing, 'Making an audiobook'))) return
  const { profiles, genres, voices } = (await call('profiles')) ?? {}
  if (!profiles) return
  const d = $('#make'), genre = $('#make-genre'), voice = $('#make-voice')
  const plain = v => v.split(':').pop()
  $('#make-book').textContent = b.title
  genre.replaceChildren(el('option', { value: '', textContent: 'Not sure' }), ...genres.map(g => el('option', { value: g.id, textContent: g.name })))
  const fill = () => {
    const g = genres.find(x => x.id === genre.value)
    $('#make-why').textContent = g?.why ?? 'Pick a genre to see voices that suit it, or choose any voice below.'
    const rec = (g?.voices ?? []).map(n => profiles.find(p => plain(p.voice) === n) ?? voices.find(v => v.name === n)).filter(Boolean)
    const opt = x => (x.id !== undefined ? el('option', { value: 'p' + x.id, textContent: `${x.name} (saved)` }) : el('option', { value: 'v' + x.name, textContent: `${x.label} · ${x.accent} ${x.who}` }))
    voice.replaceChildren(el('option', { value: '', textContent: 'The default for the book\'s language' }),
      ...(rec.length ? [el('optgroup', { label: 'Recommended' }, ...rec.map(opt))] : []), el('optgroup', { label: 'Your voices' }, ...profiles.map(p => el('option', { value: 'p' + p.id, textContent: p.name }))))
  }
  genre.onchange = fill
  fill()
  const { lanes, default: usual } = (await call('lanes')) ?? { lanes: [] }
  const lane = $('#make-lane')
  lane.replaceChildren(...lanes.map(x => el('option', { value: x.id, disabled: !x.available, textContent: x.name + (x.available ? '' : ' (not ready)') })))
  lane.value = lanes.find(x => x.id === usual && x.available)?.id ?? lanes.find(x => x.available)?.id ?? ''
  const laneNote = () => ($('#make-lane-note').textContent = (lanes.find(l => l.id === lane.value) ?? lanes.find(l => !l.available))?.note ?? '')
  lane.onchange = laneNote
  laneNote()
  $('#make-hear').onclick = async () => {
    const name = voice.value.slice(1), saved = profiles.find(p => 'p' + p.id === voice.value)
    if (!voice.value) return toast('Pick a voice to preview.')
    const path = saved ? await call('preview_profile', { id: saved.id }) : await call('preview_draft', { engine: state.info.local_kokoro ? 'kokoro-local' : 'kokoro-remote', lang: voices.find(v => v.name === name).lang, speed: 1, recipe: { parts: [[name, 1]], pitch: 0, volume: 1 } })
    if (path) new Audio(url(path)).play().catch(() => toast('The sample could not be played.'))
  }
  d.showModal()
  if (await new Promise(res => d.addEventListener('close', () => res(d.returnValue === 'ok'), { once: true }))) {
    let id
    if (voice.value.startsWith('p')) id = Number(voice.value.slice(1))
    else if (voice.value.startsWith('v')) {
      const v = voices.find(x => x.name === voice.value.slice(1)), engine = state.info.local_kokoro ? 'kokoro-local' : 'kokoro-remote'
      id = await call('save_profile', { profile: { name: v.label, engine, voice: engine === 'kokoro-local' ? await call('local_voice', { name: v.name }) : v.name, lang: v.lang, speed: 1, sentence_ms: null, paragraph_ms: null, chapter_ms: null } })
      if (!id) return
    }
    await saveSetting('defaultLane', lane.value)
    const n = await call('generate', { bookIds: [b.id], profile: id ?? null, lane: lane.value || null })
    if (n) { toast('Added to the queue.'); show('queue') }
  }
}

async function saveZip(b) {
  const to = await dialog.save({ defaultPath: b.title + ' - audiobook.zip', filters: [{ name: 'Audiobook ZIP', extensions: ['zip'] }] })
  if (to && (await call('export_audiobook', { id: b.id, to }))) toast('Saved ' + to)
}

async function remove(b) {
  const files = await dialog.ask(`Remove "${b.title}" from the library and delete its files from the library folder? Your original file is not touched.`, { title: 'Remove book', kind: 'warning' })
  if (!files) return
  await call('delete_book', { id: b.id, deleteFiles: true })
  await loadLibrary()
  show('library')
}

export async function importPaths(paths) {
  if (!paths?.length) return
  toast('Adding…')
  const r = await call('import', { paths })
  if (!r) return
  await loadLibrary()
  const parts = [r.imported && `${r.imported} added`, r.duplicates && `${r.duplicates} already in the library`].filter(Boolean)
  if (r.errors.length) toast(r.errors.join('\n'), true)
  else toast(parts.join(', ') || 'Nothing to add.')
}

const reportText = r => [r.imported && `${r.imported} added`, r.duplicates && `${r.duplicates} already in the library`].filter(Boolean).join(', ') || 'Nothing to add.'

async function importArchive(password = null) {
  const file = await dialog.open({ filters: [{ name: 'Export, backup or audiobook pack', extensions: ['zip', 'bhpack', 'bhbackup'] }] })
  if (!file) return
  let r = await call('import_archive', { file, password })
  while (r?.need_password) {
    const pw = await askText('This backup is protected. Password')
    if (pw === null) return
    r = await call('import_archive', { file, password: pw })
  }
  if (!r) return
  await loadLibrary()
  toast(r.kind === 'audiobook' ? reportText(r.report) : `${r.report.added} books added, ${r.report.matched} already here${r.report.missing ? `, ${r.report.missing} skipped because their files are not in the backup` : ''}.`)
}

async function importLink() {
  const link = (await askText('Link to a web novel (Archive of Our Own or Syosetu)'))?.trim()
  if (!link) return
  toast('Looking it up…')
  const p = await call('story_preview', { url: link })
  if (!p) return
  const what = p.meta ? `"${p.meta.title}"${p.meta.chapters ? `, ${p.meta.chapters} chapters` : ''}` : `a series of ${p.works.length} works`
  if (!(await dialog.ask(`Download ${what}? It is added to your library as a book, and you can follow it for new chapters on the Stories screen.`, { title: 'Add from a link', okLabel: 'Download' }))) return
  if ((await call('story_download', { urls: p.meta ? [p.meta.url] : p.works, follow: false, autoAudio: false })) === null) { toast('Downloading. Progress is on the Stories screen.'); show('stories') }
}

export function initLibrary() {
  $('#search').addEventListener('input', drawGrid)
  listen('generated', loadLibrary)
  const list = $('#add-list'), toggle = $('#add-files')
  const open = on => { list.hidden = !on; toggle.setAttribute('aria-expanded', String(on)) }
  toggle.onclick = e => { e.stopPropagation(); open(list.hidden) }
  document.addEventListener('click', () => open(false))
  document.addEventListener('keydown', e => e.key === 'Escape' && open(false))
  $('#add-choose').onclick = async () => importPaths(await dialog.open({ multiple: true, filters: [{ name: 'Books and audio', extensions: BOOK_TYPES }] }))
  $('#add-archive').onclick = () => importArchive()
  $('#add-link').onclick = importLink
}

/** Adds audiobooks from the watched folders that are new. Quiet when there is nothing. */
export async function scanFolders() {
  const r = await call('scan_audio_folders')
  if (r?.imported) { await loadLibrary(); toast(`${r.imported} audiobooks found in your folders.`) }
}
