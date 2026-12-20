//! The commands the UI calls. Each one is a few lines over `kikiyomu-core`.
use kikiyomu_core::backup::BackupOptions;
use kikiyomu_core::library::{Annotation, AudiobookRow, BookRow, ImportReport, Library, MergeReport};
use kikiyomu_core::{dict, features, location, setup};
use kikiyomu_core::tts::auth::ServerAuth;
use kikiyomu_core::web::{self, http::PoliteHttp, sites};
use kikiyomu_core::tts::remote::RemoteEngine;
use kikiyomu_core::tts::{profiles, providers};
use kikiyomu_core::tts::scheduler::{Config, Event, Ffmpeg, Outcome, Scheduler, Stats};
use kikiyomu_core::tts::{audio, kokoro, local, tweak::{Tweaked, Tweaks}, vulkan, Engine, Gate};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use tauri::{AppHandle, Emitter, Manager, State};

type Res<T> = Result<T, String>;
fn s<E: ToString>(e: E) -> String { e.to_string() }

#[derive(Default)]
pub struct App {
    lib: Arc<Mutex<Option<Library>>>,
    running: Mutex<Vec<Arc<Scheduler>>>,
    gates: Mutex<std::collections::HashMap<String, (usize, Arc<Gate>)>>,
    auth: std::sync::OnceLock<Arc<ServerAuth>>,
    /// The story job that is running, if any. One at a time keeps us polite to the sites.
    story_job: Mutex<Option<Arc<PoliteHttp>>>,
    /// The engine the last preview used, so the next one skips loading the model: (settings it was built for, engine).
    preview_engine: Mutex<Option<(String, Arc<dyn Engine>)>>,
    cancel_move: Arc<std::sync::atomic::AtomicBool>,
    cancel_install: Arc<std::sync::atomic::AtomicBool>,
    /// Features being installed now: the same one twice would write the same files at once.
    installing: Mutex<std::collections::HashSet<String>>,
}

impl App {
    fn with<T>(&self, f: impl FnOnce(&mut Library) -> kikiyomu_core::Result<T>) -> Res<T> {
        let mut g = self.lib.lock().unwrap();
        f(g.as_mut().ok_or("Open a library folder first.")?).map_err(s)
    }
}

fn config_dir(app: &AppHandle) -> PathBuf { app.path().app_config_dir().unwrap_or_else(|_| PathBuf::from(".")) }

fn exe_dir() -> PathBuf { std::env::current_exe().ok().and_then(|e| e.parent().map(PathBuf::from)).unwrap_or_default() }

fn auth(app: &AppHandle) -> Arc<ServerAuth> { app.state::<App>().auth.get_or_init(|| Arc::new(ServerAuth::new(config_dir(app)))).clone() }

fn has_ffmpeg() -> bool { kikiyomu_core::proc::command(&Ffmpeg::locate().0).arg("-version").output().is_ok() }

/// First thing the UI asks: which library to show, and what this computer offers.
#[tauri::command(async)]
pub fn startup(app: AppHandle, st: State<App>) -> Value {
    features::remove_old(&exe_dir());
    let docs = app.path().document_dir().unwrap_or_else(|_| exe_dir());
    let choice = location::choose(location::remembered(&exe_dir(), &config_dir(&app)), &exe_dir(), &docs);
    let opened = open_at(&app, &st, &choice.path).is_ok();
    // Nothing runs by itself: work left over from the last run is paused, and only resumed here when the user turned that on.
    let stale = st.with(|l| l.pause_stale_jobs()).unwrap_or_default();
    if !stale.is_empty() && st.with(|l| Ok(l.settings.bool("resumeOnStart"))).unwrap_or(false) { let _ = generate(app.clone(), st.clone(), stale, None, None); }
    // Asking Vulkan which cards there are takes a few seconds the first time; do it now so Make audiobook opens at once.
    if let Ok(dir) = st.with(|l| Ok(vulkan::dir(&l.paths.root.join("models")))) { features::remove_old(&dir); if vulkan::installed(&dir) { std::thread::spawn(move || { vulkan::devices_cached(&dir); }); } }
    json!({
        "library": opened.then(|| choice.path.to_string_lossy().into_owned()), "library_fallback": choice.fallback,
        "cores": std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1),
        "has_ffmpeg": has_ffmpeg(),
        "local_kokoro": cfg!(feature = "local-kokoro"), "has_token": auth(&app).stored().is_some(), "token_is_automatic": auth(&app).is_auto(),
        "os": std::env::consts::OS, "version": env!("CARGO_PKG_VERSION"),
    })
}

fn open_at(app: &AppHandle, st: &State<App>, path: &std::path::Path) -> Res<()> {
    let lib = Library::open(path).map_err(s)?;
    // The UI shows covers, plays audio and loads books straight from the library folder.
    app.asset_protocol_scope().allow_directory(&lib.paths.root, true).map_err(s)?;
    let _ = location::remember(&exe_dir(), &config_dir(app), path);
    *st.lib.lock().unwrap() = Some(lib);
    Ok(())
}

#[tauri::command(async)]
pub fn open_library(app: AppHandle, st: State<App>, path: String) -> Res<()> { open_at(&app, &st, path.as_ref()) }

/// Moves the whole library to an empty folder: copy, check, switch. The old folder stays until `delete_old_library`.
/// Reports bytes on `move-progress`. Returns the old path.
#[tauri::command]
pub async fn move_library(app: AppHandle, st: State<'_, App>, to: String) -> Res<String> {
    let from = st.with(|l| Ok(l.paths.root.clone()))?;
    st.cancel_move.store(false, std::sync::atomic::Ordering::SeqCst);
    *st.lib.lock().unwrap() = None; // closes the database so every file is whole
    let (cancel, to_path, from2, app2) = (st.cancel_move.clone(), PathBuf::from(&to), from.clone(), app.clone());
    let copied = tauri::async_runtime::spawn_blocking(move || {
        let mut last = u64::MAX;
        location::copy_library(&from2, &to_path, &cancel, &mut |done, total| { if done / 1_000_000 != last { last = done / 1_000_000; let _ = app2.emit("move-progress", json!({ "done": done, "total": total })); } })
    }).await.map_err(s)?;
    // On any failure the old library is reopened, so the app is never left without one.
    let target = if copied.is_ok() { PathBuf::from(&to) } else { from.clone() };
    open_at(&app, &st, &target)?;
    copied.map_err(s)?;
    Ok(from.to_string_lossy().into_owned())
}

#[tauri::command]
pub fn cancel_move(st: State<App>) { st.cancel_move.store(true, std::sync::atomic::Ordering::SeqCst); }

/// Deletes the old library folder after a move. Refuses the open library and anything that is not a library.
#[tauri::command(async)]
pub fn delete_old_library(st: State<App>, path: String) -> Res<()> {
    let open = st.with(|l| Ok(l.paths.root.clone()))?;
    if open == std::path::Path::new(&path) { return Err("That is the library in use.".into()); }
    location::delete_library(path.as_ref()).map_err(s)
}

/// Shows the library folder in the file manager.
#[tauri::command(async)]
pub fn reveal_library(st: State<App>) -> Res<()> {
    let root = st.with(|l| Ok(l.paths.root.clone()))?;
    let opener = if cfg!(windows) { "explorer" } else if cfg!(target_os = "macos") { "open" } else { "xdg-open" };
    // explorer reports exit code 1 even when it opens the folder, so only a failure to start is an error.
    kikiyomu_core::proc::command(opener).arg(root).spawn().map(|_| ()).map_err(s)
}

#[tauri::command(async)]
pub fn books(st: State<App>) -> Res<Vec<BookRow>> { st.with(|l| l.books()) }

#[tauri::command(async)]
pub fn import(st: State<App>, paths: Vec<String>) -> Res<ImportReport> {
    st.with(|l| Ok(l.import_paths(&paths.into_iter().map(PathBuf::from).collect::<Vec<_>>())))
}

fn audio_folder_list(l: &Library) -> Vec<String> {
    l.settings.value("audioFolders").and_then(Value::as_array).map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect()).unwrap_or_default()
}

/// The folders the library watches for audiobooks (Settings, Folders).
#[tauri::command(async)]
pub fn audio_folders(st: State<App>) -> Res<Vec<String>> { st.with(|l| Ok(audio_folder_list(l))) }

