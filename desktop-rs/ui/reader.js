// Reads books in the window: foliate-js for EPUB, MOBI, FB2 and CBZ; the web view's own viewer for PDF.
// Progress and annotations use the same locator JSON as the mobile app.
import { $, call, el, url, toast, askText, state, saveSetting } from './api.js'
import { show } from './app.js'
import { showNotes } from './notes.js'
import { showLookup } from './lookup.js'
import { playBook, playingBookId, seekBook } from './player.js'
import { onSentence, entriesNow, sentenceNow } from './follow.js'
import { locate, sentenceAtPoint, sectionWith, forgetSections, resetCursor } from './readalong.js'
import { entryFor } from './sentence.js'
import { THEMES, resolveTheme, bookCss, isRtlLang } from './reader-style.js'

let view = null, book = null, where = {}, selection = null, pdf = false, Overlay = null
// Sentence highlighting: `following` is the Follow audio switch; `lastEntry` the sentence being spoken; `ownScroll` when this code last moved the page.
let following = true, lastEntry = null, ownScroll = 0

const cfiOf = locator => { try { return JSON.parse(locator).cfi } catch { return locator || null } }
const locator = extra => ({ bookId: book.id, format: book.format, chapterIndex: where.index ?? 0, chapterTitle: where.title ?? null, progression: 0, totalProgression: where.fraction ?? 0, cfi: where.cfi, ...extra })

export async function openReader(b, files, startCfi = null) {
  book = b; where = {}; following = true; lastEntry = null; forgetSections()
  $('#reader-title').textContent = b.title
  $('#reader-pos').textContent = ''
  $('#reader').replaceChildren()
  $('#toc').hidden = $('#look').hidden = true
  view = null
  pdf = b.format === 'pdf'
  show('reader')
  paintTheme()
  $('#reader-listen').hidden = !files.audio
  $('#reader-listen').onclick = () => playBook(b, files)
  refreshFollow()
  for (const id of ['reader-bookmark', 'reader-bar', 'reader-chapter', 'reader-toc', 'reader-look']) $('#' + id).hidden = pdf
  if (pdf) return void $('#reader').append(el('iframe', { src: url(files.book), title: b.title }))
  try {
    await import('./vendor/foliate-js/view.js')
    const { Overlayer } = await import('./vendor/foliate-js/overlayer.js')
    Overlay = Overlayer
    const blob = await (await fetch(url(files.book))).blob()
    view = el('foliate-view')
    $('#reader').append(view)
    view.addEventListener('relocate', e => {
      const d = e.detail
      where = { cfi: d.cfi, fraction: Number.isFinite(d.fraction) ? d.fraction : 0, index: d.section?.current ?? 0, title: d.tocItem?.label?.trim() }
      showWhere(d.tocItem)
      // The reader turned the page by hand (a swipe, the wheel, a key): stop following until the switch is pressed again.
      if (['live-scroll', 'snap', 'page'].includes(d.reason)) manual()
      call('set_progress', { id: book.id, locator: JSON.stringify(locator()), total: where.fraction })
    })
    view.addEventListener('draw-annotation', e => {
      const { draw, annotation } = e.detail
      draw(Overlayer.highlight, { color: annotation.color || 'rgba(255,214,0,0.45)' })
    })
    view.addEventListener('show-annotation', () => $('#reader-notes').click())
    view.addEventListener('load', e => watchSelection(e.detail.doc, e.detail.index))
    view.addEventListener('create-overlay', () => lastEntry && showSentence(lastEntry))
    await view.open(new File([blob], `book.${b.format}`))
    view.renderer.setAttribute('max-inline-size', '720px')
    view.renderer.setAttribute('gap', '6%')
    // A book in Arabic, Hebrew or Persian with no direction of its own still reads right to left (and turns pages that way).
    if (!view.book.dir && isRtlLang([view.book.metadata?.language].flat()[0])) view.book.dir = 'rtl'
    applyStyle()
    drawToc(view.book.toc ?? [])
    await view.init({ lastLocation: startCfi || cfiOf(files.locator), showTextStart: !startCfi && !files.locator })
    for (const a of (await call('annotations', { id: b.id })) ?? []) if (a.kind === 'highlight' && a.locator.cfi) view.addAnnotation({ value: a.locator.cfi, color: a.color })
  } catch (e) {
    toast('This book could not be opened: ' + e.message, true)
    show('book')
  }
}

