// Kikiyomu web: foliate-js inside a same-origin iframe.
// The Flutter page talks to this frame with postMessage only:
//   parent -> frame: {bh:1, type:'open', url, name, lastCfi, style}
//                    {bh:1, type:'style', style}
//                    {bh:1, type:'nav', dir:-1|1} | {bh:1, type:'goto', href|fraction}
//                    {bh:1, type:'text', req, max}   text for the audiobook sample
//   frame -> parent: {bh:1, type:'ready'|'opened'|'relocate'|'tap'|'error', ...}
//                    {bh:1, type:'text', req, chapters:[{title, paragraphs:[{text, heading}]}], error?}
import '../assets/assets/foliate-js/view.js'

const post = (type, data = {}) => parent.postMessage({ bh: 1, type, ...data }, location.origin)
const status = msg => { document.getElementById('status').textContent = msg || '' }

const themes = {
  light: { bg: '#ffffff', fg: '#1d1b20', link: '#2a5db0' },
  sepia: { bg: '#f4ecd8', fg: '#433422', link: '#8a4b14' },
  dark: { bg: '#1e1e22', fg: '#dedbe2', link: '#9cc1ff' },
  black: { bg: '#000000', fg: '#d6d2ca', link: '#8fb4ff' },
}

let view = null
let style = { theme: 'black', fontSize: 100, spread: true }

function css(s) {
  const t = themes[s.theme] || themes.light
  const dark = s.theme === 'dark' || s.theme === 'black'
  document.documentElement.style.setProperty('--bh-bg', t.bg)
  document.documentElement.style.setProperty('--bh-fg', t.fg)
  return `
    html { color-scheme: ${dark ? 'dark' : 'light'}; font-size: ${s.fontSize}% !important;
           background: ${t.bg} !important; color: ${t.fg} !important; }
    body { background: transparent !important; color: ${t.fg} !important; }
    p, li, blockquote, dd { line-height: 1.55; hyphens: auto; widows: 2; orphans: 2; }
    ${s.theme !== 'light' ? `p, div, span, li, blockquote, dd, dt, td, h1, h2, h3, h4, h5, h6, em, i, b, strong, small, font {
       color: ${t.fg} !important; background-color: transparent !important; }` : ''}
    a:link, a:visited { color: ${t.link} !important; }
    ${dark ? 'img { filter: brightness(0.85); }' : ''}
  `
}

function applyStyle(s) {
  style = { ...style, ...s }
  if (!view?.renderer) { css(style); return }
  view.renderer.setStyles?.(css(style))
  view.renderer.setAttribute('flow', 'paginated')
  view.renderer.setAttribute('gap', '6%')
  view.renderer.setAttribute('margin', '40px')
  view.renderer.setAttribute('max-inline-size', '720px')
  // Two columns (a book spread) when the frame is wide enough; foliate
  // falls back to one column on narrow windows by itself.
  view.renderer.setAttribute('max-column-count', style.spread ? '2' : '1')
  if (matchMedia('(prefers-reduced-motion: reduce)').matches) view.renderer.removeAttribute('animated')
  else view.renderer.setAttribute('animated', '')
}

const meta = x => {
  if (!x) return ''
  if (typeof x === 'string') return x
  if (Array.isArray(x)) return x.map(meta).join(', ')
  if (x.name) return meta(x.name)
  const k = Object.keys(x)
  return k.length ? String(x[k[0]]) : ''
}

function flatToc(items, depth = 0, out = []) {
  for (const it of items || []) {
    out.push({ label: (it.label || '').trim(), href: it.href, depth })
    if (it.subitems?.length) flatToc(it.subitems, depth + 1, out)
  }
  return out
}

function onKey(e) {
  if (e.key === 'ArrowRight' || e.key === 'PageDown' || e.key === ' ') { view?.goRight(); e.preventDefault() }
  else if (e.key === 'ArrowLeft' || e.key === 'PageUp') { view?.goLeft(); e.preventDefault() }
}

function onClick(e, doc) {
  if (e.target?.closest?.('a[href]')) return
  if (doc.getSelection && !doc.getSelection().isCollapsed) return
  // The section lives in its own iframe, scrolled sideways by the paginator;
  // add that iframe's on-screen offset to get the X position in this frame.
  const frameLeft = e.view?.frameElement?.getBoundingClientRect?.().left ?? 0
  const f = (frameLeft + e.clientX) / innerWidth
  if (f < 0.25) view.goLeft()
  else if (f > 0.75) view.goRight()
  else post('tap')
}