/// Starts watching a folder and adds the audiobooks in it.
#[tauri::command(async)]
pub fn add_audio_folder(st: State<App>, path: String) -> Res<ImportReport> {
    if !PathBuf::from(&path).is_dir() { return Err("That is not a folder.".into()); }
    st.with(|l| {
        let mut all = audio_folder_list(l);
        if !all.contains(&path) { all.push(path); }
        l.settings.set("audioFolders", json!(all));
        l.settings.save()?;
        Ok(l.scan_audio_folders(&all.into_iter().map(PathBuf::from).collect::<Vec<_>>()))
    })
}

/// Stops watching a folder. Audiobooks already added stay in the library, and no file is deleted.
#[tauri::command(async)]
pub fn remove_audio_folder(st: State<App>, path: String) -> Res<()> {
    st.with(|l| { let all: Vec<String> = audio_folder_list(l).into_iter().filter(|p| *p != path).collect(); l.settings.set("audioFolders", json!(all)); l.settings.save() })
}

/// Looks in the watched folders for audiobooks that are new.
#[tauri::command(async)]
pub fn scan_audio_folders(st: State<App>) -> Res<ImportReport> {
    st.with(|l| Ok(l.scan_audio_folders(&audio_folder_list(l).into_iter().map(PathBuf::from).collect::<Vec<_>>())))
}

/// An audiobook pack made by Kikiyomu or the phone apps is added as a book; any other ZIP is taken as a backup and
/// merged in. Returns `{ "need_password": true }` for a protected backup when no password was given.
#[tauri::command(async)]
pub fn import_archive(st: State<App>, file: String, password: Option<String>) -> Res<Value> {
    let path = PathBuf::from(&file);
    let password = password.filter(|p| !p.is_empty());
    st.with(|l| {
        if kikiyomu_core::bundle::is_pack(&path) { return Ok(json!({ "kind": "audiobook", "report": l.import_paths(&[path]) })); }
        if password.is_none() && kikiyomu_core::backup::is_encrypted(&path) { return Ok(json!({ "need_password": true })); }
        Ok(json!({ "kind": "backup", "report": l.merge_backup(&path, password.as_deref())? }))
    })
}

#[tauri::command(async)]
pub fn delete_book(st: State<App>, id: i64, delete_files: bool) -> Res<()> { st.with(|l| l.delete_book(id, delete_files)) }

/// Absolute paths the UI turns into URLs.
#[tauri::command(async)]
pub fn book_files(st: State<App>, id: i64) -> Res<Value> {
    st.with(|l| {
        let b = l.book(id)?;
        let ab: Option<AudiobookRow> = l.audiobook(id)?;
        let abs = |r: &str| l.paths.abs(r).to_string_lossy().into_owned();
        // Chapters of an audiobook made from a folder name their own file; give the UI full paths.
        let chapters = |a: &AudiobookRow| -> Value { a.chapters.as_array().map_or(json!([]), |c| Value::Array(c.iter().map(|x| { let mut x = x.clone(); if let Some(f) = x["file"].as_str() { x["file"] = abs(f).into(); } x }).collect())) };
        let (locator, total) = l.progress(id)?;
        // No finished audiobook yet: offer the chapters that are ready (id 0 means "not saved yet").
        let ready = if ab.is_none() { l.ready_parts(id) } else { vec![] };
        Ok(json!({
            "partial": (!ready.is_empty()).then(|| json!({ "id": 0, "path": "", "chapters": ready.iter().map(|c| { let mut c = c.clone(); c["file"] = abs(c["file"].as_str().unwrap_or("")).into(); c }).collect::<Vec<_>>(),
                "chapter": 0, "position_ms": 0, "timing": null, "duration_ms": ready.iter().map(|c| c["durationMs"].as_u64().unwrap_or(0)).sum::<u64>() })),
            "book": abs(&b.path), "cover": b.cover.as_deref().map(abs), "locator": locator, "total": total,
            "audio": ab.as_ref().map(|a| json!({
                "id": a.id, "path": abs(&a.path), "chapters": chapters(a), "chapter": a.chapter_index, "position_ms": a.position_ms,
                "timing": a.timing_path.as_deref().map(abs), "duration_ms": a.duration_ms,
            })),
        }))
    })
}

#[tauri::command(async)]
pub fn get_progress(st: State<App>, id: i64) -> Res<Value> { st.with(|l| { let (loc, total) = l.progress(id)?; Ok(json!({ "locator": loc, "total": total })) }) }

#[tauri::command(async)]
pub fn set_progress(st: State<App>, id: i64, locator: String, total: f64) -> Res<()> { st.with(|l| l.set_progress(id, &locator, total)) }

#[tauri::command(async)]
pub fn set_audio_progress(st: State<App>, audiobook_id: i64, chapter: i64, position_ms: i64) -> Res<()> { st.with(|l| l.set_audio_progress(audiobook_id, chapter, position_ms)) }

#[tauri::command(async)]
pub fn annotations(st: State<App>, id: i64) -> Res<Vec<Annotation>> { st.with(|l| l.annotations(id)) }

#[tauri::command(async)]
pub fn add_annotation(st: State<App>, id: i64, kind: String, locator: Value, color: Option<String>, note: Option<String>, text: Option<String>) -> Res<i64> {
    st.with(|l| l.add_annotation(id, &kind, &locator, color.as_deref(), note.as_deref(), text.as_deref()))
}

#[tauri::command(async)]
pub fn set_annotation_note(st: State<App>, id: i64, note: String) -> Res<()> { st.with(|l| l.set_annotation_note(id, &note)) }

#[tauri::command(async)]
pub fn delete_annotation(st: State<App>, id: i64) -> Res<()> { st.with(|l| l.delete_annotation(id)) }

#[tauri::command(async)]
pub fn settings(st: State<App>) -> Res<Value> {
    st.with(|l| Ok(Value::Object(l.settings.all())))
}

#[tauri::command(async)]
pub fn set_setting(st: State<App>, key: String, value: Value) -> Res<()> { st.with(|l| { l.settings.set(&key, value); l.settings.save() }) }

#[tauri::command(async)]
pub fn jobs(st: State<App>) -> Res<Vec<Value>> {
    st.with(|l| {
        let stats = l.settings.value("jobStats").cloned().unwrap_or(Value::Null);
        let mut jobs = l.jobs()?;
        for j in jobs.iter_mut().filter(|j| j["status"] == "done") {
            let summary = stats.get(j["book_id"].to_string()).cloned();
            j["summary"] = summary.unwrap_or(Value::Null);
        }
        Ok(jobs)
    })
}

#[tauri::command(async)]
pub fn remove_job(st: State<App>, id: i64) -> Res<()> { st.with(|l| l.remove_job(id)) }

// ------------------------------------------------------------------------- generating audio

fn key_store(app: &AppHandle) -> providers::KeyStore { providers::KeyStore(config_dir(app).join("provider-keys.json")) }

type Built = Res<(Arc<dyn Engine>, usize)>;

/// Keeps how a finished book went (time, speed) so the Queue can show a summary later.
fn remember_summary(l: &mut Library, book_id: i64, secs: u64, st: &Stats, lane: Option<&str>) {
    let mut all = l.settings.value("jobStats").and_then(Value::as_object).cloned().unwrap_or_default();
    all.insert(book_id.to_string(), json!({ "secs": secs, "audio_ms": st.fresh_ms, "chars": st.fresh_chars, "chapters": st.chapters, "lane": lane }));
    l.settings.set("jobStats", Value::Object(all));
    let _ = l.settings.save();
}

/// The device the user asked for, or the processor when the graphics card cannot be used right now. A reason is shown
/// (the `notice` event) instead of silently running slowly, and a hint when the small model would be slow on the card.
#[cfg(feature = "local-kokoro")]
fn pick_device(app: &AppHandle, wanted: &str, files: &local::ModelFiles) -> local::Device {
    if wanted != "cuda" { return local::Device::Cpu; }
    if let Err(why) = local::cuda_ready(&exe_dir()) { let _ = app.emit("notice", format!("{why} Using the processor instead.")); return local::Device::Cpu; }
    if files.model.to_string_lossy().contains("int8") { let _ = app.emit("notice", "The small voice model is not faster on a graphics card. Install the full-quality model in Settings, Features."); }
    local::Device::Cuda
}

