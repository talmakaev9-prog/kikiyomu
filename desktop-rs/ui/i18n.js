// Interface languages. English is the source: every screen is written in English, and a language file (lang/<code>.json)
// maps an English text to its translation. A text without a translation stays English. Nothing in the screens needs to know.
export const LANGUAGES = { en: 'English', ja: '日本語', es: 'Español', fr: 'Français', de: 'Deutsch', pt: 'Português (Brasil)', ru: 'Русский', zh: '简体中文', ko: '한국어' }

/** The language to show: the chosen one, or for "system" the first of the browser's languages we have (pt-PT counts as pt, zh-TW as zh), else English. */
export function pick(setting, preferred) {
  if (setting && setting !== 'system') return setting in LANGUAGES ? setting : 'en'
  for (const tag of preferred ?? []) { const code = String(tag).toLowerCase().split('-')[0]; if (code in LANGUAGES) return code }
  return 'en'
}

/** `text` in the language of `dict`, keeping the spaces around it; the text itself when there is no translation. */
export function translate(dict, text) {
  const core = text.trim()
  if (!core) return text
  if (dict[core]) return text.replace(core, dict[core])
  // Texts with a number or name in them are stored with {n}-style holes: "{n} waiting".
  for (const [key, to] of Object.entries(dict)) {
    if (!key.includes('{')) continue
    const m = core.match(new RegExp('^' + key.replace(/[.*+?^$()|[\]\\]/g, '\\$&').replace(/\{(\w+)\}/g, '(?<$1>.+?)') + '$'))
    if (m) return text.replace(core, to.replace(/\{(\w+)\}/g, (_, k) => m.groups[k] ?? ''))
  }
  return text
}

// ---- the page: everything below needs a browser

const ATTRS = ['placeholder', 'title', 'aria-label']
let dict = {}
let watching = null

const own = new WeakMap() // node or element -> { en: the English text, shown: what we put on the page }

function apply(node) {
  if (node.nodeType === Node.TEXT_NODE) {
    const seen = own.get(node)
    if (seen && node.data === seen.shown) return
    const en = node.data, shown = translate(dict, en)
    own.set(node, { en, shown })
    if (shown !== en) node.data = shown
  } else if (node.nodeType === Node.ELEMENT_NODE) {
    for (const a of ATTRS) {
      const v = node.getAttribute(a)
      if (!v) continue
      const seen = own.get(node)?.[a]
      if (seen && v === seen.shown) continue
      const shown = translate(dict, v)
      own.set(node, { ...own.get(node), [a]: { en: v, shown } })
      if (shown !== v) node.setAttribute(a, shown)
    }
  }
}

function walk(root) {
  const t = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT)
  for (let n = t.currentNode; n; n = t.nextNode()) if (n.nodeType === Node.TEXT_NODE ? n.parentElement && !['SCRIPT', 'STYLE'].includes(n.parentElement.tagName) : true) apply(n)
}

/** Shows the page in `code`: loads its file, translates what is there, and keeps translating what the program adds later. */
export async function setLanguage(code) {
  dict = code === 'en' ? {} : await fetch(`lang/${code}.json`).then(r => r.json()).catch(() => ({}))
  document.documentElement.lang = code
  watching?.disconnect()
  // Put back the English first, so switching from one language to another starts from the source text.
  const t = document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT)
  for (let n = t.currentNode; n; n = t.nextNode()) {
    const o = own.get(n)
    if (!o) continue
    if (n.nodeType === Node.TEXT_NODE) { n.data = o.en; own.delete(n) }
    else { for (const a of ATTRS) if (o[a]) n.setAttribute(a, o[a].en); own.delete(n) }
  }
  walk(document.body)
  watching = new MutationObserver(list => {
    for (const m of list) {
      if (m.type === 'childList') m.addedNodes.forEach(n => (n.nodeType === Node.TEXT_NODE ? apply(n) : walk(n)))
      else if (m.type === 'characterData') apply(m.target)
      else apply(m.target)
    }
  })
  watching.observe(document.body, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ATTRS })
}
