// The voice engine card in the sidebar, and the same facts for the Queue: what speaks, on what, and whether it is busy.
import { $, call, state, listen } from './api.js'

let local = false, gpu = null, jobs = new Map(), onStats = () => {}

/** The Queue asks to hear about every new set of numbers. */
export const watchStats = f => (onStats = f)

const cuda = () => state.settings.localDevice === 'cuda' && !!gpu?.pack

/** What the engine is called and where it runs, from the settings. */
export function engineLine() {
  const s = state.settings
  if (local) return cuda() ? `Kokoro on ${gpu.name}` : `Kokoro on CPU, ${(s.desktopWorkers || 1) * (s.desktopThreads || 1)} threads`
  return s.serverUrl ? 'Kokoro server' : 'No voice engine set up'
}

export const working = () => jobs.size
export const engineReady = () => local || !!state.settings.serverUrl

/** How fast a book is being made and how long is left, from the numbers the program sends. The estimate blends the average
 * so far with the speed over the last few seconds, so it settles early and follows slowdowns and speed-ups. */
export function stats(bookId) {
  const j = jobs.get(bookId)
  if (!j || !j.elapsed_ms || !j.fresh_chars) return null
  const secs = j.elapsed_ms / 1000
  const avg = j.fresh_chars / secs
  const cps = j.recent ? (avg + j.recent) / 2 : avg
  const left = secs < 4 ? null : Math.round((j.total_chars - j.chars_done) / cps)
  return { lane: j.lane, elapsed: j.elapsed_ms, rate: j.fresh_ms / j.elapsed_ms, cpm: Math.round(avg * 60), wpm: Math.round(avg * 60 / 5.7), audio: j.fresh_ms, chapter: j.chapter + 1, chapters: j.chapters, left }
}

/** Seconds until every running book is done (the longest of them), or null while it is still working it out. */
export function finishIn() {
  const lefts = [...jobs.keys()].map(id => stats(id)?.left)
  return lefts.length && lefts.every(l => l != null) ? Math.max(...lefts) : null
}

/** The lanes books are being made on right now, each with its speed: [{ lane, books, rate }]. */
export function lanesNow() {
  const by = new Map()
  for (const [id, j] of jobs) {
    const x = by.get(j.lane ?? 'Processor') ?? { lane: j.lane ?? 'Processor', books: 0, rate: 0 }
    x.books++
    x.rate += stats(id)?.rate ?? 0
    by.set(x.lane, x)
  }
  return [...by.values()]
}

/** One speed figure for everything running now: audio made per second of work, and characters per minute. */
export function totalRate() {
  const all = [...jobs.keys()].map(stats).filter(Boolean)
  return all.length ? { rate: all.reduce((a, s) => a + s.rate, 0), cpm: all.reduce((a, s) => a + s.cpm, 0) } : null
}

let probed = false

/** Re-reads the facts. The graphics card probe is slow, so it runs once and again whenever Settings is opened. */
export async function refreshEngine(probe = !probed) {
  if (probe) {
    probed = true
    const f = await call('features')
    gpu = f?.gpu ? { name: f.gpu.name.replace('NVIDIA GeForce ', ''), pack: !!f.features.find(x => x.id === 'cuda')?.installed } : null
  }
  local = !!state.info.local_kokoro && !!(await call('kokoro_status'))?.installed
  const j = ((await call('jobs')) ?? []).filter(x => x.status === 'running' || x.status === 'queued')
  jobs = new Map(j.map(x => [x.book_id, { done: x.done, total: x.total }]))
  draw()
}

function draw() {
  const n = jobs.size
  $('#engine-state').textContent = n ? 'Working' : engineReady() ? 'Ready' : 'Set up needed'
  $('#engine-line').textContent = engineLine()
  const done = [...jobs.values()].reduce((a, j) => a + j.done, 0), total = [...jobs.values()].reduce((a, j) => a + j.total, 0)
  $('#engine-bar').style.width = (n && total ? Math.round(100 * done / total) : engineReady() ? 100 : 0) + '%'
  const badge = $('#queue-count')
  badge.hidden = !n
  badge.textContent = n
}

export function initEngine() {
  listen('generating', e => {
    const p = e.payload
    if (!p.total) { jobs.set(p.book_id, { ...(jobs.get(p.book_id) ?? { done: 0, total: 0 }), lane: p.lane }); return draw() }
    const prev = jobs.get(p.book_id) ?? {}
    // Speed over the last few seconds, kept as a moving average of characters per second.
    let recent = prev.recent, mark = prev.mark ?? { t: p.elapsed_ms, c: p.fresh_chars }
    if (p.elapsed_ms - mark.t >= 3000) { const r = (p.fresh_chars - mark.c) / ((p.elapsed_ms - mark.t) / 1000); recent = recent ? recent * 0.6 + r * 0.4 : r; mark = { t: p.elapsed_ms, c: p.fresh_chars } }
    jobs.set(p.book_id, { ...p, recent, mark })
    draw()
    onStats(p.book_id)
  })
  listen('generated', refreshEngine)
  return refreshEngine()
}
