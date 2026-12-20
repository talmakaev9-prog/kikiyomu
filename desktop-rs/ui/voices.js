// The Voices screen: which voice reads each language, the saved voices, and other voice providers.
import { $, call, el, state, toast, url, dialog, askText } from './api.js'
import { field, group } from './settings.js'
import { installFeature } from './features.js'
import { HELP } from './voice-help.js'

const LANGS = { en: 'English', ja: 'Japanese', zh: 'Chinese', es: 'Spanish', fr: 'French', it: 'Italian', pt: 'Portuguese', hi: 'Hindi' }
const ENGINES = { 'kokoro-remote': 'Kokoro server', 'kokoro-local': 'Built-in Kokoro' }

let sample = null

/** The "How to make a voice" card: a closed details element, so it takes no room until opened. */
function helpCard() {
  return el('details', { className: 'help' }, el('summary', { textContent: HELP.title }), el('p', { textContent: HELP.intro }),
    el('ol', {}, ...HELP.steps.map(t => el('li', { textContent: t }))),
    ...HELP.sections.flatMap(([h, t]) => [el('h4', { textContent: h }), el('p', { textContent: t })]),
    el('h4', { textContent: 'Examples' }), el('ul', {}, ...HELP.examples.map(([n, t]) => el('li', {}, el('b', { textContent: n + ': ' }), t))))
}

/** Plays a sample made by the engine. Returns false when it could not be made (the reason is already shown). */
async function play(path) {
  if (!path) return false
  sample?.pause()
  sample = new Audio(url(path))
  await sample.play().catch(() => toast('The sample could not be played.'))
  return true
}

/** A Preview button: `make` returns the path of the sample. The label shows that it is working. */
function previewButton(make) {
  const b = el('button', { type: 'button', textContent: 'Preview' })
  b.onclick = async () => { b.disabled = true; b.textContent = 'Speaking…'; await play(await make()); b.disabled = false; b.textContent = 'Preview' }
  return b
}

export async function drawVoices() {
  window.__TAURI__.core.invoke('warm_preview').catch(() => {}) // loads the voice model while the screen is read, quietly
  const [{ profiles, defaults, custom, starters, voices, genres }, prov, piper] = await Promise.all([call('profiles'), call('providers'), call('piper_voices')])
  if (!profiles) return
  for (const p of piper ?? []) LANGS[p.lang] ??= p.english
  const engineName = id => ENGINES[id] ?? prov.list.find(p => p.engine === id)?.name ?? 'Removed provider'
  const redraw = () => drawVoices()
  const plain = v => v.split(':').pop()
  const info = v => voices.find(x => x.name === plain(v))
  const about = p => [info(p.voice) ? `${info(p.voice).accent} ${info(p.voice).who}`.trim() : p.voice, LANGS[p.lang] ?? p.lang, engineName(p.engine), p.speed !== 1 ? `${p.speed}x` : ''].filter(Boolean).join(' · ')
  const preview = p => previewButton(() => call('preview_profile', { id: p.id }))

  const perLanguage = group('Who reads each language', el('p', { className: 'hint', textContent: 'A book is read with the voice chosen for its language.' }),
    ...Object.entries(LANGS).map(([lang, name]) => {
      const mine = profiles.filter(p => p.lang === lang)
      if (!mine.length) return null
      const pick = el('select', { onchange: e => call('set_default_profile', { lang, id: Number(e.target.value) }).then(() => toast(`${name} voice saved.`)) },
        ...mine.map(p => el('option', { value: p.id, textContent: `${p.name} (${engineName(p.engine)})`, selected: defaults[lang] === p.id })))
      return field(name, el('div', { className: 'row' }, pick, previewButton(() => call('preview_profile', { id: Number(pick.value) }))))
    }))

  const isStarter = p => starters.includes(plain(p.voice)) && !custom[p.id]
  const row = (p, ...buttons) => el('div', { className: 'row voice' }, el('div', { className: 'grow' }, el('b', { textContent: p.name }), el('div', { className: 'muted', textContent: about(p) })), preview(p), ...buttons)
  const starterBox = group('Default voices', el('p', { className: 'hint', textContent: `${starters.length} voices to start with: four British and four American (women and men), French, Spanish, all five Japanese voices and Mandarin. More are in the full list below.` }),
    ...profiles.filter(isStarter).map(p => row(p)))

  const mine = profiles.filter(p => !isStarter(p))
  const del = p => el('button', { type: 'button', className: 'danger', textContent: 'Delete', onclick: async () => { if (await dialog.ask(`Delete the voice "${p.name}"?`, { title: 'Delete voice', kind: 'warning' })) { await call('delete_profile', { id: p.id }); redraw() } } })
  const copy = p => el('button', { type: 'button', textContent: 'Duplicate', onclick: async () => { const r = custom[p.id]; const draft = { ...p, id: 0, name: p.name + ' copy' }; if (r ? await call('save_custom_voice', { profile: draft, recipe: r }) : await call('save_profile', { profile: draft })) redraw() } })
  const rename = p => el('button', { type: 'button', textContent: 'Rename', onclick: async () => { const n = await askText('New name', p.name); if (n?.trim() && (await call('save_profile', { profile: { ...p, name: n.trim() } }))) redraw() } })
  const yours = group('Your voices', helpCard(), ...(mine.length ? mine.map(p => row(p, custom[p.id] ? el('button', { type: 'button', textContent: 'Edit', onclick: () => maker(box, { voices, prov, engineName, redraw }, p, custom[p.id]) }) : null, rename(p), copy(p), del(p)))
    : [el('p', { className: 'hint', textContent: 'None yet. Make a voice below, or add one from a provider.' })]),
    el('div', { className: 'row' }, el('button', { type: 'button', className: 'primary', textContent: 'Make a voice', onclick: () => maker(box, { voices, prov, engineName, redraw }) })))
  const box = el('div', {})
  $('#voices-form').replaceChildren(perLanguage, genreBox(genres, voices, profiles, redraw), starterBox, allVoices(voices, profiles, redraw), moreLanguages(piper ?? [], profiles, redraw), yours, box, group('Add a voice from a provider', addVoice(prov, engineName, redraw)), providers(prov, redraw))
}