// ------------------------------------------------------------ sentence highlighting

const listening = () => view && book && playingBookId() === book.id

/** Shows or hides the Follow audio switch, and its state. */
function refreshFollow() {
  const b = $('#reader-follow')
  b.hidden = pdf || !(book && playingBookId() === book.id)
  b.ariaPressed = String(following)
  b.textContent = following ? 'Following audio' : 'Follow audio'
}

function setFollowing(on) {
  following = on
  refreshFollow()
  if (on && lastEntry) showSentence(lastEntry)
}

/** The reader moved the page themselves. */
function manual() { if (following && Date.now() - ownScroll > 300) { following = false; refreshFollow() } }

function clearSentence() { for (const c of view?.renderer.getContents() ?? []) c.overlayer?.remove('follow') }

/** Highlights the sentence being spoken and, when following, brings it into view (loading its chapter first if needed). */
async function showSentence(entry) {
  if (!entry) return  // between sentences, or while the audio loads: keep what is shown
  lastEntry = entry
  if (!view) return
  clearSentence()
  if (!listening()) return
  const cur = view.renderer.getContents()[0]
  const range = cur && locate(cur.doc, entry.t)
  if (!range) {
    if (!following) return
    const index = await sectionWith(view.book, entry.t, cur?.index ?? 0)
    if (index == null || index === cur?.index) return
    ownScroll = Date.now()
    await view.renderer.goTo({ index }); ownScroll = Date.now()  // the new page tells us when it is ready (create-overlay) and the sentence is shown then
    return
  }
  cur.overlayer.add('follow', range, Overlay.highlight, { color: theme().hl })
  if (following) { ownScroll = Date.now(); await view.renderer.scrollToAnchor(range); ownScroll = Date.now() }
}

/** A click on a sentence while the book's audio is on: the audio jumps to it. True when it did. */
function jumpToSentence(doc, e) {
  if (state.settings.readerClickSeek === false || !listening()) return false
  const entries = entriesNow(), text = sentenceAtPoint(doc, e.clientX, e.clientY)
  const i = text ? entryFor(entries, text, Math.max(0, sentenceNow())) : -1
  if (i < 0) return false
  resetCursor(doc)
  following = true
  seekBook(entries[i].s)
  refreshFollow()
  return true
}

// ---------------------------------------------------------------- selecting text

function watchSelection(doc, index) {
  // The book lives in an iframe, so keys pressed there never reach the window. Pass them on.
  doc.addEventListener('keydown', e => { window.dispatchEvent(new KeyboardEvent('keydown', { key: e.key, shiftKey: e.shiftKey, ctrlKey: e.ctrlKey, bubbles: true })); if (PAGE_KEYS.includes(e.key)) e.preventDefault() })
  // Clicking the left or right quarter of a page turns it (not in scroll mode, not on links, not while selecting).
  // A click on a sentence in the middle jumps the audio there while the book's audio is on.
  doc.addEventListener('click', e => {
    if (e.target.closest('a') || doc.getSelection()?.toString()) return
    // The page is wider than the window (columns scroll sideways), so measure against the reader, not the page.
    const r = $('#reader').getBoundingClientRect()
    const x = (doc.defaultView.frameElement.getBoundingClientRect().left + e.clientX - r.left) / r.width
    if ((isScrolled() || (x >= 0.25 && x <= 0.75)) && jumpToSentence(doc, e)) return
    if (isScrolled()) return
    if (x < 0.25) turnSide(-1); else if (x > 0.75) turnSide(1)
  })
  doc.addEventListener('mouseup', () => setTimeout(() => {
    const sel = doc.getSelection()
    const text = sel?.toString().trim()
    if (!text) return void hideBar()
    const range = sel.getRangeAt(0)
    const frame = doc.defaultView.frameElement.getBoundingClientRect(), r = range.getBoundingClientRect()
    selection = { text, cfi: view.getCFI(index, range), ...around(doc, range, text) }
    const bar = $('#sel-bar')
    bar.hidden = false
    bar.style.left = Math.max(8, frame.left + r.left) + 'px'
    bar.style.top = Math.max(8, frame.top + r.bottom + 6) + 'px'
  }, 20))
  doc.addEventListener('mousedown', hideBar)
}
/** The text from the selection onwards (Japanese and Chinese find the longest word there) and the sentence it sits in. */
function around(doc, range, text) {
  const tail = doc.createRange()
  tail.setStart(range.startContainer, range.startOffset)
  tail.setEnd(doc.body, doc.body.childNodes.length)
  const block = (range.startContainer.parentElement?.closest('p, li, div, blockquote') ?? doc.body).textContent
  const at = block.indexOf(text)
  const end = /^[^.!?。！？]*[.!?。！？]?/
  const sentence = at < 0 ? text : (block.slice(0, at).match(/[^.!?。！？]*$/)[0] + text + block.slice(at + text.length).match(end)[0]).trim()
  return { following: tail.toString().slice(0, 40), sentence }
}
const hideBar = () => ($('#sel-bar').hidden = true)

