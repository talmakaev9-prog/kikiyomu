// Kikiyomu web: Kokoro text-to-speech in a module worker, so synthesis
// never blocks the page. The same Kokoro voices run on the Kikiyomu
// server; here the 82M model runs in the browser (onnxruntime-web, WASM).
//
//   page -> worker: {type:'load'}
//                   {type:'speak', id, text, voice, speed}
//   worker -> page: {type:'progress', loaded, total}      model download
//                   {type:'loaded', ms}
//                   {type:'audio', id, pcm: Float32Array, rate, ms}
//                   {type:'error', stage:'load'|'speak', id?, message}
//
// The model (about 90 MB, q8) is fetched from Hugging Face on first use
// and kept in the browser's cache storage after that.
const LIB = 'https://cdn.jsdelivr.net/npm/kokoro-js@1.2.0/dist/kokoro.web.js'
const MODEL = 'onnx-community/Kokoro-82M-v1.0-ONNX'

let tts = null
let loading = null
const files = new Map() // file -> {loaded, total}

function progress(p) {
  if (!p || p.status !== 'progress' || !p.file) return
  files.set(p.file, { loaded: p.loaded || 0, total: p.total || 0 })
  let loaded = 0, total = 0
  for (const f of files.values()) { loaded += f.loaded; total += f.total }
  postMessage({ type: 'progress', loaded, total })
}

function ensure() {
  if (tts) return Promise.resolve(tts)
  if (!loading) {
    loading = (async () => {
      const t0 = performance.now()
      const { KokoroTTS } = await import(LIB)
      tts = await KokoroTTS.from_pretrained(MODEL, { dtype: 'q8', device: 'wasm', progress_callback: progress })
      postMessage({ type: 'loaded', ms: Math.round(performance.now() - t0) })
      return tts
    })().catch(e => { loading = null; throw e })
  }
  return loading
}

const message = e => String(e && (e.message || e) || 'Unknown error')

onmessage = async ({ data: m }) => {
  if (!m || !m.type) return
  if (m.type === 'load') {
    try { await ensure() } catch (e) { postMessage({ type: 'error', stage: 'load', message: message(e) }) }
    return
  }
  if (m.type === 'speak') {
    let engine
    try { engine = await ensure() } catch (e) { postMessage({ type: 'error', stage: 'load', id: m.id, message: message(e) }); return }
    try {
      const t0 = performance.now()
      const out = await engine.generate(m.text, { voice: m.voice, speed: m.speed || 1 })
      const pcm = out.audio instanceof Float32Array ? out.audio : Float32Array.from(out.audio)
      postMessage({ type: 'audio', id: m.id, pcm, rate: out.sampling_rate || 24000, ms: Math.round(performance.now() - t0) }, [pcm.buffer])
    } catch (e) {
      postMessage({ type: 'error', stage: 'speak', id: m.id, message: message(e) })
    }
  }
}
