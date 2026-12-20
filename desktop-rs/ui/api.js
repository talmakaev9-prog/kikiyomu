// Thin wrappers over the Tauri bridge, plus the small helpers every screen uses.
const { invoke, convertFileSrc } = window.__TAURI__.core
const { listen } = window.__TAURI__.event
const dialog = window.__TAURI__.dialog

export const $ = (sel, root = document) => root.querySelector(sel)
export const url = path => convertFileSrc(path)
export { listen, dialog }

/** Calls a Rust command; on failure shows the message and returns undefined. */
export async function call(cmd, args) {
  try { return await invoke(cmd, args) } catch (e) { toast(String(e), true) }
}

let toastTimer
export function toast(msg, isError = false) {
  const t = $('#toast')
  t.textContent = msg
  t.className = isError ? 'error' : ''
  t.hidden = false
  clearTimeout(toastTimer)
  toastTimer = setTimeout(() => (t.hidden = true), isError ? 8000 : 3500)
}

export function el(tag, props = {}, ...kids) {
  const e = Object.assign(document.createElement(tag), props)
  e.append(...kids.filter(k => k != null))
  return e
}

export const clock = ms => {
  const s = Math.max(0, Math.floor(ms / 1000))
  const h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60, r = s % 60
  return (h ? h + ':' + String(m).padStart(2, '0') : m) + ':' + String(r).padStart(2, '0')
}

export const state = { info: null, settings: {}, books: [] }

export async function saveSetting(key, value) {
  state.settings[key] = value
  await call('set_setting', { key, value })
}

/** Asks for a line of text in a small dialog; resolves to the text, or null when cancelled. */
export function askText(title, initial = '') {
  const d = $('#ask')
  $('#ask-title').textContent = title
  $('#ask-text').value = initial
  d.showModal()
  $('#ask-text').focus()
  return new Promise(res => d.addEventListener('close', () => res(d.returnValue === 'ok' ? $('#ask-text').value : null), { once: true }))
}