/// Where a book's audio can be made. Each lane is its own engine with its own limits, so books on the processor, on an NVIDIA card
/// and on a Vulkan card are made side by side.
fn lane_engine(lane: &str) -> Option<&'static str> { match lane { "cpu" => Some("kokoro-local:cpu"), "cuda" => Some("kokoro-local:cuda"), "vulkan" => Some("kokoro-vulkan"), _ => None } }

/// Where a voice is made: the engine and the voice text that engine takes, and a notice when a default lane could not be used.
/// A lane applies to Kokoro voices; Piper and provider voices keep their own engine. A lane the user picked for this book
/// that cannot read its language is an error; a default lane that cannot falls back to the voice's own engine.
fn place(engine: &str, voice: &str, lane: Option<&str>, lang: &str, explicit: bool) -> std::result::Result<(String, String, Option<String>), String> {
    let (Some(target), true) = (lane.and_then(lane_engine), engine.starts_with("kokoro-")) else { return Ok((engine.into(), voice.into(), None)) };
    if target == "kokoro-vulkan" && !vulkan::reads(lang) {
        let why = "The graphics card voice (Vulkan) does not read Japanese, Chinese or Hindi yet.";
        return if explicit { Err(format!("{why} Pick the processor or an NVIDIA card for this book.")) } else { Ok((engine.into(), voice.into(), Some(why.into()))) };
    }
    let name = kokoro::plain(voice);
    let voice = if target == "kokoro-vulkan" { name.to_string() } else { kokoro::local_voice(name).map_err(|e| e.to_string())? };
    Ok((target.into(), voice, None))
}

/// The lane's name as the queue shows it. "kokoro-local" alone follows the Settings device.
fn lane_label(engine_id: &str, device_setting: &str) -> Option<&'static str> {
    match engine_id {
        "kokoro-vulkan" => Some("Graphics card (Vulkan)"),
        "kokoro-local:cuda" => Some("NVIDIA graphics card"),
        "kokoro-local:cpu" => Some("Processor"),
        "kokoro-local" => Some(if device_setting == "cuda" { "NVIDIA graphics card" } else { "Processor" }),
        _ => None,
    }
}

/// Where audio can be made on this computer, for the Make audiobook choice and the engine card: each lane with whether it is
/// ready, why not, and how fast it was in our own measurements (an RTX 3080 and an 8-thread processor; yours will differ).
#[tauri::command(async)]
pub fn lanes(st: State<App>) -> Res<Value> {
    let gpu = setup::nvidia_gpu();
    let (models, default, wanted) = st.with(|l| Ok((l.paths.root.join("models"), l.settings.str("defaultLane"), l.settings.int("vulkanDevice"))))?;
    let cpu_ready = cfg!(feature = "local-kokoro") && local::find_model(&models).is_some();
    let cuda_pack = features::catalog().map_err(s)?.iter().find(|f| f.id == "cuda").is_some_and(|f| f.pack_installed(&exe_dir()));
    let vdir = vulkan::dir(&models);
    let vk_pack = vulkan::installed(&vdir);
    let devices = if vk_pack { vulkan::devices_cached(&vdir) } else { vec![] };
    let cuda_note = match (&gpu, cuda_pack) {
        (None, _) => "No NVIDIA card was found.".to_string(),
        (Some(g), _) if !g.driver_ok() => format!("Your NVIDIA driver ({}) is too old. Update it to {}.{} or newer.", g.driver, setup::MIN_DRIVER.0, setup::MIN_DRIVER.1),
        (Some(g), false) => format!("Found {}. Install the NVIDIA pack in Settings, Features.", g.name),
        (Some(g), true) => format!("{}. About 5 times faster than reading aloud on an RTX 3080.", g.name),
    };
    let vk_note = if !cfg!(windows) { "Only on Windows for now.".to_string() } else if !vk_pack { "Install the graphics card voice engine in Settings, Features. It works on NVIDIA, AMD, Intel and built-in graphics.".to_string() }
        else if devices.is_empty() { "No Vulkan graphics card was found. Update your graphics driver.".to_string() }
        else { "About 20 times faster than reading aloud on an RTX 3080. English, Spanish, French, Italian and Portuguese only. Not tested on AMD or Intel yet.".to_string() };
    Ok(json!({
        "lanes": [
            { "id": "cpu", "name": "Processor", "available": cpu_ready, "note": if cpu_ready { "About 2 times faster than reading aloud with 8 threads. Reads every language." } else { "Download the Kokoro voice first (Settings, Features)." } },
            { "id": "cuda", "name": "NVIDIA graphics card", "available": cuda_pack && gpu.as_ref().is_some_and(|g| g.driver_ok()), "note": cuda_note },
            { "id": "vulkan", "name": "Graphics card (Vulkan)", "available": vk_pack && !devices.is_empty(), "note": vk_note },
        ],
        "devices": devices, "default": default, "device": wanted,
    }))
}

/// The engine the starter voices use: the built-in one where this build has it, else a Kokoro server.
fn default_engine() -> &'static str { if cfg!(feature = "local-kokoro") { "kokoro-local" } else { "kokoro-remote" } }

/// The engine a voice profile names, and how many requests it may have in flight. This only reads settings, so it is
/// quick; the returned closure does the slow part (loading a model) and must run off the main thread and without the library lock.
fn engine(app: &AppHandle, l: &Library, id: &str) -> Res<Box<dyn FnOnce() -> Built + Send>> {
    let cfg = &l.settings;
    if id == "kokoro-vulkan" {
        let dir = vulkan::dir(&l.paths.root.join("models"));
        if !vulkan::installed(&dir) { return Err("Install the graphics card voice engine first (Settings, Features).".into()); }
        let wanted = cfg.int("vulkanDevice").max(0) as usize;
        return Ok(Box::new(move || {
            let devices = vulkan::devices_cached(&dir);
            let device = devices.iter().find(|d| d.index == wanted).or(devices.first()).ok_or("No Vulkan graphics card was found. Update your graphics driver, or use the processor.")?;
            Ok((Arc::new(vulkan::VulkanKokoro::start(&dir, device, 2).map_err(s)?) as Arc<dyn Engine>, 2))
        }));
    }
    // "kokoro-local" follows the Settings device; the lanes "kokoro-local:cpu" and "kokoro-local:cuda" name it.
    if let Some(lane) = id.strip_prefix("kokoro-local") {
        #[cfg(feature = "local-kokoro")]
        {
            let files = local::find_model(&l.paths.root.join("models")).ok_or("Download the Kokoro model first (Kokoro tab).")?;
            let (w, t) = (cfg.int("desktopWorkers").max(1) as usize, cfg.int("desktopThreads").max(1) as usize);
            let wanted = if lane.is_empty() { cfg.str("localDevice") } else { lane[1..].to_string() };
            let device = pick_device(app, &wanted, &files);
            return Ok(Box::new(move || Ok((Arc::new(local::LocalKokoro::new(&local::LocalConfig { files, device, workers: w, threads: t }).map_err(s)?) as Arc<dyn Engine>, w))));
        }
        #[cfg(not(feature = "local-kokoro"))]
        { let _ = lane; return Err("This build has no built-in Kokoro. Use a server, or build with the local-kokoro feature (see RUNNING.md).".into()); }
    }
    if let Some(lang) = id.strip_prefix("piper-") {
        #[cfg(feature = "local-kokoro")]
        {
            let e = kikiyomu_core::tts::piper::entry(lang).ok_or("Unknown Piper voice.")?;
            let files = kikiyomu_core::tts::piper::Files::find(&e.dir(&l.paths.root.join("models"))).ok_or("Download this voice first (Voices, More languages).")?;
            let threads = cfg.int("desktopThreads").max(1) as usize;
            return Ok(Box::new(move || Ok((Arc::new(local::LocalPiper::new(&files, threads)) as Arc<dyn Engine>, 1))));
        }
        #[cfg(not(feature = "local-kokoro"))]
        return Err(format!("This build has no built-in voices (needed for {lang})."));
    }
    if let Some((_, n)) = id.split_once('#') {
        let n: i64 = n.parse().map_err(s)?;
        let cfg = providers::list(&l.db).map_err(s)?.into_iter().find(|p| p.id == n).ok_or("This voice uses a provider that was removed. Pick another voice.")?;
        let e = providers::HttpEngine::new(cfg, key_store(app).get(n));
        let cap = e.max_parallel();
        return Ok(Box::new(move || Ok((Arc::new(e) as Arc<dyn Engine>, cap))));
    }
    let cap = cfg.int("remoteParallel").max(1) as usize;
    let e = RemoteEngine::new("Server", &cfg.str("serverUrl"), Some(auth(app)), cap);
    Ok(Box::new(move || Ok((Arc::new(e) as Arc<dyn Engine>, cap))))
}