/** The voice maker: blend Kokoro voices with a weight each, then speed, pitch, volume and pauses. Preview speaks it before it is saved. */
function maker(box, { voices, prov, engineName, redraw }, profile = null, recipe = null) {
  const name = el('input', { placeholder: 'My narrator', value: profile?.name ?? '' })
  const lang = el('select', {}, ...Object.entries(LANGS).map(([k, v]) => el('option', { value: k, textContent: v, selected: (profile?.lang ?? 'en') === k })))
  const engine = el('select', {}, ...[...Object.keys(ENGINES), ...prov.list.map(p => p.engine)].map(id => el('option', { value: id, textContent: engineName(id), selected: id === (profile?.engine ?? (state.info.local_kokoro ? 'kokoro-local' : 'kokoro-remote')) })))
  const parts = el('div', { className: 'form' })
  const slider = (min, max, step, value, fmt) => { const i = el('input', { type: 'range', min, max, step, value }); const o = el('output', { textContent: fmt(value) }); i.oninput = () => (o.textContent = fmt(i.value)); return [i, o] }
  const [speed, speedOut] = slider(0.5, 2, 0.05, profile?.speed ?? 1, v => `${Number(v).toFixed(2)}x`)
  const [pitch, pitchOut] = slider(-4, 4, 0.5, recipe?.pitch ?? 0, v => `${v > 0 ? '+' : ''}${v} semitones`)
  const [volume, volumeOut] = slider(0.25, 2, 0.05, recipe?.volume ?? 1, v => `${Math.round(v * 100)}%`)
  const pause = v => el('input', { type: 'number', min: 0, max: 10000, step: 50, placeholder: 'Default', value: v ?? '' })
  const [pSent, pPara, pChap] = [pause(profile?.sentence_ms), pause(profile?.paragraph_ms), pause(profile?.chapter_ms)]
  const hint = el('p', { className: 'hint' })

  const addPart = (voice = 'af_heart', weight = 1) => {
    const pick = el('select', {}, ...voices.map(v => el('option', { value: v.name, textContent: `${v.label} · ${v.accent} ${v.who} · ${LANGS[v.lang]}`, selected: v.name === voice })))
    const w = el('input', { type: 'range', min: 0, max: 10, step: 0.5, value: weight })
    const out = el('output', {})
    const r = el('div', { className: 'row part' }, pick, w, out, el('button', { type: 'button', textContent: 'Remove', onclick: () => { r.remove(); share() } }))
    r.pick = pick; r.w = w; r.out = out
    w.oninput = pick.onchange = share
    parts.append(r)
    share()
  }
  function share() {
    const rows = [...parts.children]
    const total = rows.reduce((n, r) => n + Number(r.w.value), 0)
    rows.forEach(r => (r.out.textContent = total ? `${Math.round((Number(r.w.value) / total) * 100)}%` : '0%'))
    hint.textContent = engine.value === 'kokoro-local' && rows.length > 1 ? 'The built-in voice speaks one voice at a time. Pick a Kokoro server above to blend voices.' : 'Weights are shares: they are made to add up to 100% when you save.'
  }
  engine.onchange = share
  ;(recipe?.parts ?? [[profile?.voice ? profile.voice.split(':').pop() : 'af_heart', 1]]).forEach(([v, w]) => addPart(v, Math.round(w * 10 * 2) / 2))

  const draft = () => ({ parts: [...parts.children].map(r => [r.pick.value, Number(r.w.value)]), pitch: Number(pitch.value), volume: Number(volume.value) })
  const ms = i => (i.value === '' ? null : Number(i.value))
  const close = () => box.replaceChildren()
  const save = el('button', { type: 'button', className: 'primary', textContent: 'Save voice', onclick: async () => {
    if (!name.value.trim()) return toast('Give the voice a name.')
    const p = { id: profile?.id ?? 0, name: name.value.trim(), engine: engine.value, voice: '', lang: lang.value, speed: Number(speed.value), sentence_ms: ms(pSent), paragraph_ms: ms(pPara), chapter_ms: ms(pChap) }
    if (await call('save_custom_voice', { profile: p, recipe: draft() })) { toast('Voice saved.'); redraw() }
  } })
  const live = previewButton(() => call('preview_draft', { engine: engine.value, lang: lang.value, speed: Number(speed.value), recipe: draft() }))

  box.replaceChildren(group(profile ? 'Edit voice' : 'Make a voice', helpCard(), field('Name', name), field('Language of the sample and the books', lang), field('Engine', engine),
    el('p', { className: 'hint', textContent: 'Voices in the blend' }), parts, hint, el('div', { className: 'row' }, el('button', { type: 'button', textContent: 'Add a voice to the blend', onclick: () => addPart('af_bella', 1) })),
    field('Speed', el('div', { className: 'row' }, speed, speedOut)), field('Pitch', el('div', { className: 'row' }, pitch, pitchOut)), field('Volume', el('div', { className: 'row' }, volume, volumeOut)),
    el('p', { className: 'hint', textContent: 'Pauses in milliseconds. Leave empty to use the setting for all voices.' }),
    field('After a sentence', pSent), field('After a paragraph', pPara), field('After a chapter', pChap),
    el('div', { className: 'row' }, live, save, el('button', { type: 'button', textContent: 'Cancel', onclick: close }))))
  box.scrollIntoView({ behavior: 'smooth' })
}