async function fromSelection(act) {
  const s = selection
  hideBar()
  if (!s) return
  if (act === 'lookup') {
    const lang = [view.book.metadata?.language].flat()[0] ?? 'en'
    return void showLookup({ text: s.text, following: s.following, sentence: s.sentence, lang, bookId: book.id, locator: JSON.stringify(locator({ cfi: s.cfi })) })
  }
  if (act === 'copy') return void navigator.clipboard.writeText(s.text)
  const note = act === 'note' ? await askText('Note') : null
  if (act === 'note' && note === null) return
  const loc = locator({ cfi: s.cfi, textHighlight: s.text })
  await call('add_annotation', { id: book.id, kind: note ? 'note' : 'highlight', locator: loc, color: 'rgba(255,214,0,0.45)', note, text: s.text })
  view.addAnnotation({ value: s.cfi })
  toast(note ? 'Note saved.' : 'Highlighted.')
}

export async function bookmark() {
  if (!view || !where.cfi) return
  await call('add_annotation', { id: book.id, kind: 'bookmark', locator: locator(), color: null, note: null, text: where.title ?? null })
  toast('Bookmarked.')
}

export function initReader() {
  $('#sel-bar').addEventListener('click', e => e.target.dataset.act && fromSelection(e.target.dataset.act))
  $('#reader-bookmark').onclick = bookmark
  $('#reader-follow').onclick = () => setFollowing(!following)
  onSentence(entry => { refreshFollow(); if (view) showSentence(entry) })
  $('#reader-toc').onclick = toggleToc
  $('#reader-look').onclick = toggleLook
  $('#reader-slider').oninput = e => seek(+e.target.value)
  $('#reader-notes').onclick = () => showNotes(book.id, a => a.locator.cfi && view.goTo(a.locator.cfi))
}

const PAGE_KEYS = [' ', 'PageDown', 'PageUp', 'ArrowLeft', 'ArrowRight', 'Home', 'End']
const isScrolled = () => state.settings.readerFlow === 'scrolled'

// ------------------------------------------------------------------ looks, chapters, position

const appTheme = () => document.documentElement.dataset.theme
const theme = () => resolveTheme(state.settings.readerTheme, appTheme())

/** Colours around the page (the reader bar) and inside the book. */
function paintTheme() {
  const t = theme(), v = $('#view-reader').style
  v.setProperty('--r-bg', t.bg); v.setProperty('--r-fg', t.fg)
}
function applyStyle() {
  paintTheme()
  const s = state.settings
  view?.renderer.setAttribute('flow', s.readerFlow === 'scrolled' ? 'scrolled' : 'paginated')
  view?.renderer.setStyles?.(bookCss(theme(), { fontPct: s.readerFontSize, lineHeight: s.readerLineHeight, justify: s.readerJustify, rtl: isRtlLang([view.book.metadata?.language].flat()[0]) }))
}
/** Called when the app theme changes while a book is open. */
export const restyleReader = () => view && applyStyle()

