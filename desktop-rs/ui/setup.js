// The first screen after install: what Kikiyomu can add, each with a checkbox, then one button.
import { $, call, el, saveSetting } from './api.js'
import { featureCard } from './features.js'

/** Shows the setup screen on the first start. Resolves when the user has answered (installed, or chosen to do it later). */
export async function runSetup() {
  const info = await call('features')
  if (!info || info.setup_done) return
  document.body.classList.add('setup')
  document.querySelectorAll('.view').forEach(v => (v.hidden = v.id !== 'view-setup'))
  const cards = info.features.map(f => featureCard(f))
  $('#setup-parts').replaceChildren(...cards)
  const [go, later] = [$('#setup-go'), $('#setup-skip')]
  const label = () => (go.textContent = cards.some(c => c.wanted()) ? 'Install selected' : 'Continue')
  $('#setup-parts').onchange = label
  label()
  await new Promise(resolve => {
    const finish = async () => { await saveSetting('setupDone', true); resolve() }
    go.onclick = async () => {
      go.disabled = later.disabled = true
      let failed = false
      for (const c of cards.filter(c => c.wanted())) if (!(await c.install())) { failed = true; break }
      go.disabled = later.disabled = false
      if (failed) { go.textContent = 'Try again'; return }
      finish()
    }
    later.onclick = finish
  })
  document.body.classList.remove('setup')
}