/// Turns books into audio. Each book is read with the voice profile for its language (`profile` overrides it).
/// Books that use the same engine run together and share its request limit. Everything slow (loading a voice model,
/// speaking, encoding) runs on background threads; the UI hears about it through `generating` and `generated` events.
#[tauri::command(async)]
pub fn generate(app: AppHandle, st: State<App>, book_ids: Vec<i64>, profile: Option<i64>, lane: Option<String>) -> Res<usize> {
    type Group = (String, Vec<(i64, kikiyomu_core::tts::scheduler::JobSpec)>, [Option<i64>; 3], Tweaks);
    let explicit = lane.is_some();
    if !has_ffmpeg() { return Err("ffmpeg was not found. Put it next to the Kikiyomu program, or on PATH.".into()); }
    let (groups, at_once, bitrate, pauses) = st.with(|l| {
        let lane = lane.or_else(|| Some(l.settings.str("defaultLane")).filter(|d| !d.is_empty()));
        profiles::ensure_defaults(&l.db, &mut l.settings, default_engine())?;
        let mut groups: Vec<Group> = vec![];
        // Work out every book first, so one that cannot be made (no voice, a lane that cannot read it) queues none of them.
        let mut plans = vec![];
        for id in &book_ids {
            let mut spec = l.build_job(*id, "", 1.0)?;
            let lang: String = spec.lang.chars().take(2).collect::<String>().to_lowercase();
            let p = profiles::pick(&l.db, &l.settings, &lang, profile)?.ok_or_else(|| kikiyomu_core::Error::Msg(format!("No voice is set up for \"{lang}\". Open Voices, More languages, to download one.")))?;
            (spec.speed, spec.lang) = (p.speed as f32, lang.clone());
            let (engine_id, voice, notice) = place(&p.engine, &p.voice, lane.as_deref(), &lang, explicit).map_err(kikiyomu_core::Error::Msg)?;
            if let Some(n) = notice { let _ = app.emit("notice", format!("{n} \"{}\" uses the voice's own engine instead.", spec.title)); }
            spec.voice = voice;
            plans.push((spec, p, engine_id));
        }
        for (spec, p, engine_id) in plans {
            let job = l.queue_job(&spec)?;
            let pauses = [p.sentence_ms, p.paragraph_ms, p.chapter_ms];
            let tweaks = profiles::recipe(&l.settings, p.id).map_or(Tweaks::new(0.0, 1.0), |r| Tweaks::new(r.pitch, r.volume));
            match groups.iter_mut().find(|g| g.0 == engine_id && g.2 == pauses && g.3 == tweaks) {
                Some(g) => g.1.push((job, spec)),
                None => groups.push((engine_id, vec![(job, spec)], pauses, tweaks)),
            }
        }
        let c = &l.settings;
        Ok((groups, [c.int("booksAtOnce"), c.int("booksAtOnceCuda"), c.int("booksAtOnceVulkan")].map(|n| n.max(1) as usize), c.int("bitrateKbps") as u32 * 1000, [c.int("sentencePauseMs"), c.int("paragraphPauseMs"), c.int("chapterPauseMs")]))
    })?;
    let mut started = 0;
    for (engine_id, jobs, own, tweaks) in groups {
        let build = st.with(|l| engine(&app, l, &engine_id).map_err(kikiyomu_core::Error::Msg))?;
        started += jobs.len();
        let (lib, app) = (st.lib.clone(), app.clone());
        let books_at_once = match engine_id.as_str() { "kokoro-vulkan" => at_once[2], "kokoro-local:cuda" => at_once[1], _ => at_once[0] };
        let lane = st.with(|l| Ok(lane_label(&engine_id, &l.settings.str("localDevice"))))?;
        // If the graphics card engine cannot start, the processor takes the books and the user is told why.
        let fallback = (engine_id == "kokoro-vulkan").then(|| st.with(|l| engine(&app, l, "kokoro-local:cpu").map_err(kikiyomu_core::Error::Msg)).ok()).flatten();
        std::thread::spawn(move || {
            let ids: std::collections::HashMap<i64, i64> = jobs.iter().map(|(j, spec)| (spec.book_id, *j)).collect();
            let specs: Vec<_> = jobs.into_iter().map(|(_, spec)| spec).collect();
            let fail = |why: &str| {
                if let Some(l) = lib.lock().unwrap().as_ref() { for j in ids.values() { let _ = l.set_job_status(*j, "failed", Some(why), None); } }
                let _ = app.emit("generated", ());
            };
            if let Some(l) = lib.lock().unwrap().as_ref() { for j in ids.values() { let _ = l.set_job_status(*j, "running", None, None); } }
            for spec in &specs { let _ = app.emit("generating", json!({ "book_id": spec.book_id, "done": 0, "total": 0, "stage": "Loading the voice", "lane": lane })); }
            let (mut engine_id, mut lane, mut specs) = (engine_id, lane, specs);
            let (eng, cap) = match build() {
                Ok(b) => b,
                Err(e) => {
                    let converted: Option<Vec<_>> = specs.iter().map(|x| kikiyomu_core::tts::kokoro::local_voice(&x.voice).ok().map(|v| { let mut x = x.clone(); x.voice = v; x })).collect();
                    match (fallback, converted) {
                        (Some(fb), Some(c)) if specs.iter().all(|x| vulkan::reads(&x.lang)) => match fb() {
                            Ok(b) => {
                                let _ = app.emit("notice", format!("{e} Using the processor instead."));
                                (engine_id, lane, specs) = ("kokoro-local:cpu".into(), lane_label("kokoro-local:cpu", "cpu"), c);
                                for spec in &specs { let _ = app.emit("generating", json!({ "book_id": spec.book_id, "done": 0, "total": 0, "stage": "Loading the voice", "lane": lane })); }
                                b
                            }
                            Err(_) => return fail(&e),
                        },
                        _ => return fail(&e),
                    }
                }
            };
            // One gate per engine for the whole program, so books started at different times still share its limit.
            let gate = { let st = app.state::<App>(); let mut g = st.gates.lock().unwrap(); match g.get(&engine_id) { Some((c, gate)) if *c == cap => gate.clone(), _ => { let n = Arc::new(Gate::new(cap)); g.insert(engine_id.clone(), (cap, n.clone())); n } } };
            let pick = |own: Option<i64>, default: i64| own.unwrap_or(default) as u32;
            let cfg = Config { books_at_once, bitrate, sentence_ms: pick(own[0], pauses[0]), paragraph_ms: pick(own[1], pauses[1]), chapter_ms: pick(own[2], pauses[2]), ..Config::default() };
            let eng = if tweaks.is_neutral() { eng } else { Arc::new(Tweaked { inner: eng, tweaks }) as Arc<dyn Engine> };
            let sched = Arc::new(Scheduler::new(eng, gate, Arc::new(Ffmpeg::locate()), cfg));
            app.state::<App>().running.lock().unwrap().push(sched.clone());
            // The library is locked only to read its paths, never while speaking.
            let Some(paths) = lib.lock().unwrap().as_ref().map(|l| l.paths.clone()) else { return };
            // Per book: when it started, and the last numbers it reported, for the speed figures and the summary.
            let seen: Mutex<std::collections::HashMap<i64, (std::time::Instant, Stats)>> = Mutex::new(Default::default());
            let outcomes = sched.run(&paths, specs.clone(), &|ev| {
                match ev {
                    Event::Chunks { book_id, done, total, stats } => {
                        let mut m = seen.lock().unwrap();
                        let entry = m.entry(book_id).or_insert_with(|| (std::time::Instant::now(), stats));
                        entry.1 = stats;
                        let _ = app.emit("generating", json!({ "book_id": book_id, "done": done, "total": total, "elapsed_ms": entry.0.elapsed().as_millis() as u64,
                            "chars_done": stats.chars_done, "total_chars": stats.total_chars, "fresh_chars": stats.fresh_chars, "fresh_ms": stats.fresh_ms, "chapter": stats.chapter, "chapters": stats.chapters, "lane": lane }));
                    }
                    Event::Started { book_id } => { seen.lock().unwrap().insert(book_id, (std::time::Instant::now(), Stats::default())); let _ = app.emit("generating", json!({ "book_id": book_id, "done": 0, "total": 0, "stage": "Starting", "lane": lane })); }
                    _ => {}
                }
            });
            // Finished: let go of the scheduler so its engine (a model in memory, or a graphics card server) is released.
            app.state::<App>().running.lock().unwrap().retain(|x| !Arc::ptr_eq(x, &sched));
            if let Some(l) = lib.lock().unwrap().as_mut() {
                let seen = seen.into_inner().unwrap();
                for (book_id, out) in &outcomes {
                    let spec = specs.iter().find(|x| x.book_id == *book_id).unwrap();
                    if let Err(e) = l.finish_job(ids[book_id], spec, out) { let _ = l.set_job_status(ids[book_id], "failed", Some(&e.to_string()), None); }
                    if let (Outcome::Done(_), Some((t0, st))) = (out, seen.get(book_id)) { remember_summary(l, *book_id, t0.elapsed().as_secs(), st, lane); }
                }
            }
            let _ = app.emit("generated", ());
        });
    }
    Ok(started)
}

