// Reader colours and the CSS pushed into every book page. Theme ids match the phone app; "app" follows the window theme.
export const THEMES = {
  light: { label: 'Light', bg: '#FDFBF7', fg: '#24211C', link: '#1F6268', hl: '#E8940C' },
  sepia: { label: 'Sepia', bg: '#f4ecd8', fg: '#433422', link: '#8a4b12', hl: '#C25E00' },
  dark: { label: 'Dark', bg: '#12191B', fg: '#E2DED5', link: '#6CC3BD', hl: '#FFB938' },
  black: { label: 'Pitch black', bg: '#000000', fg: '#d6d2ca', link: '#6CC3BD', hl: '#FFC247' },
}

/** `id` is a theme id or "app"; `appTheme` is what the window is showing now ("light" or "dark"). */
export const resolveTheme = (id, appTheme) => THEMES[id] ?? THEMES[appTheme === 'dark' ? 'dark' : 'light']

/** CSS for the book's own pages. `!important` because books ship their own colours. */
/** Languages written right to left. A book in one of them with no direction of its own is shown right to left. */
export const RTL_LANGS = ['ar', 'he', 'fa', 'ur', 'yi']
export const isRtlLang = tag => RTL_LANGS.includes(String(tag ?? '').toLowerCase().split('-')[0])

export function bookCss(theme, { fontPct = 100, lineHeight = 1.5, justify = true, rtl = false } = {}) {
  return `
    ${rtl ? 'html, body { direction: rtl; }' : ''}
    html { color-scheme: ${theme.bg < '#808080' ? 'dark' : 'light'}; background: ${theme.bg} !important; }
    body, p, div, span, li, td, blockquote, h1, h2, h3, h4, h5, h6 { color: ${theme.fg} !important; background-color: transparent !important; }
    a, a * { color: ${theme.link} !important; }
    html { font-size: ${fontPct}% !important; }
    p, li { line-height: ${lineHeight} !important; ${justify ? 'text-align: justify; hyphens: auto;' : ''} }
    img, svg { max-width: 100%; }
    ::selection { background: ${theme.link}55; }
  `
}
