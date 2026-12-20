// Installing the extras (ffmpeg, the built-in voice): one place that talks to the program, used by the first-run screen,
// Settings and the "install it now?" prompt.
import { $, call, el, listen, dialog, saveSetting } from './api.js'

const mb = n => (n / 1e6).toFixed(n < 1e7 ? 1 : 0)

/** Installs one feature. `show(text, done, total)` is called as it goes. Resolves to true, or false when it failed or was cancelled. */
export async function installFeature(id, show) {
  let t0 = Date.now()
  const un = await listen('feature-progress', e => {
    if (e.payload.id !== id) return
    const { done, total } = e.payload
    const speed = done / Math.max(1, (Date.now() - t0) / 1000)
    show(`${mb(done)} of ${total ? mb(total) : '?'} MB · ${mb(speed)} MB/s`, done, total)
  })
  show('Starting…', 0, 0)
  const used = await call('install_feature', { id })
  un()
  if (used === undefined) { show('Not installed. Press Install to try again; a stopped download carries on where it stopped.', 0, 0); return false }
  show(used > 0 ? 'Installed, using the backup download link.' : 'Installed.', 1, 1)
  return true
}

/** One feature as a card: a checkbox (or a badge when it is already installed), text, and room for progress. */
export function featureCard(f, { checkbox = true, button = false, onInstalled = null } = {}) {
  const box = el('input', { type: 'checkbox', checked: f.default_on && !f.installed && f.installable, disabled: f.installed || !f.installable, id: 'feat-' + f.id })
  const bar = el('progress', { hidden: true, max: 1, value: 0 })
  const status = el('div', { className: 'muted' })
  const cancel = el('button', { type: 'button', textContent: 'Cancel', hidden: true, onclick: () => call('cancel_install') })
  const badge = el('span', { className: 'badge-pill ' + (f.installed ? 'ok' : ''), textContent: f.installed ? 'Installed' : f.installable ? 'Not installed' : 'Not available yet' })
  const size = f.size_mb ? el('span', { className: 'muted', textContent: ` · ${f.size_mb >= 1000 ? (f.size_mb / 1000).toFixed(1) + ' GB' : f.size_mb + ' MB'}${f.from_installer ? ' (already downloaded with the installer)' : ''}` }) : null
  const restart = el('button', { type: 'button', className: 'primary', textContent: 'Restart Kikiyomu to start using it', hidden: !(f.installed && f.restart), onclick: () => call('restart_app') })
  const go = button && !f.installed && f.installable ? el('button', { type: 'button', className: 'primary', textContent: 'Install', onclick: () => card.install() }) : null
  const card = el('div', { className: 'feature' },
    checkbox ? el('label', { className: 'feature-check' }, box) : null,
    el('div', { className: 'grow' }, el('label', { htmlFor: box.id }, el('b', { textContent: f.label })), ' ', badge, size,
      el('div', { className: 'muted', textContent: f.description }), f.note ? el('div', { className: f.installable ? 'muted' : 'warn', textContent: f.note }) : null, bar, status, cancel, restart), go)
  /** Runs the install for this card and updates its badge. */
  card.install = async () => {
    bar.hidden = cancel.hidden = false
    if (go) go.hidden = true
    const show = (text, done, total) => { status.textContent = text; bar.max = total || 1; bar.value = done }
    let ok = await installFeature(f.id, show)
    // The graphics card is only fast with the full-quality model, so it comes along.
    if (ok && f.id === 'cuda') {
      const { features } = await call('features')
      if (!features.find(x => x.id === 'kokoro-full')?.installed) ok = await installFeature('kokoro-full', show)
      if (ok) { await saveSetting('localDevice', 'cuda'); restart.hidden = false; status.textContent = 'Installed. Restart Kikiyomu to start using the graphics card.' }
    }
    cancel.hidden = true
    if (go) go.hidden = ok
    if (ok) { badge.textContent = 'Installed'; badge.className = 'badge-pill ok'; box.checked = box.disabled = true; f.installed = true; onInstalled?.() }
    return ok
  }
  card.wanted = () => box.checked && !f.installed
  card.feature = f
  return card
}

/**
 * Makes sure what an action needs is installed. Asks first. Resolves to true when everything is in place.
 * `ids` come from the program, for example ["ffmpeg", "kokoro"].
 */
export async function ensureFeatures(ids, why) {
  if (!ids.length) return true
  const { features } = await call('features')
  const needed = features.filter(f => ids.includes(f.id))
  const total = needed.reduce((n, f) => n + f.size_mb, 0)
  const names = needed.map(f => f.label).join(' and ')
  if (!(await dialog.ask(`${why} needs: ${names} (${total} MB). Install now?`, { title: 'Install what is missing?', kind: 'info', okLabel: 'Install', cancelLabel: 'Not now' }))) return false
  const body = el('div', {})
  const cards = needed.map(f => featureCard(f, { checkbox: false }))
  body.append(...cards)
  $('#installing-body').replaceChildren(body)
  $('#installing').showModal()
  let ok = true
  for (const c of cards) { if (!(await c.install())) { ok = false; break } }
  if (ok) $('#installing').close()
  else $('#installing-close').hidden = false
  return ok
}
