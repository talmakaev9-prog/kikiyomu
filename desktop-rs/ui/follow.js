// Read-along panel: the text of a generated audiobook, with the spoken sentence highlighted. Click a sentence to jump to it.
import { $, el, url } from './api.js'
import { entryAt } from './timing.js'

let entries = [], rows = [], current = -1, seek = () => {}, spoken = -1, listener = () => {}

/** `fn(entry, number)` is called whenever the sentence being spoken changes (entry is null when there is none). */
export const onSentence = fn => (listener = fn)
export const entriesNow = () => entries
export const sentenceNow = () => spoken

export async function loadFollow(timingPath, onSeek) {
  entries = []; rows = []; current = -1; spoken = -1; seek = onSeek
  listener(null, -1)
  $('#follow-text').replaceChildren()
  $('#p-follow').hidden = !timingPath
  $('#follow').hidden = true
  $('#p-follow').ariaPressed = 'false'; $('#p-follow').textContent = 'Text off'
  if (!timingPath) return
  try { entries = (await (await fetch(url(timingPath))).json()).entries ?? [] } catch { entries = [] }
  rows = entries.map((e, i) => el('span', { className: 'sentence' + (e.k === 'title' ? ' heading' : ''), textContent: e.t + ' ', onclick: () => seek(e.s) }))
  $('#follow-text').replaceChildren(...rows)
  $('#p-follow').hidden = !rows.length
}

export function toggleFollow() {
  $('#follow').hidden = !$('#follow').hidden
  if (!$('#follow').hidden) current = -2
  $('#p-follow').ariaPressed = String(!$('#follow').hidden)
  $('#p-follow').textContent = $('#follow').hidden ? 'Text off' : 'Text on'
}

/** Called as the audio plays, with the position in the whole book. */
export function followAt(ms) {
  const n = entryAt(entries, ms)
  if (n !== spoken) { spoken = n; listener(entries[n] ?? null, n) }
  if ($('#follow').hidden) return
  const i = n
  if (i === current) return
  rows[current]?.classList.remove('now')
  current = i
  rows[i]?.classList.add('now')
  rows[i]?.scrollIntoView({ block: 'center', behavior: 'smooth' })
}