// ----------------------------------------------------------------------------------- web stories

/// Runs one story job on its own thread and reports with `story-progress` and `story-done`.
/// The library is locked only for the quick database steps, never while waiting for a site.
fn story_job<F>(app: &AppHandle, st: &App, job: F) -> Res<()>
where F: FnOnce(&PoliteHttp, &Arc<Mutex<Option<Library>>>, &dyn Fn(&str, usize, usize)) -> kikiyomu_core::Result<String> + Send + 'static {
    let lib = st.lib.clone();
    let cache = st.with(|l| Ok(l.paths.cache().join("web")))?;
    let mut slot = st.story_job.lock().unwrap();
    if slot.is_some() { return Err("A story is already being fetched. Wait for it to finish.".into()); }
    let mut http = PoliteHttp::new(&cache);
    let a = app.clone();
    http.on_wait = Box::new(move |m| { let _ = a.emit("story-progress", json!({ "message": m, "done": 0, "total": 0 })); });
    let http = Arc::new(http);
    *slot = Some(http.clone());
    drop(slot);
    let app = app.clone();
    std::thread::spawn(move || {
        let a = app.clone();
        let progress = move |m: &str, done: usize, total: usize| { let _ = a.emit("story-progress", json!({ "message": m, "done": done, "total": total })); };
        let out = job(&http, &lib, &progress);
        if out.is_ok() { let _ = std::fs::remove_dir_all(&cache); }
        *app.state::<App>().story_job.lock().unwrap() = None;
        let _ = app.emit("story-done", match out { Ok(m) => json!({ "ok": true, "message": m }), Err(e) => json!({ "ok": false, "message": e.to_string() }) });
    });
    Ok(())
}

fn story_options(st: &App, url: &str) -> Res<web::Options> {
    let site = sites::detect(url).ok_or("This link is not from Archive of Our Own or Syosetu.")?;
    st.with(|l| Ok(web::Options::from_settings(&l.settings, site)))
}

/// What a link is, before downloading it.
#[tauri::command]
pub async fn story_preview(st: State<'_, App>, url: String) -> Res<web::Preview> {
    let (o, lib, cache) = (story_options(&st, &url)?, st.lib.clone(), st.with(|l| Ok(l.paths.cache().join("web")))?);
    tauri::async_runtime::spawn_blocking(move || {
        let mut p = web::preview_remote(&PoliteHttp::new(cache), &url, o).map_err(s)?;
        if let (Some(l), Some(m)) = (lib.lock().unwrap().as_ref(), p.meta.as_ref()) { p.existing_book = web::book_of(&l.db, &m.url); }
        Ok(p)
    }).await.map_err(s)?
}

#[tauri::command(async)]
pub fn story_download(app: AppHandle, st: State<App>, urls: Vec<String>, follow: bool, auto_audio: bool) -> Res<()> {
    let opts = urls.iter().map(|u| story_options(&st, u)).collect::<Res<Vec<_>>>()?;
    story_job(&app, &st, move |http, lib, progress| {
        let mut done = vec![];
        for (url, o) in urls.iter().zip(opts) {
            let (meta, chapters) = web::fetch_story(http, url, o, true, progress)?;
            let g = lib.lock().unwrap();
            let l = g.as_ref().ok_or_else(|| kikiyomu_core::Error::Msg("The library was closed.".into()))?;
            done.push(web::save_story(&l.db, &l.paths, &meta, &chapters, o, follow, auto_audio)?);
        }
        Ok(match done.as_slice() { [d] => format!("Added {} ({} chapters).", d.title, d.chapters), many => format!("Added {} stories.", many.len()) })
    })
}

#[tauri::command(async)]
pub fn stories(st: State<App>) -> Res<Vec<web::SourceRow>> { st.with(|l| web::sources(&l.db)) }

#[tauri::command(async)]
pub fn story_follow(st: State<App>, id: i64, followed: bool, auto_audio: bool, include_notes: bool) -> Res<()> { st.with(|l| web::set_follow(&l.db, id, followed, auto_audio, include_notes)) }

fn check_sources(lib: &Arc<Mutex<Option<Library>>>, http: &PoliteHttp, ids: &[i64], progress: &dyn Fn(&str, usize, usize)) -> kikiyomu_core::Result<String> {
    let gone = || kikiyomu_core::Error::Msg("The library was closed.".into());
    let mut news = vec![];
    for id in ids {
        let (plan, paths) = { let g = lib.lock().unwrap(); let l = g.as_ref().ok_or_else(gone)?; (web::plan_update(&l.db, &l.settings, *id)?, l.paths.clone()) };
        let found = web::fetch_update(http, &paths, &plan, progress)?;
        let g = lib.lock().unwrap();
        let l = g.as_ref().ok_or_else(gone)?;
        let msg = web::finish_update(&l.db, &l.paths, plan, found)?;
        if msg != "No new chapters." { news.push(msg); }
    }
    Ok(if news.is_empty() { "No new chapters.".into() } else { news.join("\n") })
}

#[tauri::command(async)]
pub fn story_check(app: AppHandle, st: State<App>, id: i64) -> Res<()> { story_job(&app, &st, move |http, lib, progress| check_sources(lib, http, &[id], progress)) }

/// Checks the followed stories that are due. Runs quietly: nothing happens when none is due or checks are off.
#[tauri::command(async)]
pub fn story_check_due(app: AppHandle, st: State<App>) -> Res<()> {
    let ids = st.with(|l| if l.settings.bool("updateChecks") { web::due(&l.db, l.settings.int("updateIntervalHours").max(1), kikiyomu_core::library::now_ms()) } else { Ok(vec![]) })?;
    if ids.is_empty() { return Ok(()); }
    story_job(&app, &st, move |http, lib, progress| check_sources(lib, http, &ids, progress))
}

#[tauri::command(async)]
pub fn story_cancel(st: State<App>) { if let Some(h) = st.story_job.lock().unwrap().as_ref() { h.cancelled.store(true, std::sync::atomic::Ordering::SeqCst); } }

// ------------------------------------------------------------------- dictionaries and vocabulary

#[tauri::command(async)]
pub fn dictionaries(st: State<App>) -> Res<Vec<dict::DictInfo>> { st.with(|l| dict::list(&l.db)) }

/// Indexing a big dictionary takes a while, so it runs off the main thread. Returns a sentence for the user.
#[tauri::command]
pub async fn import_dictionary(st: State<'_, App>, files: Vec<String>, lang: String) -> Res<String> {
    let lib = st.lib.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let g = lib.lock().unwrap();
        let l = g.as_ref().ok_or("Open a library folder first.")?;
        dict::import(&l.db, &l.paths, &files.into_iter().map(PathBuf::from).collect::<Vec<_>>(), &lang).map_err(s)
    }).await.map_err(s)?
}

#[tauri::command(async)]
pub fn set_dictionary_enabled(st: State<App>, id: i64, on: bool) -> Res<()> { st.with(|l| dict::set_enabled(&l.db, id, on)) }