function addVoice(prov, engineName, redraw) {
  const name = el('input', { placeholder: 'My narrator' })
  const lang = el('select', {}, ...Object.entries(LANGS).map(([k, v]) => el('option', { value: k, textContent: v })))
  const engine = el('select', {}, ...[...Object.keys(ENGINES), ...prov.list.map(p => p.engine)].map(id => el('option', { value: id, textContent: engineName(id) })))
  const voice = el('input', { placeholder: 'af_heart' })
  voice.setAttribute('list', 'voice-names') // `list` is read-only as a property
  const names = el('datalist', { id: 'voice-names' })
  const speed = el('input', { type: 'number', min: 0.5, max: 2, step: 0.05, value: 1 })
  const load = el('button', { type: 'button', textContent: 'Load the voice list', onclick: async () => {
    const v = await call('engine_voices', { engine: engine.value })
    names.replaceChildren(...(v ?? []).map(x => el('option', { value: x })))
    toast(v?.length ? `${v.length} voices loaded. Type to search.` : 'This engine does not list its voices. Type the name.')
  } })
  const save = el('button', { type: 'button', className: 'primary', textContent: 'Save this voice', onclick: async () => {
    if (!name.value.trim()) return toast('Give the voice a name.')
    const ok = await call('save_profile', { profile: { name: name.value, engine: engine.value, voice: voice.value.trim(), lang: lang.value, speed: Number(speed.value) || 1, sentence_ms: null, paragraph_ms: null, chapter_ms: null } })
    if (ok) redraw()
  } })
  return el('div', {}, field('Name', name), field('Language', lang), field('Engine', engine),
    field('Voice', voice), names, el('div', { className: 'row' }, load), field('Speed', speed), el('div', { className: 'row' }, save))
}

