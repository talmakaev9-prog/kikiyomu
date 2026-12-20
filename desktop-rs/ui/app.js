// Starts the app, switches screens, and handles keyboard shortcuts and drag-and-drop.
import { pick, setLanguage } from './i18n.js'
import { $, call, state, listen, dialog, toast } from './api.js'
import { initLibrary, loadLibrary, importPaths, scanFolders } from './library.js'
import { initPlayer, toggle, skip, goChapter, changeSpeed, isPlaying, addAudioBookmark, toggleText } from './player.js'
import { initQueue, loadQueue } from './queue.js'
import { runSetup } from './setup.js'
import { drawSettings, applyTheme } from './settings.js'
import { initEngine, refreshEngine } from './engine.js'
import { drawVoices } from './voices.js'
import { drawWords } from './words.js'
import { drawStories, initStories } from './stories.js'
import { page, turnSide, reading, bookmark, initReader, toggleToc, toggleLook } from './reader.js'

const screens = { library: loadLibrary, queue: loadQueue, voices: drawVoices, words: drawWords, stories: drawStories, settings: drawSettings, book: null, reader: null }
let current = 'library'

export function show(name) {
  current = name
  document.body.classList.toggle('reading', name === 'reader')
  document.querySelectorAll('.view').forEach(v => (v.hidden = v.id !== 'view-' + name))
  document.querySelectorAll('#sidebar [data-view]').forEach(b => b.classList.toggle('active', b.dataset.view === (name === 'book' || name === 'reader' ? 'library' : name)))
  screens[name]?.()
  if (name !== 'reader') refreshEngine(name === 'settings')
}

const back = () => show(current === 'reader' ? 'book' : 'library')

function keys(e) {
  const typing = ['INPUT', 'SELECT', 'TEXTAREA'].includes(e.target.tagName)
  if (e.ctrlKey && '123456'.includes(e.key)) { e.preventDefault(); return show(['library', 'queue', 'voices', 'words', 'stories', 'settings'][e.key - 1]) }
  if (e.ctrlKey && e.key.toLowerCase() === 'o') { e.preventDefault(); return $('#add-files').click() }
  if (typing) { if (e.key === 'Escape') e.target.blur(); return }
  if (e.key === '/') { e.preventDefault(); show('library'); return $('#search').focus() }
  if (e.key === '?') return $('#shortcuts').showModal()
  if (e.key === 'Escape') return back()
  if (e.key === 't' && isPlaying()) return toggleText()
  if (e.key === 'b') return reading() ? bookmark() : isPlaying() && addAudioBookmark()
  if (e.key === '[') return changeSpeed(-1)
  if (e.key === ']') return changeSpeed(1)
  if (reading()) {
    const turn = { PageDown: 1, PageUp: -1, ' ': e.shiftKey ? -1 : 1 }[e.key]
    if (turn) { e.preventDefault(); return page(turn) }
    if (e.key === 'c') return toggleToc()
    if (e.key === 'a') return toggleLook()
  }
  if (e.key === ' ' && isPlaying()) { e.preventDefault(); return toggle() }
  if (e.key === 'ArrowLeft' || e.key === 'ArrowRight') {
    const dir = e.key === 'ArrowRight' ? 1 : -1
    if (reading()) return turnSide(dir)
    if (isPlaying()) return e.shiftKey ? goChapter(dir) : skip(dir > 0 ? 30 : -15)
  }
}

async function start() {
  state.info = await call('startup')
  if (!state.info?.library) {
    // The default folder could not be opened: ask for one.
    toast('Choose a folder for your library.')
    const p = await dialog.open({ directory: true, title: 'Library folder' })
    if (!p || (await call('open_library', { path: p })) !== null) return
    state.info.library = p
  }
  state.settings = await call('settings')
  applyTheme()
  await setLanguage(pick(state.settings.language, navigator.languages))
  await runSetup()
  initLibrary(); initPlayer(); initQueue(); initReader(); initStories(); initEngine()
  document.querySelectorAll('#sidebar [data-view]').forEach(b => (b.onclick = () => show(b.dataset.view)))
  document.querySelectorAll('.back').forEach(b => (b.onclick = back))
  document.querySelectorAll('#first-run a').forEach(a => (a.onclick = e => { e.preventDefault(); show(a.hash.slice(1)) }))
  await listen('notice', e => toast(e.payload, true))
  $('#moving-cancel').onclick = () => call('cancel_move')
  $('#moving').addEventListener('cancel', e => e.preventDefault())
  $('#help').onclick = () => $('#shortcuts').showModal()
  addEventListener('keydown', keys)
  await listen('tauri://drag-enter', () => ($('#drop').hidden = false))
  await listen('tauri://drag-leave', () => ($('#drop').hidden = true))
  await listen('tauri://drag-drop', e => { $('#drop').hidden = true; importPaths(e.payload.paths) })
  show('library')
  scanFolders()
}

start()