#[tauri::command(async)]
pub fn remove_dictionary(st: State<App>, id: i64) -> Res<()> { st.with(|l| dict::remove(&l.db, &l.paths, id)) }

#[tauri::command(async)]
pub fn lookup(st: State<App>, selected: String, following: String, lang: String) -> Res<dict::Lookup> { st.with(|l| dict::lookup(&l.db, &selected, &following, &lang)) }

#[tauri::command(async)]
pub fn save_word(st: State<App>, word: dict::Word) -> Res<i64> { st.with(|l| dict::save_word(&l.db, &word)) }

#[tauri::command(async)]
pub fn vocabulary(st: State<App>, query: String) -> Res<Vec<dict::Word>> { st.with(|l| dict::vocabulary(&l.db, &query)) }

#[tauri::command(async)]
pub fn delete_word(st: State<App>, id: i64) -> Res<()> { st.with(|l| dict::delete_word(&l.db, id)) }

#[tauri::command(async)]
pub fn export_vocabulary(st: State<App>, to: String) -> Res<()> { st.with(|l| Ok(std::fs::write(&to, dict::vocabulary_csv(&l.db)?)?)) }

// ------------------------------------------------------------------------ voices and providers

#[tauri::command(async)]
pub fn profiles(st: State<App>) -> Res<Value> {
    st.with(|l| {
        profiles::ensure_defaults(&l.db, &mut l.settings, default_engine())?;
        Ok(json!({ "profiles": profiles::list(&l.db)?, "defaults": l.settings.value("voiceForLang").cloned().unwrap_or(json!({})),
                   "custom": l.settings.value("customVoices").cloned().unwrap_or(json!({})), "starters": kokoro::STARTERS, "genres": kokoro::genres(),
                   "voices": kokoro::NAMES.iter().map(|n| { let (lang, accent, who) = kokoro::describe(n).unwrap_or(("en", "", "")); json!({ "name": n, "label": kokoro::display(n), "lang": lang, "accent": accent, "who": who }) }).collect::<Vec<_>>() }))
    })
}

/// The Piper voices for languages Kokoro lacks, with whether each is downloaded.
#[tauri::command(async)]
pub fn piper_voices(st: State<App>) -> Res<Value> {
    st.with(|l| Ok(json!(kikiyomu_core::tts::piper::catalog().iter().map(|e| json!({ "lang": e.lang, "native": e.native, "english": e.english, "name": e.name, "who": e.who, "quality": e.quality, "size_mb": e.size_mb,
        "installed": kikiyomu_core::tts::piper::Files::find(&e.dir(&l.paths.root.join("models"))).is_some() })).collect::<Vec<_>>())))
}

/// After a Piper voice is downloaded: adds it to the voice list, as the default for its language when there is none.
fn add_piper_profile(st: &App, lang: &str) -> Res<()> {
    let e = kikiyomu_core::tts::piper::entry(lang).ok_or("Unknown voice.")?;
    st.with(|l| {
        let engine = format!("piper-{lang}");
        let id = match profiles::list(&l.db)?.into_iter().find(|p| p.engine == engine) {
            Some(p) => p.id,
            None => profiles::save(&l.db, &profiles::VoiceProfile { id: 0, name: format!("{} ({})", e.native, e.name), engine, voice: e.name.clone(), lang: lang.into(), speed: 1.0, sentence_ms: None, paragraph_ms: None, chapter_ms: None })?,
        };
        let mut by = l.settings.value("voiceForLang").and_then(Value::as_object).cloned().unwrap_or_default();
        if !by.contains_key(lang) { by.insert(lang.into(), json!(id)); l.settings.set("voiceForLang", Value::Object(by)); l.settings.save()?; }
        Ok(())
    })
}

/// The text the built-in engine stores for a voice, for example "3:af_heart".
#[tauri::command(async)]
pub fn local_voice(name: String) -> Res<String> { kokoro::local_voice(&name).map_err(s) }

#[tauri::command(async)]
pub fn save_profile(st: State<App>, profile: profiles::VoiceProfile) -> Res<i64> { st.with(|l| profiles::save(&l.db, &profile)) }

/// Saves a voice made in the voice maker (a blend of Kokoro voices, with pitch and volume).
#[tauri::command(async)]
pub fn save_custom_voice(st: State<App>, profile: profiles::VoiceProfile, recipe: profiles::Recipe) -> Res<i64> { st.with(|l| profiles::save_custom(&l.db, &mut l.settings, &profile, &recipe)) }

#[tauri::command(async)]
pub fn delete_profile(st: State<App>, id: i64) -> Res<()> { st.with(|l| profiles::delete(&l.db, &mut l.settings, id)) }

/// Speaks a sample with a saved voice and returns the path of the audio file.
#[tauri::command]
pub async fn preview_profile(app: AppHandle, id: i64) -> Res<String> {
    let st = app.state::<App>();
    let (p, r) = st.with(|l| { let p = profiles::list(&l.db)?.into_iter().find(|p| p.id == id); Ok((p, profiles::recipe(&l.settings, id))) })?;
    let p = p.ok_or("That voice was removed.")?;
    sample(&app, &p.engine, &p.voice, &p.lang, p.speed, r.map_or(Tweaks::new(0.0, 1.0), |r| Tweaks::new(r.pitch, r.volume))).await
}

/// Speaks a sample of a voice that is not saved yet (from the voice maker).
#[tauri::command]
pub async fn preview_draft(app: AppHandle, engine: String, lang: String, speed: f64, recipe: profiles::Recipe) -> Res<String> {
    let voice = profiles::voice_text(&engine, &recipe.parts).map_err(s)?;
    sample(&app, &engine, &voice, &lang, speed, Tweaks::new(recipe.pitch, recipe.volume)).await
}

/// What a loaded preview engine was built for; when any of it changes the engine is built again.
fn preview_key(l: &Library, engine_id: &str) -> String { format!("{engine_id}|{}|{}|{}", l.settings.str("localDevice"), l.settings.int("desktopThreads"), l.settings.int("desktopWorkers")) }

/// Loads the built-in engine in the background (the Voices screen asks when it opens), so the first preview does not wait for the model.
#[tauri::command]
pub async fn warm_preview(app: AppHandle) -> Res<()> {
    if !cfg!(feature = "local-kokoro") { return Ok(()); }
    let st = app.state::<App>();
    let (build, cfg) = st.with(|l| Ok((engine(&app, l, "kokoro-local").map_err(kikiyomu_core::Error::Msg)?, preview_key(l, "kokoro-local"))))?;
    if st.preview_engine.lock().unwrap().as_ref().is_some_and(|c| c.0 == cfg) { return Ok(()); }
    tauri::async_runtime::spawn_blocking(move || -> Res<()> { let e = build()?.0; *app.state::<App>().preview_engine.lock().unwrap() = Some((cfg, e)); Ok(()) }).await.map_err(s)?
}

/// Speaks the sample sentence for the voice's language. The finished audio is kept on disk by voice, speed and text, and the
/// loaded engine is kept in memory, so the second preview of anything is instant and the first of a new voice skips loading the model.
async fn sample(app: &AppHandle, engine_id: &str, voice: &str, lang: &str, speed: f64, tweaks: Tweaks) -> Res<String> {
    let st = app.state::<App>();
    let (build, dir, cfg) = st.with(|l| Ok((engine(app, l, engine_id).map_err(kikiyomu_core::Error::Msg)?, l.paths.cache().join("tts"), preview_key(l, engine_id))))?;
    let (voice, lang, text) = (voice.to_string(), lang.to_string(), kokoro::sample(lang));
    let file = dir.join(format!("preview-{:016x}.wav", {
        use std::hash::{Hash, Hasher};
        let mut h = std::collections::hash_map::DefaultHasher::new();
        (&cfg, &voice, text, speed.to_bits(), tweaks.pitch.to_bits(), tweaks.volume.to_bits()).hash(&mut h);
        h.finish()
    }));
    if file.exists() { return Ok(file.to_string_lossy().into_owned()); }
    let cached = st.preview_engine.lock().unwrap().clone().filter(|c| c.0 == cfg);
    let app = app.clone();
    tauri::async_runtime::spawn_blocking(move || -> Res<String> {
        let eng = match cached { Some(c) => c.1, None => { let e = build()?.0; *app.state::<App>().preview_engine.lock().unwrap() = Some((cfg, e.clone())); e } };
        let eng = Tweaked { inner: eng, tweaks };
        let pcm = eng.synth(text, &voice, &kikiyomu_core::tts::SynthParams { lang, speed: speed as f32 }).map_err(|e| e.to_string())?;
        std::fs::create_dir_all(&dir).map_err(s)?;
        std::fs::write(&file, audio::mono_wav(pcm.rate, &pcm.samples)).map_err(s)?;
        // Keep the newest 40 previews.
        let mut all: Vec<_> = std::fs::read_dir(&dir).map_err(s)?.flatten().filter(|e| e.file_name().to_string_lossy().starts_with("preview-")).filter_map(|e| Some((e.metadata().ok()?.modified().ok()?, e.path()))).collect();
        all.sort();
        for (_, old) in all.iter().rev().skip(40) { let _ = std::fs::remove_file(old); }
        Ok(file.to_string_lossy().into_owned())
    }).await.map_err(s)?
}