function providers(prov, redraw) {
  const rows = prov.list.map(p => el('div', { className: 'row' },
    el('span', { textContent: `${p.name} · ${prov.kinds.find(k => k.id === p.kind)?.title ?? p.kind} · ${p.has_key ? 'key saved' : 'no key'}` }),
    el('button', { type: 'button', textContent: 'Set key', onclick: async () => { const { askText } = await import('./api.js'); const k = await askText('API key for ' + p.name); if (k !== null && (await call('set_provider_key', { id: p.id, key: k })) === null) { toast('Key saved.'); redraw() } } }),
    el('button', { type: 'button', className: 'danger', textContent: 'Remove', onclick: async () => { await call('remove_provider', { id: p.id }); redraw() } })))

  const kind = el('select', { onchange: () => drawFields() }, ...prov.kinds.map(k => el('option', { value: k.id, textContent: k.title })))
  const name = el('input', { placeholder: 'My provider' })
  const key = el('input', { type: 'password', placeholder: 'Optional for servers you run yourself' })
  const fields = el('div', { className: 'form' })
  let inputs = {}
  const drawFields = () => {
    const k = prov.kinds.find(x => x.id === kind.value)
    inputs = Object.fromEntries(k.fields.map(([f, , example]) => [f, el('input', { placeholder: example })]))
    fields.replaceChildren(el('p', { className: 'hint', textContent: k.blurb }), ...k.fields.map(([f, label]) => field(label, inputs[f])))
  }
  drawFields()
  const add = el('button', { type: 'button', className: 'primary', textContent: 'Add provider', onclick: async () => {
    if (!name.value.trim()) return toast('Give the provider a name.')
    const values = Object.fromEntries(Object.entries(inputs).map(([f, i]) => [f, i.value.trim()]).filter(([, v]) => v))
    if ((await call('add_provider', { kind: kind.value, name: name.value.trim(), fields: values, key: key.value })) != null) { toast('Provider added. Add a voice that uses it.'); redraw() }
  } })
  return group('Other voice providers', ...rows, el('details', {}, el('summary', { textContent: 'Add a provider' }), field('Type', kind), field('Name', name), fields, field('API key', key), el('div', { className: 'row' }, add)))
}

/** Preview and "Add" for a voice of the model that is not a profile yet. */
function voiceButtons(v, profiles, redraw) {
  const engine = state.info.local_kokoro ? 'kokoro-local' : 'kokoro-remote'
  const saved = profiles.some(p => p.voice.split(':').pop() === v.name)
  return [previewButton(() => call('preview_draft', { engine, lang: v.lang, speed: 1, recipe: { parts: [[v.name, 1]], pitch: 0, volume: 1 } })),
    saved ? el('span', { className: 'muted', textContent: 'In your list' }) : el('button', { type: 'button', textContent: 'Add', onclick: async () => {
      const voice = engine === 'kokoro-local' ? await call('local_voice', { name: v.name }) : v.name
      if (await call('save_profile', { profile: { name: v.label, engine, voice, lang: v.lang, speed: 1, sentence_ms: null, paragraph_ms: null, chapter_ms: null } })) { toast(`${v.label} added.`); redraw() }
    } })]
}