let tocFlat = []

function showWhere(tocItem) {
  const f = where.fraction ?? 0
  const r = view.renderer, paged = r.getAttribute('flow') !== 'scrolled' && r.pages > 2
  refreshFollow()
  if (!listening()) clearSentence()
  $('#reader-pos').textContent = (paged ? `Page ${r.page} of ${r.pages - 2} · ` : '') + Math.round(f * 100) + '%'
  $('#reader-slider').value = Math.round(f * 1000)
  const n = tocFlat.findIndex(h => h === tocItem?.href) + 1
  $('#reader-chapter').textContent = tocItem?.label?.trim() ? (n ? `Chapter ${n} · ` : '') + tocItem.label.trim() : ''
  document.querySelectorAll('#toc button').forEach(b => b.classList.toggle('current', !!tocItem && b.dataset.href === tocItem.href))
}

function drawToc(items) {
  const rows = (list, depth) => list.flatMap(it => {
    const b = el('button', { textContent: it.label?.trim() || 'Untitled', onclick: () => { $('#toc').hidden = true; manual(); view.goTo(it.href) } })
    b.dataset.href = it.href
    b.style.paddingLeft = 12 + depth * 14 + 'px'
    return [b, ...rows(it.subitems ?? [], depth + 1)]
  })
  const flat = list => list.flatMap(it => [it.href, ...flat(it.subitems ?? [])])
  tocFlat = flat(items)
  const buttons = rows(items, 0)
  $('#toc').replaceChildren(el('h3', { textContent: 'Chapters' }), ...(buttons.length ? buttons : [el('p', { className: 'muted', textContent: 'This book has no chapter list.' })]))
}

function drawLook() {
  const s = state.settings
  const change = async (key, value) => { await saveSetting(key, value); applyStyle(); drawLook() }
  const swatch = (id, t, label) => el('button', { className: 'swatch' + (s.readerTheme === id ? ' on' : ''), title: label, style: `background:${t.bg};color:${t.fg}`, textContent: 'Aa', onclick: () => change('readerTheme', id) })
  const flow = (v, label) => el('button', { className: (s.readerFlow === 'scrolled') === (v === 'scrolled') ? 'on' : '', textContent: label, onclick: () => change('readerFlow', v) })
  $('#look').replaceChildren(
    el('h3', { textContent: 'Appearance' }),
    el('div', { className: 'row' }, swatch('app', resolveTheme('app', appTheme()), 'Same as the app'), ...Object.entries(THEMES).map(([id, t]) => swatch(id, t, t.label))),
    el('div', { className: 'row' }, el('span', { textContent: 'Text size ' + s.readerFontSize + '%' }),
      el('button', { textContent: 'A−', title: 'Smaller', onclick: () => change('readerFontSize', Math.max(70, s.readerFontSize - 10)) }),
      el('button', { textContent: 'A+', title: 'Larger', onclick: () => change('readerFontSize', Math.min(250, s.readerFontSize + 10)) })),
    el('div', { className: 'row' }, el('span', { textContent: 'Pages' }), flow('paginated', 'Turn'), flow('scrolled', 'Scroll')),
    el('div', { className: 'row' }, el('span', { textContent: 'Click a sentence to jump the audio' }), el('button', { className: s.readerClickSeek !== false ? 'on' : '', textContent: s.readerClickSeek !== false ? 'On' : 'Off', onclick: () => change('readerClickSeek', s.readerClickSeek === false) })))
}

export const toggleToc = () => { $('#look').hidden = true; $('#toc').hidden = !$('#toc').hidden }
export const toggleLook = () => { $('#toc').hidden = true; drawLook(); $('#look').hidden = !$('#look').hidden }
export const seek = per1000 => view && (manual(), view.goToFraction(per1000 / 1000))

/** Turns toward the left (-1) or right (1) edge: in a right-to-left or vertical Japanese book that is the other way round. */
export const turnSide = side => view && (manual(), side < 0 ? view.goLeft() : view.goRight())
export const page = dir => view && (manual(), dir > 0 ? view.next() : view.prev())
export const reading = () => view != null && !$('#view-reader').hidden
