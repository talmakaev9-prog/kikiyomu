// Audiobook player: chapters, speed, skip, sleep timer, and the system media keys.
import { $, call, el, url, clock, state, saveSetting, toast } from './api.js'
import { loadFollow, toggleFollow, followAt } from './follow.js'

const audio = $('#audio')
const SPEEDS = [0.75, 1, 1.15, 1.25, 1.5, 1.75, 2, 2.5]
let book = null, ab = null, chapters = [], index = 0, sleepTimer = null, sleepAtChapterEnd = false, lastSave = 0

const perFile = () => chapters.some(c => c.file)
// Position inside the whole book, in ms.
const bookMs = () => (perFile() ? chapters[index].startMs : 0) + audio.currentTime * 1000
const chapterStart = i => chapters[i].startMs
const chapterEnd = i => chapters[i].startMs + chapters[i].durationMs

export async function addAudioBookmark() {
  const ms = Math.round(bookMs())
  await call('add_annotation', { id: book.id, kind: 'audio', locator: { bookId: book.id, format: 'audio', chapterIndex: index, chapterTitle: chapters[index].title, audioMs: ms }, color: null, note: null, text: chapters[index].title })
  toast('Bookmarked at ' + clock(ms) + '.')
}

/** Jumps to a position in the whole book (ms), as saved in an audio bookmark. */
export async function seekBook(ms) {
  if (perFile()) return
  await load(chapterAt(ms), ms)
  audio.play().catch(() => {})
}

export const toggleText = toggleFollow

export function isPlaying() { return !$('#player').hidden }
/** The book whose audio is on now, or null. */
export const playingBookId = () => (isPlaying() ? book?.id ?? null : null)

export async function playBook(b, files) {
  book = b; ab = files.audio
  chapters = ab.chapters.length ? ab.chapters : [{ title: b.title, startMs: 0, durationMs: ab.duration_ms }]
  document.body.classList.add('playing')
  $('#player').hidden = false
  $('#p-title').textContent = b.title
  $('#p-cover').style.backgroundImage = files.cover ? `url("${url(files.cover)}")` : ''
  $('#p-chapters').replaceChildren(...chapters.map((c, i) => el('option', { value: i, textContent: `${i + 1}. ${c.title}` })))
  await load(Math.min(ab.chapter, chapters.length - 1), ab.position_ms)
  loadFollow(ab.timing, seekBook)
  audio.play().catch(() => {})
}

async function load(i, ms = 0) {
  index = i
  const src = perFile() ? url(chapters[i].file) : url(ab.path)
  if (!audio.src.endsWith(encodeURI(src).split('/').pop()) || perFile()) audio.src = src
  await new Promise(r => audio.addEventListener('loadedmetadata', r, { once: true }))
  audio.currentTime = perFile() ? ms / 1000 : (ms || chapterStart(i)) / 1000
  audio.playbackRate = state.settings.playbackSpeed || 1
  $('#p-chapters').value = i
  $('#p-chapter').textContent = chapters[i].title
  updateSession()
}

function chapterAt(ms) {
  let i = 0
  while (i + 1 < chapters.length && chapterStart(i + 1) <= ms) i++
  return i
}

export const skip = sec => (audio.currentTime = Math.max(0, audio.currentTime + sec))
export const toggle = () => (audio.paused ? audio.play() : audio.pause())
export const goChapter = d => { const n = index + d; if (n >= 0 && n < chapters.length) load(n).then(() => audio.play()) }
export function changeSpeed(d) {
  const at = SPEEDS.indexOf(audio.playbackRate)
  const next = SPEEDS[Math.min(SPEEDS.length - 1, Math.max(0, (at < 0 ? 1 : at) + d))]
  audio.playbackRate = next
  $('#p-speed').value = next
  saveSetting('playbackSpeed', next)
}

function tick() {
  if (!ab) return
  const ms = bookMs()
  followAt(ms)
  if (!perFile()) {
    const i = chapterAt(ms)
    if (i !== index) { index = i; $('#p-chapters').value = i; $('#p-chapter').textContent = chapters[i].title; if (sleepAtChapterEnd) { audio.pause(); sleepAtChapterEnd = false; $('#p-sleep').value = '0' } }
  }
  const total = perFile() ? chapters[index].durationMs || audio.duration * 1000 : chapterEnd(index) - chapterStart(index)
  const within = perFile() ? audio.currentTime * 1000 : ms - chapterStart(index)
  $('#p-seek').value = total ? Math.round((within / total) * 1000) : 0
  $('#p-time').textContent = `${clock(within)} / ${clock(total)}`
  if (ab.id && Date.now() - lastSave > 5000) {
    lastSave = Date.now()
    call('set_audio_progress', { audiobookId: ab.id, chapter: index, positionMs: Math.round(perFile() ? audio.currentTime * 1000 : ms) })
    call('set_progress', { id: book.id, locator: '', total: Math.min(1, ms / (ab.duration_ms || 1)) })
  }
}

function setSleep(v) {
  clearTimeout(sleepTimer)
  sleepAtChapterEnd = v === 'end'
  if (v !== '0' && v !== 'end') sleepTimer = setTimeout(() => { audio.pause(); $('#p-sleep').value = '0'; toast('Sleep timer: paused.') }, Number(v) * 60000)
}

function updateSession() {
  if (!('mediaSession' in navigator)) return
  navigator.mediaSession.metadata = new MediaMetadata({ title: chapters[index].title, album: book.title, artist: book.author })
  const h = navigator.mediaSession.setActionHandler.bind(navigator.mediaSession)
  h('play', () => audio.play()); h('pause', () => audio.pause())
  h('previoustrack', () => goChapter(-1)); h('nexttrack', () => goChapter(1))
  h('seekbackward', () => skip(-15)); h('seekforward', () => skip(30))
}

export function initPlayer() {
  $('#p-speed').replaceChildren(...SPEEDS.map(s => el('option', { value: s, textContent: s + '×' })))
  $('#p-speed').value = state.settings.playbackSpeed || 1
  $('#p-speed').onchange = e => { audio.playbackRate = Number(e.target.value); saveSetting('playbackSpeed', Number(e.target.value)) }
  $('#p-play').onclick = toggle
  $('#p-back').onclick = () => skip(-15)
  $('#p-fwd').onclick = () => skip(30)
  $('#p-prev').onclick = () => goChapter(-1)
  $('#p-next').onclick = () => goChapter(1)
  $('#p-chapters').onchange = e => load(Number(e.target.value)).then(() => audio.play())
  $('#p-sleep').onchange = e => setSleep(e.target.value)
  $('#p-seek').oninput = e => {
    const total = perFile() ? audio.duration * 1000 : chapterEnd(index) - chapterStart(index)
    audio.currentTime = ((perFile() ? 0 : chapterStart(index)) + (e.target.value / 1000) * total) / 1000
  }
  $('#p-follow').onclick = toggleFollow
  $('#p-bookmark').onclick = addAudioBookmark
  $('#p-close').onclick = () => { audio.pause(); $('#follow').hidden = true; $('#player').hidden = true; document.body.classList.remove('playing') }
  audio.addEventListener('timeupdate', tick)
  audio.addEventListener('play', () => ($('#p-play').textContent = 'Pause'))
  audio.addEventListener('pause', () => ($('#p-play').textContent = 'Play'))
  audio.addEventListener('ended', () => { if (perFile() && index + 1 < chapters.length) goChapter(1) })
  audio.addEventListener('error', () => toast('This audio file could not be played.', true))
}