#[tauri::command(async)]
pub fn set_default_profile(st: State<App>, lang: String, id: i64) -> Res<()> {
    st.with(|l| {
        let mut m = l.settings.value("voiceForLang").and_then(Value::as_object).cloned().unwrap_or_default();
        m.insert(lang, json!(id));
        l.settings.set("voiceForLang", Value::Object(m));
        l.settings.save()
    })
}

#[tauri::command(async)]
pub fn providers(app: AppHandle, st: State<App>) -> Res<Value> {
    let keys = key_store(&app);
    st.with(|l| Ok(json!({ "kinds": providers::KINDS, "list": providers::list(&l.db)?.iter().map(|p| json!({ "id": p.id, "engine": p.engine_id(), "kind": p.kind, "name": p.name, "fields": p.fields, "has_key": keys.get(p.id).is_some() })).collect::<Vec<_>>() })))
}

#[tauri::command(async)]
pub fn add_provider(app: AppHandle, st: State<App>, kind: String, name: String, fields: serde_json::Map<String, Value>, key: String) -> Res<i64> {
    let id = st.with(|l| providers::add(&l.db, &kind, &name, &fields))?;
    key_store(&app).set(id, &key).map_err(s)?;
    Ok(id)
}

#[tauri::command(async)]
pub fn remove_provider(app: AppHandle, st: State<App>, id: i64) -> Res<()> {
    st.with(|l| providers::remove(&l.db, id))?;
    key_store(&app).set(id, "").map_err(s)
}

#[tauri::command(async)]
pub fn set_provider_key(app: AppHandle, id: i64, key: String) -> Res<()> { key_store(&app).set(id, &key).map_err(s) }

/// The voices an engine offers, for the voice picker. Empty when it cannot list them (type the name instead).
#[tauri::command]
pub async fn engine_voices(app: AppHandle, st: State<'_, App>, engine: String) -> Res<Vec<String>> {
    let (id, url, cfg) = st.with(|l| Ok((engine.clone(), l.settings.str("serverUrl"), providers::list(&l.db)?)))?;
    let auth = auth(&app);
    let key = key_store(&app);
    tauri::async_runtime::spawn_blocking(move || -> Res<Vec<String>> {
        match id.split_once('#') {
            Some((_, n)) => {
                let n: i64 = n.parse().map_err(s)?;
                let p = cfg.into_iter().find(|p| p.id == n).ok_or("That provider was removed.")?;
                providers::HttpEngine::new(p, key.get(n)).voices()
            }
            None if id == "kokoro-remote" => RemoteEngine::new("Server", &url, Some(auth), 1).voices(),
            None => Ok(vec![]),
        }
    }).await.map_err(s)?
}

#[tauri::command(async)]
pub fn stop_generating(st: State<App>) { stop_all(&st) }

/// Tells every running book to stop after the sentence in progress; finished chapters are kept on disk.
pub fn stop_all(st: &App) { for s in st.running.lock().unwrap().iter() { s.cancel.store(true, std::sync::atomic::Ordering::SeqCst); } st.running.lock().unwrap().clear(); }

/// Called as the app closes: stop the work and record that it is paused, so the next start finds it so.
pub fn on_exit(st: &App) { stop_all(st); vulkan::stop_all(); if let Some(l) = st.lib.lock().unwrap().as_ref() { let _ = l.pause_stale_jobs(); } }

// --------------------------------------------------------------------------- files to share

#[tauri::command(async)]
pub fn export_audiobook(st: State<App>, id: i64, to: String) -> Res<String> {
    st.with(|l| { let zip = l.export_bundle(id)?; std::fs::copy(&zip, &to)?; let _ = std::fs::remove_file(zip); Ok(to) })
}

#[tauri::command(async)]
pub fn export_backup(st: State<App>, books: bool, audiobooks: bool, password: Option<String>) -> Res<String> {
    st.with(|l| Ok(l.export_backup(&BackupOptions { books, audiobooks, dictionaries: true, models: false, password: password.filter(|p| !p.is_empty()) })?.to_string_lossy().into_owned()))
}

#[tauri::command(async)]
pub fn restore_backup(st: State<App>, file: String, password: Option<String>) -> Res<()> {
    let mut g = st.lib.lock().unwrap();
    let lib = g.take().ok_or("Open a library folder first.")?;
    let root = lib.paths.root.clone();
    match lib.restore_backup(file.as_ref(), password.as_deref().filter(|p| !p.is_empty())) {
        Ok(l) => { *g = Some(l); Ok(()) }
        Err(e) => { *g = Library::open(root).ok(); Err(e.to_string()) }
    }
}

/// Adds a backup to this library without replacing anything.
#[tauri::command(async)]
pub fn merge_backup(st: State<App>, file: String, password: Option<String>) -> Res<MergeReport> {
    st.with(|l| l.merge_backup(file.as_ref(), password.as_deref().filter(|p| !p.is_empty())))
}

// ---------------------------------------------------------------------------- engines

/// A token typed by the user. An empty one goes back to the app's own token, which it asks the server for.
#[tauri::command(async)]
pub fn set_token(app: AppHandle, token: String) {
    let a = auth(&app);
    if token.trim().is_empty() { a.clear() } else { a.set_manual(&token) }
}

/// Checks the server address from the Kokoro tab: (reachable, latency ms, error).
#[tauri::command(async)]
pub fn server_check(app: AppHandle, url: String) -> Value {
    let (ok, ms, err) = RemoteEngine::new("Server", &url, Some(auth(&app)), 1).health();
    json!({ "ok": ok, "ms": ms, "error": err })
}

#[tauri::command(async)]
pub fn kokoro_status(st: State<App>) -> Res<Value> {
    st.with(|l| Ok(json!({ "installed": local::find_model(&l.paths.root.join("models")).is_some(), "name": local::find_model(&l.paths.root.join("models")).and_then(|m| m.model.parent().and_then(|d| d.file_name()).map(|n| n.to_string_lossy().into_owned())).unwrap_or_else(|| local::MODEL_NAME.into()) })))
}

// ------------------------------------------------------------------------------------------- features

fn model_dir(id: &str, l: &Library) -> PathBuf { l.paths.root.join("models").join(if id == "kokoro-full" { local::FULL_MODEL_NAME } else { local::MODEL_NAME }) }

fn installed(id: &str, l: &Library) -> bool {
    match id {
        "ffmpeg" => has_ffmpeg(),
        "kokoro" | "kokoro-full" => local::ModelFiles::find(&model_dir(id, l)).is_some(),
        "cuda" => features::catalog().ok().and_then(|c| c.into_iter().find(|f| f.id == "cuda")).is_some_and(|f| f.pack_installed(&exe_dir())),
        "vulkan" => vulkan::installed(&vulkan::dir(&l.paths.root.join("models"))),
        _ => false,
    }
}