/** Every voice of the model, with search and filters. */
function allVoices(voices, profiles, redraw) {
  const search = el('input', { type: 'search', placeholder: 'Search by name' })
  const pick = (label, values) => el('select', {}, el('option', { value: '', textContent: label }), ...values.map(([v, t]) => el('option', { value: v, textContent: t })))
  const lang = pick('Any language', Object.entries(LANGS))
  const accent = pick('Any accent', [...new Set(voices.map(v => v.accent))].map(a => [a, a]))
  const who = pick('Women and men', [['woman', 'Women'], ['man', 'Men']])
  const list = el('div', {})
  const count = el('p', { className: 'hint' })
  const draw = () => {
    const q = search.value.trim().toLowerCase()
    const shown = voices.filter(v => (!q || v.name.includes(q) || v.label.toLowerCase().includes(q)) && (!lang.value || v.lang === lang.value) && (!accent.value || v.accent === accent.value) && (!who.value || v.who === who.value))
    count.textContent = `${shown.length} of ${voices.length} voices`
    list.replaceChildren(...shown.map(v => el('div', { className: 'row voice' }, el('div', { className: 'grow' }, el('b', { textContent: v.label }), el('div', { className: 'muted', textContent: `${LANGS[v.lang]} · ${v.accent} · ${v.who}` })), ...voiceButtons(v, profiles, redraw))))
  }
  ;[search, lang, accent, who].forEach(i => (i.oninput = draw))
  draw()
  return el('details', { className: 'card' }, el('summary', { textContent: `All ${voices.length} voices of the built-in model` }),
    el('p', { className: 'hint', textContent: 'English (US and UK) is what the model was mainly made for. The other languages are included; the built-in engine only has a dedicated text reader for English and Chinese, so check Japanese, Spanish, French, Hindi, Italian and Portuguese by ear before a whole book.' }),
    el('div', { className: 'row' }, search, lang, accent, who), count, list)
}

/** Which voices suit which kind of book. */
function genreBox(genres, voices, profiles, redraw) {
  const by = n => voices.find(v => v.name === n)
  return el('details', { className: 'card' }, el('summary', { textContent: 'Recommended voices by genre' }),
    ...genres.map(g => el('div', { className: 'genre' }, el('b', { textContent: g.name }), el('p', { className: 'muted', textContent: g.why }),
      ...g.voices.map(by).filter(Boolean).map(v => el('div', { className: 'row voice' }, el('b', { className: 'grow', textContent: `${v.label} · ${v.accent} ${v.who}` }), ...voiceButtons(v, profiles, redraw))))))
}

/** Voices for the languages Kokoro does not have (Piper): searchable by the language's own name, downloaded one at a time. */
function moreLanguages(list, profiles, redraw) {
  const search = el('input', { type: 'search', placeholder: 'Search a language' })
  const box = el('div', {})
  const draw = () => {
    const q = search.value.trim().toLowerCase()
    box.replaceChildren(...list.filter(p => !q || p.native.toLowerCase().includes(q) || p.english.toLowerCase().includes(q)).map(p => {
      const profile = profiles.find(x => x.engine === `piper-${p.lang}`)
      const status = el('span', { className: 'muted' })
      const install = el('button', { type: 'button', textContent: `Download (${p.size_mb} MB)`, onclick: async () => {
        install.disabled = true
        if (await installFeature(`piper-${p.lang}`, t => (status.textContent = t))) { toast(`${p.native} voice added.`); redraw() } else install.disabled = false
      } })
      return el('div', { className: 'row voice' }, el('div', { className: 'grow' }, el('b', { textContent: `${p.native} · ${p.english}` }),
        el('div', { className: 'muted', textContent: [p.name, p.who, `${p.quality} quality`].filter(Boolean).join(' · ') }), status),
        ...(profile ? [previewButton(() => call('preview_profile', { id: profile.id })), el('span', { className: 'muted', textContent: 'Downloaded' })] : [install]))
    }))
  }
  search.oninput = draw
  draw()
  return el('details', { className: 'card' }, el('summary', { textContent: `More languages (${list.length}, optional downloads)` }),
    el('p', { className: 'hint', textContent: 'Piper voices for languages the built-in Kokoro model lacks. Each is one small voice of plain, clear quality, made for single sentences: good for listening to a story, not as lively as Kokoro. Pick the language here, download it, and books in that language use it. Korean and Thai have no download yet. Not every voice has been listened to by a native speaker.' }),
    search, box)
}
