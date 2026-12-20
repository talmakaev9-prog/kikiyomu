// The queue: audiobooks being made, and how far along they are.
import { $, call, el, listen, toast, state, dialog } from './api.js'

import { engineLine, working, finishIn, stats, totalRate, lanesNow, watchStats } from './engine.js'

export async function loadQueue() {
  const jobs = (await call('jobs')) ?? []
  const s = state.settings
  drawTop(jobs)
  $('#jobs').replaceChildren(...(jobs.length ? jobs.map(row) : [el('p', { className: 'muted', textContent: 'Nothing here yet. Open a book in the Library and press Make audiobook.' })]))
}

const stat = (label, value, sub) => el('div', { className: 'stat' }, el('small', { textContent: label }), el('b', { textContent: value }), sub ? el('small', { textContent: sub }) : null)
const mins = sec => (sec < 90 ? 'about a minute' : sec < 5400 ? `about ${Math.round(sec / 60)} min` : `about ${(sec / 3600).toFixed(1)} h`)
const clockS = ms => { const s = Math.round(ms / 1000); return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}` }
let lastJobs = []

/** The four numbers above the list: what is working, on what, how fast, and when it is all done. */
function drawTop(jobs = lastJobs) {
  lastJobs = jobs
  $('#resume-all').hidden = !jobs.some(j => j.status === 'paused' || j.status === 'failed')
  const s = state.settings, r = totalRate(), eta = finishIn(), lanes = lanesNow()
  const cores = state.info.local_kokoro && s.localDevice !== 'cuda' ? `${Math.min(state.info.cores, (s.desktopWorkers || 1) * (s.desktopThreads || 1))} of ${state.info.cores}` : s.localDevice === 'cuda' ? 'Graphics card' : 'Server'
  $('#stats').replaceChildren(stat('Working now', String(jobs.filter(j => j.status === 'running').length), `${jobs.filter(j => j.status === 'queued').length} waiting`),
    lanes.length > 1 ? stat('Engines', lanes.map(x => x.lane).join(' + '), lanes.map(x => `${x.lane}: ${x.books} ${x.books === 1 ? 'book' : 'books'}`).join(' · '))
      : stat('Engine', engineLine(), cores === 'Server' ? null : s.localDevice === 'cuda' ? 'Running on: graphics card' : `CPU cores in use: ${cores}`),
    stat('Speed', r ? `${r.rate.toFixed(1)}x real time` : 'Not running', lanes.length > 1 ? lanes.map(x => `${x.lane}: ${x.rate.toFixed(1)}x`).join(' · ') : r ? `${r.cpm.toLocaleString()} characters a minute` : null),
    stat('All done in', eta ? mins(eta) : working() ? 'Working it out' : 'Nothing running'))
}

/** The detail line under a running book. */
function liveLine(id) {
  const x = stats(id)
  if (!x) return null
  return [x.lane, `Chapter ${x.chapter} of ${x.chapters}`, `${clockS(x.audio)} of audio made`, `${x.rate.toFixed(1)}x real time`, `${x.cpm.toLocaleString()} characters (about ${x.wpm.toLocaleString()} words) a minute`, `${clockS(x.elapsed)} elapsed`, x.left == null ? 'working out the time left' : `${mins(x.left)} left`].filter(Boolean).join(' · ')
}

/** How a finished book went. */
function summaryLine(m) {
  if (!m?.secs || !m.audio_ms) return null
  return [m.lane, `Made in ${clockS(m.secs * 1000)}`, `${clockS(m.audio_ms)} of audio`, `average ${(m.audio_ms / 1000 / m.secs).toFixed(1)}x real time`].filter(Boolean).join(' · ')
}

const LABEL = { queued: 'Waiting', running: 'Working', done: 'Done', paused: 'Paused', failed: 'Failed' }

function row(j) {
  const live = j.status === 'running' || j.status === 'queued'
  const acts = el('div', { className: 'acts' },
    live ? el('button', { textContent: 'Pause', title: 'Pauses everything being made; finished chapters are kept.', onclick: pauseAll })
      : j.status === 'done' ? null : el('button', { textContent: 'Resume', onclick: async () => { if (await call('generate', { bookIds: [j.book_id] })) loadQueue() } }),
    live ? null : el('button', { textContent: j.status === 'done' ? 'Remove from list' : 'Cancel', onclick: async () => { if ((await call('remove_job', { id: j.id })) === null) loadQueue() } }))
  const r = el('div', { className: 'job', id: 'job-' + j.book_id },
    el('b', { className: 'title', textContent: j.title ?? 'Book ' + j.book_id }),
    el('span', { className: 'muted state', textContent: LABEL[j.status] ?? j.status }),
    el('span', { className: 'muted live', textContent: (live ? liveLine(j.book_id) : j.status === 'done' ? summaryLine(j.summary) : null) ?? '' }),
    acts,
    el('progress', { max: j.total || 1, value: j.status === 'done' ? j.total : j.done }))
  if (j.error) r.append(el('div', { className: 'err', textContent: j.status !== 'paused' ? j.error : j.error === 'Stopped' ? 'Stopped. Press Resume to continue; finished chapters are kept.' : `${j.error} Fix this, then press Resume: finished chapters are kept.` }))
  return r
}

async function pauseAll() { await call('stop_generating'); toast('Pausing after the sentences in progress.') }

export function initQueue() {
  $('#pause-all').onclick = pauseAll
  $('#resume-all').onclick = async () => {
    const ids = ((await call('jobs')) ?? []).filter(j => j.status === 'paused' || j.status === 'failed').map(j => j.book_id)
    if (!ids.length) return toast('Nothing to resume.')
    if (await call('generate', { bookIds: ids })) loadQueue()
  }
  $('#stop-all').onclick = async () => {
    if (!(await dialog.ask('Stop everything and take the unfinished books off this list? Chapters already made stay on disk, so you can start a book again later.', { title: 'Stop all', kind: 'warning' }))) return
    await call('stop_generating')
    for (const j of (await call('jobs')) ?? []) if (j.status !== 'done') await call('remove_job', { id: j.id })
    loadQueue()
  }
  listen('generating', e => {
    const { book_id, done, total, stage } = e.payload
    const row = $(`#job-${book_id}`)
    if (!row) return
    const p = $('progress', row)
    if (total) { p.max = total; p.value = done }
    $('.state', row).textContent = stage ?? `Working ${Math.round(100 * done / (total || 1))}%`
  })
  watchStats(id => { const row = $(`#job-${id}`); if (row) $('.live', row).textContent = liveLine(id) ?? ''; drawTop() })
  listen('generated', loadQueue)
}