/// The features this computer can use (see `features.json`), whether each is installed, and whether the first-run screen was answered.
#[tauri::command(async)]
pub fn features(st: State<App>) -> Res<Value> {
    let gpu = setup::nvidia_gpu();
    let machine = features::Machine { built_in_voice: cfg!(feature = "local-kokoro"), nvidia: gpu.is_some() };
    st.with(|l| {
        let list: Vec<Value> = features::catalog()?.into_iter().filter(|f| f.applies(&machine)).map(|f| {
            let old_driver = f.id == "cuda" && gpu.as_ref().is_some_and(|g| !g.driver_ok());
            let note = if old_driver { gpu.as_ref().map(|g| format!("Your NVIDIA driver ({}) is too old. Update it to {}.{} or newer, then come back.", g.driver, setup::MIN_DRIVER.0, setup::MIN_DRIVER.1)) } else { gpu.as_ref().filter(|_| f.id == "cuda").map(|g| format!("Found {} (driver {}).", g.name, g.driver)) };
            json!({
                "id": f.id, "label": f.label, "description": f.description, "size_mb": f.size_mb, "default_on": f.default_on, "note": note,
                "installed": installed(&f.id, l), "installable": f.installable() && !old_driver, "from_installer": f.id == "kokoro" && local::bundled_archive().is_some(),
                "restart": f.id == "cuda" && features::RESTART_NEEDED.load(std::sync::atomic::Ordering::SeqCst),
            })
        }).collect();
        Ok(json!({ "features": list, "setup_done": l.settings.bool("setupDone"), "gpu": gpu, "other_gpus": setup::other_gpus() }))
    })
}

/// Installs one feature on a background thread. Reports `{id, done, total}` on `feature-progress` and returns
/// which link worked (0 is the first; anything higher means the first one failed).
#[tauri::command]
pub async fn install_feature(app: AppHandle, st: State<'_, App>, id: String) -> Res<i64> {
    let piper = id.strip_prefix("piper-").and_then(kikiyomu_core::tts::piper::entry);
    let feature = match piper { Some(e) => e.feature(), None => features::catalog().map_err(s)?.into_iter().find(|f| f.id == id).ok_or("Unknown feature.")? };
    let dest = match id.as_str() {
        _ if piper.is_some() => st.with(|l| Ok(piper.unwrap().dir(&l.paths.root.join("models"))))?,
        "ffmpeg" => setup::user_bin_dir().join(if cfg!(windows) { "ffmpeg.exe" } else { "ffmpeg" }),
        "kokoro" | "kokoro-full" => st.with(|l| Ok(model_dir(&id, l)))?,
        "cuda" => exe_dir(),
        "vulkan" => st.with(|l| Ok(vulkan::dir(&l.paths.root.join("models"))))?,
        _ => return Err("This feature cannot be installed yet.".into()),
    };
    let bundled = (id == "kokoro").then(local::bundled_archive).flatten();
    if !st.installing.lock().unwrap().insert(id.clone()) { return Err("This is already being installed.".into()); }
    st.cancel_install.store(false, std::sync::atomic::Ordering::SeqCst);
    let cancel = st.cancel_install.clone();
    let mut report = report(&app, "feature-progress", id.clone());
    let done = tauri::async_runtime::spawn_blocking(move || features::install(&feature, &dest, bundled.as_deref(), &cancel, &mut report)).await;
    st.installing.lock().unwrap().remove(&id);
    let used = done.map_err(s)?.map_err(s)?;
    if let Some(e) = piper { add_piper_profile(&st, &e.lang)?; }
    Ok(if used == usize::MAX { -1 } else { used as i64 })
}

/// Starts the program again, for what only takes effect after a restart (the graphics card pack).
#[tauri::command]
pub fn restart_app(app: AppHandle) { app.restart() }

#[tauri::command]
pub fn cancel_install(st: State<App>) { st.cancel_install.store(true, std::sync::atomic::Ordering::SeqCst); }

/// A progress callback that emits `{id, done, total}` at most once per 500 kB.
fn report(app: &AppHandle, event: &'static str, id: String) -> impl FnMut(u64, u64) {
    let (app, mut last) = (app.clone(), u64::MAX);
    move |done, total| { if done / 500_000 != last { last = done / 500_000; let _ = app.emit(event, json!({ "id": id, "done": done, "total": total })); } }
}

/// What this program needs to make the audiobooks asked for: `ffmpeg`, and `kokoro` when a chosen voice runs on this computer.
#[tauri::command(async)]
pub fn generate_needs(st: State<App>, book_ids: Vec<i64>) -> Res<Vec<&'static str>> {
    let mut need = vec![];
    if !has_ffmpeg() { need.push("ffmpeg"); }
    st.with(|l| {
        profiles::ensure_defaults(&l.db, &mut l.settings, default_engine())?;
        for id in &book_ids {
            let lang: String = l.build_job(*id, "", 1.0)?.lang.chars().take(2).collect::<String>().to_lowercase();
            let wants_local = profiles::pick(&l.db, &l.settings, &lang, None)?.is_some_and(|p| p.engine == "kokoro-local");
            if wants_local && local::find_model(&l.paths.root.join("models")).is_none() && !need.contains(&"kokoro") { need.push("kokoro"); }
        }
        Ok(())
    })?;
    Ok(need)
}

/// Tries every workers x threads split of the chosen cores on a short text and keeps the fastest.
#[tauri::command]
pub async fn kokoro_benchmark(app: AppHandle, st: State<'_, App>, cores: usize) -> Res<Value> {
    #[cfg(not(feature = "local-kokoro"))]
    { let _ = (app, st, cores); Err("This build has no built-in Kokoro.".into()) }
    #[cfg(feature = "local-kokoro")]
    {
        let (files, device) = st.with(|l| Ok((local::find_model(&l.paths.root.join("models")), l.settings.str("localDevice"))))?;
        let files = files.ok_or("Download the Kokoro model first.")?;
        let dev = pick_device(&app, &device, &files);
        tauri::async_runtime::spawn_blocking(move || {
            let text = "The quick brown fox jumps over the lazy dog. It was a bright cold day in April, and the clocks were striking thirteen.";
            let (w, t) = local::best_split(cores, |w, t| {
                let Ok(e) = local::LocalKokoro::new(&local::LocalConfig { files: files.clone(), device: dev.clone(), workers: w, threads: t }) else { return 0.0 };
                let p = kikiyomu_core::tts::SynthParams { lang: "en".into(), speed: 1.0 };
                let start = std::time::Instant::now();
                let audio: usize = std::thread::scope(|sc| (0..w * 2).map(|_| sc.spawn(|| e.synth(text, "3", &p).map(|p| p.samples.len()).unwrap_or(0))).collect::<Vec<_>>().into_iter().map(|h| h.join().unwrap()).sum());
                audio as f64 / 24000.0 / start.elapsed().as_secs_f64()
            });
            Ok(json!({ "workers": w, "threads": t }))
        }).await.map_err(s)?
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_lane_moves_kokoro_voices_and_leaves_other_engines_alone() {
        assert_eq!(place("kokoro-local", "3:af_heart", Some("vulkan"), "en", true).unwrap(), ("kokoro-vulkan".into(), "af_heart".into(), None));
        assert_eq!(place("kokoro-remote", "af_heart", Some("cuda"), "en", true).unwrap(), ("kokoro-local:cuda".into(), "3:af_heart".into(), None));
        assert_eq!(place("kokoro-local", "3:af_heart", Some("cpu"), "en", false).unwrap().0, "kokoro-local:cpu");
        assert_eq!(place("piper-de", "Thorsten", Some("vulkan"), "de", true).unwrap(), ("piper-de".into(), "Thorsten".into(), None));
        assert_eq!(place("kokoro-local", "3:af_heart", None, "en", false).unwrap().0, "kokoro-local");
    }

    #[test]
    fn the_vulkan_lane_refuses_scripts_it_cannot_read_but_a_default_only_falls_back() {
        assert!(place("kokoro-local", "37:jf_alpha", Some("vulkan"), "ja", true).unwrap_err().contains("Pick the processor"));
        let (engine, voice, notice) = place("kokoro-local", "37:jf_alpha", Some("vulkan"), "ja", false).unwrap();
        assert_eq!((engine.as_str(), voice.as_str()), ("kokoro-local", "37:jf_alpha"));
        assert!(notice.is_some());
        assert_eq!(place("kokoro-local", "37:jf_alpha", Some("cuda"), "ja", true).unwrap().1, "37:jf_alpha");
    }

    #[test]
    fn lanes_have_names_for_the_queue() {
        assert_eq!(lane_label("kokoro-vulkan", "cpu"), Some("Graphics card (Vulkan)"));
        assert_eq!(lane_label("kokoro-local", "cuda"), Some("NVIDIA graphics card"));
        assert_eq!(lane_label("piper-de", "cpu"), None);
    }
}