async function open({ url, name, lastCfi, style: s }) {
  status('Opening…')
  try {
    const res = await fetch(url)
    if (!res.ok) throw new Error(`HTTP ${res.status}`)
    const file = new File([await res.blob()], name)
    view?.remove()
    view = document.createElement('foliate-view')
    document.body.append(view)
    view.addEventListener('load', e => {
      const doc = e.detail.doc
      doc.addEventListener('keydown', onKey)
      doc.addEventListener('click', ev => onClick(ev, doc))
    })
    view.addEventListener('relocate', e => {
      const d = e.detail
      post('relocate', {
        cfi: d.cfi ?? null,
        fraction: d.fraction ?? 0,
        tocLabel: d.tocItem?.label?.trim() ?? null,
        page: d.location?.current ?? null,
        pages: d.location?.total ?? null,
      })
    })
    await view.open(file)
    applyStyle(s || style)
    const book = view.book
    post('opened', {
      title: meta(book.metadata?.title),
      author: meta(book.metadata?.author),
      toc: flatToc(book.toc),
    })
    await view.init({ lastLocation: lastCfi || null, showTextStart: !lastCfi })
    status('')
  } catch (e) {
    status('This book could not be opened.')
    post('error', { message: String(e?.message || e) })
  }
}

// ---- text for the audiobook sample -------------------------------------
// From the start of the section on screen, whole paragraphs, until about
// `max` characters. Only the innermost block elements are read, so nested
// divs do not repeat their text; navigation and footnotes are skipped.
const BLOCK = 'p,h1,h2,h3,h4,h5,h6,li,blockquote,pre,dd,dt,div,section,article,td'
const SKIP = 'nav, aside, script, style, [role="doc-footnote"], [role="doc-endnotes"], .footnote'

function paragraphsOf(doc) {
  const body = doc.body || doc.documentElement
  const out = []
  for (const el of body.querySelectorAll(BLOCK)) {
    if (el.querySelector(BLOCK) || el.closest(SKIP)) continue
    const type = el.getAttributeNS?.('http://www.idpf.org/2007/ops', 'type') || ''
    if (/footnote|endnote|rearnote/.test(type)) continue
    const text = (el.textContent || '').replace(/\s+/g, ' ').trim()
    if (text) out.push({ text, heading: /^h[1-6]$/i.test(el.localName) })
  }
  if (!out.length) {
    const text = (body.textContent || '').replace(/\s+/g, ' ').trim()
    if (text) out.push({ text, heading: false })
  }
  return out
}

function titleOf(index, paragraphs) {
  for (const it of flatToc(view.book.toc)) {
    try { if (view.book.resolveHref(it.href)?.index === index && it.label) return it.label } catch {}
  }
  return paragraphs.find(p => p.heading)?.text.slice(0, 120) || ''
}

async function textFrom({ req, max }) {
  try {
    const sections = view?.book?.sections
    if (!sections) throw new Error('No book is open')
    let index = view.renderer?.getContents?.()?.[0]?.index ?? 0
    const chapters = []
    let used = 0
    for (; index < sections.length && used < max; index++) {
      const section = sections[index]
      if (section.linear === 'no' || !section.createDocument) continue
      const doc = await section.createDocument()
      const all = paragraphsOf(doc)
      const kept = []
      for (const p of all) {
        kept.push(p)
        used += p.text.length
        if (used >= max) break
      }
      if (kept.some(p => !p.heading)) chapters.push({ title: titleOf(index, all), paragraphs: kept })
    }
    post('text', { req, chapters })
  } catch (e) {
    post('text', { req, chapters: [], error: String(e?.message || e) })
  }
}

addEventListener('keydown', onKey)
addEventListener('message', e => {
  if (e.origin !== location.origin || !e.data?.bh) return
  const m = e.data
  switch (m.type) {
    case 'open': open(m); break
    case 'style': applyStyle(m.style); break
    case 'nav': m.dir > 0 ? view?.goRight() : view?.goLeft(); break
    case 'goto': if (m.href) view?.goTo(m.href); else if (m.fraction != null) view?.goToFraction(m.fraction); break
    case 'text': textFrom(m); break
  }
})
applyStyle(style)
post('ready')
