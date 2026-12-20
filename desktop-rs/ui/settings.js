// The Settings screen: a list of sections on the left, the chosen one on the right. The voice engine lives under Voices & engine.
import { restyleReader } from './reader.js'
import { THEMES } from './reader-style.js'
import { show } from './app.js'
import { $, call, el, state, saveSetting, toast, listen, dialog } from './api.js'
import { loadLibrary } from './library.js'
import { featureCard } from './features.js'
import { LANGUAGES, pick, setLanguage } from './i18n.js'

export function field(label, input, hint) {
  return el('label', { className: hint ? 'col' : '' }, el('span', { textContent: label }), input, hint ? el('p', { className: 'hint', textContent: hint }) : null)
}
const set = (key, parse = v => v) => e => saveSetting(key, parse(e.target.type === 'checkbox' ? e.target.checked : e.target.value))
const num = (key, min, max) => el('input', { type: 'number', min, max, value: state.settings[key], onchange: set(key, Number) })
export const group = (title, ...kids) => el('fieldset', {}, el('legend', { textContent: title }), ...kids)

async function enginePart() {
  const s = state.settings, info = state.info
  const parts = [group('Kokoro voice engine', el('p', { className: 'hint', textContent: 'Kokoro voices come from a server or from this computer. Which voice reads each language is set on the Voices screen.' }),
    field('Books at once', num('booksAtOnce', 1, 8), 'How many books the processor (or a server) makes at the same time. The graphics card engines have their own settings below.'))]

  const status = el('span', { className: 'muted' })
  const token = el('input', { type: 'password', placeholder: info.token_is_automatic ? 'Made by this app. Paste your own to replace it.' : info.has_token ? 'Saved. Paste another to replace it.' : 'Leave empty: the app asks the server for one', onchange: async e => { await call('set_token', { token: e.target.value }); info.has_token = !!e.target.value; info.token_is_automatic = false; toast(e.target.value ? 'Token saved.' : 'Token removed. The app will ask the server for a new one.') } })
  const test = el('button', { type: 'button', textContent: 'Test connection', onclick: async () => {
    status.textContent = 'Checking…'
    const r = await call('server_check', { url: s.serverUrl })
    status.textContent = r.ok ? `Works (${r.ms} ms).` : `Not working: ${r.error}. Check the address and token.`
  } })
  parts.push(group('Server', field('Address', el('input', { value: s.serverUrl, onchange: set('serverUrl') })), field('Token', token),
    field('Requests at once', num('remoteParallel', 1, 16), 'The most requests sent to the server together, across all books.'), el('div', { className: 'row' }, test, status)))
  if (!info.local_kokoro) {
    parts.push(group('Built-in Kokoro', el('p', { textContent: 'This build of Kikiyomu does not include the built-in voice. Use a server, or build with the local-kokoro feature (see docs/RUNNING.md).' })))
  } else {
    const st = await call('kokoro_status')
    const all = (await call('features')) ?? { features: [] }, list = all.features
    const [voice, full, pack, vulkan] = ['kokoro', 'kokoro-full', 'cuda', 'vulkan'].map(id => list.find(f => f.id === id))
    const { lanes, devices } = (await call('lanes')) ?? { lanes: [], devices: [] }
    const cores = el('input', { type: 'number', min: 1, max: info.cores, value: s.localCores || Math.max(1, info.cores - 2), onchange: set('localCores', Number) })
    const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`
    const split = el('span', { className: 'muted', textContent: `Now: ${plural(s.desktopWorkers, 'voice', 'voices')} at once, ${plural(s.desktopThreads, 'thread', 'threads')} each.` })
    const bench = el('button', { type: 'button', textContent: 'Find the fastest setup', disabled: !st.installed, onclick: async () => {
      bench.disabled = true; split.textContent = 'Testing… this takes a minute.'
      const r = await call('kokoro_benchmark', { cores: Number(cores.value) })
      bench.disabled = false
      if (r) { await saveSetting('desktopWorkers', r.workers); await saveSetting('desktopThreads', r.threads); split.textContent = `Fastest: ${plural(r.workers, 'voice', 'voices')} at once, ${plural(r.threads, 'thread', 'threads')} each. Saved.` }
    } })
    // The engine used when a book does not say: it also sets the processor/NVIDIA choice for voices that name no lane.
    const usual = s.defaultLane || s.localDevice || 'cpu'
    const device = el('select', { onchange: async e => { await saveSetting('defaultLane', e.target.value); if (e.target.value !== 'vulkan') await saveSetting('localDevice', e.target.value) } },
      ...lanes.filter(l => l.available || l.id === 'cpu').map(l => el('option', { value: l.id, textContent: l.name, selected: l.id === usual })))
    const gpuPick = el('select', { onchange: set('vulkanDevice', Number) },
      ...devices.map(d => el('option', { value: d.index, textContent: `${d.name} (${d.integrated ? 'built-in' : 'separate card'})`, selected: d.index === Number(s.vulkanDevice) })))
    parts.push(group('Built-in Kokoro', voice ? featureCard(voice, { checkbox: false, button: true, onInstalled: redraw }) : null, pack ? featureCard(pack, { checkbox: false, button: true, onInstalled: redraw }) : null, full ? featureCard(full, { checkbox: false, button: true, onInstalled: redraw }) : null,
      vulkan ? featureCard(vulkan, { checkbox: false, button: true, onInstalled: redraw }) : null,
      all.other_gpus?.length && !vulkan?.installed ? el('div', { className: 'card-note' }, el('b', { textContent: `AMD or Intel graphics found: ${all.other_gpus.join(', ')}` }), el('p', { className: 'hint', textContent: 'The Vulkan voice engine above can use them. We have only tested it on an NVIDIA card, so it is not proven on AMD or Intel yet.' })) : null,
      field('Default engine', device, 'What Make audiobook starts with, and what Resume uses. Each book can choose its own, and books on different engines are made at the same time. If an engine cannot be used you are told why.'),
      devices.length > 1 ? field('Graphics card for Vulkan', gpuPick, 'Vulkan uses one card at a time.') : null,
      vulkan?.installed ? field('Books at once on the Vulkan card', num('booksAtOnceVulkan', 1, 8)) : null,
      pack?.installed ? field('Books at once on the NVIDIA card', num('booksAtOnceCuda', 1, 8)) : null,
      field(`Processor cores to use (this computer has ${info.cores})`, cores), el('div', { className: 'row' }, bench, split),
      field('Voices at once', num('desktopWorkers', 1, 16)), field('Threads per voice', num('desktopThreads', 1, 32))))
  }
  return parts
}

const SECTIONS = ['Voices & engine', 'Features', 'Audio and stories', 'Dictionaries', 'Appearance', 'Library folder', 'Backup', 'About']
let section = SECTIONS[0]

export const redraw = () => drawSettings()

export async function drawSettings() {
  $('#settings-nav').replaceChildren(...SECTIONS.map(name => el('button', { type: 'button', textContent: name, ariaCurrent: String(name === section), onclick: () => { section = name; drawSettings() } })))
  $('#settings-form').replaceChildren(...(await BUILD[section]()))
}

const BUILD = {
  'Voices & engine': enginePart,
  async Features() {
    const features = ((await call('features')) ?? { features: [] }).features
    return [group('Features', ...features.map(f => featureCard(f, { checkbox: false, button: true, onInstalled: redraw })), el('p', { className: 'hint', textContent: 'Anything you leave off stays off. Press Install on a feature to add it.' }))]
  },
  async 'Audio and stories'() {
    const s = state.settings
    return [group('Audio', field('Resume unfinished audiobooks when the app starts', el('input', { type: 'checkbox', checked: !!s.resumeOnStart, onchange: set('resumeOnStart') }), 'Off by default: after closing the app, unfinished books wait in the Queue as Paused until you press Resume.'), field('Quality (kbit/s)', num('bitrateKbps', 24, 192)), field('Pause between sentences (ms)', num('sentencePauseMs', 0, 3000)),
      field('Pause between paragraphs (ms)', num('paragraphPauseMs', 0, 5000)), field('Pause between chapters (ms)', num('chapterPauseMs', 0, 10000))),
    group('Web stories', field('Allow adult works on AO3', el('input', { type: 'checkbox', checked: s.ao3Adult, onchange: set('ao3Adult') })),
      field('Allow adult stories on Syosetu', el('input', { type: 'checkbox', checked: s.syosetuAdult, onchange: set('syosetuAdult') })),
      field('Keep author notes in the book', el('input', { type: 'checkbox', checked: !!s.includeAuthorNotes, onchange: set('includeAuthorNotes') })),
      field('Look for new chapters of followed stories', el('input', { type: 'checkbox', checked: s.updateChecks, onchange: set('updateChecks') })),
      field('How often (hours)', num('updateIntervalHours', 1, 720)))]
  },
  async Dictionaries() {
    return [group('Dictionaries', el('p', { className: 'hint', textContent: 'Look-ups in the reader use the dictionaries you have added. Everything is read from files on this computer, so look-ups work offline.' }),
      el('div', { className: 'row' }, el('button', { type: 'button', textContent: 'Manage dictionaries', onclick: () => show('words') })))]
  },
  async Appearance() {
    const s = state.settings
    const theme = el('select', { onchange: e => { saveSetting('appTheme', e.target.value); applyTheme() } },
      ...['system', 'light', 'dark'].map(v => el('option', { value: v, selected: s.appTheme === v, textContent: { system: 'System default', light: 'Light', dark: 'Dark' }[v] })))
    const cards = el('div', { className: 'themes' }, ...Object.entries(THEMES).map(([id, t]) => el('button', { type: 'button', ariaPressed: String(s.readerTheme === id), style: `background:${t.bg};color:${t.fg}`,
      onclick: async () => { await saveSetting('readerTheme', id); restyleReader(); drawSettings() } }, t.label, el('i', { textContent: 'The quick brown fox' }))))
    const language = el('select', { onchange: async e => { await saveSetting('language', e.target.value); await setLanguage(pick(e.target.value, navigator.languages)) } },
      el('option', { value: 'system', selected: !s.language || s.language === 'system', textContent: 'System default' }), ...Object.entries(LANGUAGES).map(([k, v]) => el('option', { value: k, selected: s.language === k, textContent: v })))
    return [group('The app', field('Language', language), field('Colours', theme)), group('Book pages', el('p', { className: 'hint', textContent: 'The colours of the page when you read. Text size and page turning are under Aa in the reader.' }), cards,
      el('div', { className: 'row' }, el('button', { type: 'button', textContent: 'Follow the app colours', ariaPressed: String(!THEMES[s.readerTheme]), onclick: async () => { await saveSetting('readerTheme', 'app'); restyleReader(); drawSettings() } })))]
  },
  async 'Library folder'() {
    const move = async () => {
      const to = await dialog.open({ directory: true, title: 'Pick an empty folder for the library' })
      if (!to) return
      $('#moving-bar').value = 0; $('#moving').showModal()
      const un = await listen('move-progress', e => { $('#moving-bar').max = e.payload.total || 1; $('#moving-bar').value = e.payload.done; $('#moving-text').textContent = `${Math.round(e.payload.done / 1e6)} MB of ${Math.round(e.payload.total / 1e6)} MB` })
      const old = await call('move_library', { to })
      un(); $('#moving').close()
      state.info.library = old ? to : state.info.library
      if (!old) return drawSettings()
      toast('Library moved.')
      await loadLibrary(); drawSettings()
      if (await dialog.ask(`Your library now lives in ${to}.\n\nDelete the old copy in ${old}? It is no longer used.`, { title: 'Delete the old copy?', kind: 'warning' })) { if ((await call('delete_old_library', { path: old })) === null) toast('Old copy deleted.') }
    }
    const pick = async () => { const p = await dialog.open({ directory: true, title: 'Library folder' }); if (p && (await call('open_library', { path: p })) === null) { state.info.library = p; await loadLibrary(); drawSettings() } }
    const folders = (await call('audio_folders')) ?? []
    return [group('Library folder', el('p', { textContent: state.info.library }),
      state.info.library_fallback ? el('p', { className: 'hint', textContent: 'The program folder cannot be written, so your library is in Documents. Change it below if you like.' }) : null,
      el('p', { className: 'hint', textContent: 'Library, settings, books and audiobooks. Works with the phone app.' }),
      el('div', { className: 'row' },
        el('button', { type: 'button', textContent: 'Open', onclick: () => call('reveal_library') }),
        el('button', { type: 'button', textContent: 'Change…', title: 'Copies everything to an empty folder you pick, then switches to it.', onclick: move }),
        el('button', { type: 'button', textContent: 'Use an existing library…', title: 'Opens a library folder that is already filled, including one from the phone app.', onclick: pick }))),
    group('Folders', el('p', { className: 'hint', textContent: 'Extra audio folders. Kikiyomu lists the audiobooks it finds in them and leaves the files where they are. Removing a folder only stops watching it; nothing is deleted.' }),
      ...(folders.length ? folders.map(f => el('div', { className: 'row' }, el('span', { className: 'grow', textContent: f }),
        el('button', { type: 'button', textContent: 'Remove', onclick: async () => { if ((await call('remove_audio_folder', { path: f })) === null) drawSettings() } })))
        : [el('p', { className: 'muted', textContent: 'No extra folders.' })]),
      el('div', { className: 'row' }, el('button', { type: 'button', textContent: 'Add folder…', onclick: async () => {
        const p = await dialog.open({ directory: true, title: 'Folder with audiobooks' })
        const r = p && (await call('add_audio_folder', { path: p }))
        if (r) { toast(r.imported ? `${r.imported} audiobooks added.` : 'Folder added. No new audiobooks in it yet.'); await loadLibrary(); drawSettings() }
      } })))]
  },
  async Backup() {
    const pw = el('input', { type: 'password', placeholder: 'Password (optional)' })
    return [group('Backup', el('p', { className: 'hint', textContent: 'A backup holds your library database, settings, books and audiobooks. Add a password to encrypt it.' }), pw,
      el('div', { className: 'row' },
        el('button', { type: 'button', textContent: 'Make backup', onclick: async () => { const f = await call('export_backup', { books: true, audiobooks: true, password: pw.value || null }); if (f) toast('Saved ' + f) } }),
        el('button', { type: 'button', textContent: 'Restore: add to this library…', title: 'Keeps what you have. Takes the furthest reading position and adds books and notes you are missing.', onclick: () => restore(pw.value, true) }),
        el('button', { type: 'button', className: 'danger', textContent: 'Restore: replace this library…', onclick: () => restore(pw.value, false) })))]
  },
  async About() {
    return [group('About', el('p', { textContent: `Kikiyomu ${state.info.version ?? ''}` }), el('p', { className: 'hint', textContent: 'Turns books into audiobooks. Your books and audio stay on this computer.' }),
      el('div', { className: 'row' }, el('button', { type: 'button', textContent: 'Keyboard shortcuts', onclick: () => $('#shortcuts').showModal() })))]
  },
}

async function restore(password, merge) {
  const file = await dialog.open({ filters: [{ name: 'Backup', extensions: ['bhbackup', 'zip'] }] })
  if (!file) return
  if (merge) {
    const r = await call('merge_backup', { file, password: password || null })
    if (!r) return
    toast(`${r.added} books added, ${r.matched} already here${r.missing ? `, ${r.missing} skipped because their files are not in the backup` : ''}.`)
  } else {
    if (!(await dialog.ask('Everything in this library is replaced by the backup. Continue?', { title: 'Replace library', kind: 'warning' }))) return
    if ((await call('restore_backup', { file, password: password || null })) !== null) return
    toast('Backup restored.')
  }
  state.settings = await call('settings')
  await loadLibrary()
}

export function applyTheme() {
  const t = state.settings.appTheme
  if (t === 'light' || t === 'dark') document.documentElement.dataset.theme = t
  else document.documentElement.dataset.theme = matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light'
  restyleReader()
}
