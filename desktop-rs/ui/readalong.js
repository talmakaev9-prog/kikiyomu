// Sentence highlighting in the reader, DOM side: finds the spoken sentence in a book page and the sentence under a click.
// The matching itself is in sentence.js.
import { buildIndex, find, sentenceAround } from './sentence.js'

const SKIP = 'rt, rp, script, style'
const BLOCK = 'p, li, div, blockquote, h1, h2, h3, h4, h5, h6, td, th, figcaption, dd, dt, pre, section'
const pages = new WeakMap()
const lastHit = new WeakMap()

/** The text of a page document as a searchable index, built once per document. Furigana (rt, rp) is left out, as it is in the audio. */
export function pageIndex(doc) {
  let p = pages.get(doc)
  if (p) return p
  const nodes = [], chunks = []
  const walker = doc.createTreeWalker(doc.body ?? doc.documentElement, NodeFilter.SHOW_TEXT)
  for (let n = walker.nextNode(); n; n = walker.nextNode()) {
    const parent = n.parentElement
    if (!parent || parent.closest(SKIP)) continue
    nodes.push(n)
    chunks.push({ text: n.data, block: parent.closest(BLOCK) ?? doc.body })
  }
  p = { index: buildIndex(chunks), nodes }
  pages.set(doc, p)
  return p
}

/** A Range over `sentence` in `doc`, or null when the page does not hold it. Searches on from the last sentence found, since audio moves forward. */
export function locate(doc, sentence) {
  const { index, nodes } = pageIndex(doc)
  const hit = find(index, sentence, Math.max(0, (lastHit.get(doc) ?? 0) - 5))
  if (!hit) return null
  lastHit.set(doc, hit.start)
  const a = index.at(hit.start), b = index.at(hit.end - 1)
  const range = doc.createRange()
  range.setStart(nodes[a.chunk], a.offset)
  range.setEnd(nodes[b.chunk], b.offset + 1)
  return range
}

/** The text of the sentence at a point of the page, or null (no text there). */
export function sentenceAtPoint(doc, x, y) {
  const caret = doc.caretRangeFromPoint?.(x, y)
  if (!caret || caret.startContainer.nodeType !== Node.TEXT_NODE) return null
  const { index, nodes } = pageIndex(doc)
  const chunk = nodes.indexOf(caret.startContainer)
  if (chunk < 0) return null
  let k = index.chunkOf.findIndex((c, i) => c === chunk && index.offsetOf[i] >= caret.startOffset)
  if (k < 0) k = index.chunkOf.lastIndexOf(chunk)
  return k < 0 ? null : sentenceAround(index, k).text
}

/** Forget where we were in a page (after a seek backwards, say). */
export const resetCursor = doc => lastHit.delete(doc)

/** The number of the book section that holds `sentence`, nearest to `from` first, or null. Section texts are read once and kept. */
const sectionText = new Map()
const missing = new Set()
export function forgetSections() { sectionText.clear(); missing.clear() }
export async function sectionWith(book, sentence, from) {
  if (missing.has(sentence)) return null
  const order = book.sections.map((_, i) => i).sort((a, b) => Math.abs(a - from - 0.5) - Math.abs(b - from - 0.5))
  for (const i of order) {
    const sec = book.sections[i]
    if (sec.linear === 'no' || !sec.createDocument) continue
    let idx = sectionText.get(i)
    if (!idx) {
      try { const doc = await sec.createDocument(); idx = pageIndex(doc).index } catch { idx = buildIndex([]) }
      sectionText.set(i, idx)
    }
    if (find(idx, sentence)) return i
  }
  missing.add(sentence)
  return null
}
