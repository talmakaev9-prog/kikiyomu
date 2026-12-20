// Finds a spoken sentence (from timing.json) inside the text of a book page. Pure text work, so it can be tested without a browser.
// Page text and sentences are folded the same way: smart quotes and dashes become plain ones, runs of white space one space,
// invisible characters vanish. A sentence is found whole, else by its start (and end), since a page may break a sentence
// with a footnote mark or a different space.

const QUOTES = { '‘': "'", '’': "'", '‚': "'", '“': '"', '”': '"', '„': '"', '–': '-', '—': '-', '‐': '-', '−': '-' }

/** One character folded: '' to drop it, ' ' for any white space. */
function fold(ch) {
  if (/[\u00ad\u200b-\u200d\u2060\ufeff]/.test(ch)) return ''
  if (/\s/.test(ch)) return ' '
  return QUOTES[ch] ?? ch
}

export function normalize(s) {
  let out = ''
  for (const ch of String(s ?? '')) {
    const f = fold(ch)
    if (f === ' ') { if (out && !out.endsWith(' ')) out += ' ' } else out += f
  }
  return out.trimEnd()
}

/** `chunks` are the text pieces of a page in reading order: [{ text, block }]. A change of `block` (paragraph, heading…) counts as a space.
 * Returns the folded text and `at(i)`, which says which chunk and offset the i-th folded character came from. */
export function buildIndex(chunks) {
  let text = ''
  const chunkOf = [], offsetOf = []
  let lastBlock, gap = false
  chunks.forEach((c, ci) => {
    if (ci && c.block !== lastBlock) gap = true
    lastBlock = c.block
    const s = String(c.text)
    for (let i = 0; i < s.length; i++) {
      const f = fold(s[i])
      if (f === '') continue
      if (f === ' ') { gap = true; continue }
      if (gap && text) { text += ' '; chunkOf.push(ci); offsetOf.push(i) }
      gap = false
      text += f; chunkOf.push(ci); offsetOf.push(i)
    }
  })
  return { text, at: i => ({ chunk: chunkOf[i], offset: offsetOf[i] }), chunkOf, offsetOf }
}

/** Where `sentence` sits in the index text: { start, end } (end is exclusive), or null. Searches from `from`, then from the top. */
export function find(index, sentence, from = 0) {
  const s = normalize(sentence)
  if (!s) return null
  const t = index.text
  for (const f of from > 0 ? [from, 0] : [0]) {
    let i = t.indexOf(s, f)
    if (i >= 0) return { start: i, end: i + s.length }
    if (s.length > 50) {
      i = t.indexOf(s.slice(0, 30), f)
      if (i >= 0) {
        const tail = t.indexOf(s.slice(-20), i + 10)
        return { start: i, end: tail >= 0 && tail < i + s.length + 80 ? tail + 20 : Math.min(t.length, i + s.length) }
      }
    }
  }
  return null
}

/** The sentence around position `k` of the index text, with its bounds. */
export function sentenceAround(index, k) {
  const t = index.text, stop = /[.!?。！？…]/
  let l = k
  while (l > 0 && !(stop.test(t[l - 1]) && (t[l] === ' ' || /["'”’)」』]/.test(t[l])))) l--
  let r = k
  while (r < t.length && !stop.test(t[r])) r++
  while (r < t.length && /[.!?。！？…"'”’)」』]/.test(t[r])) r++
  return { start: l, end: r, text: t.slice(l, r).trim() }
}

/** The timing entry that says `sentence`. Entries run in book order, so when the same words are said twice the one nearest
 * `guess` (an entry number) wins. Returns an entry number, or -1. */
export function entryFor(entries, sentence, guess = 0) {
  const s = normalize(sentence)
  if (!s) return -1
  const key = s.slice(0, 30)
  let best = -1
  entries.forEach((e, i) => {
    const t = normalize(e.t)
    if (t && (t.includes(key) || s.includes(t.slice(0, 30))) && (best < 0 || Math.abs(i - guess) < Math.abs(best - guess))) best = i
  })
  return best
}
