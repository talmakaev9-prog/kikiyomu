# How it works

## Layout

```
ui (HTML, CSS, JS)  --invoke-->  crates/app (Tauri commands)  -->  crates/core (everything else)
```

The window is a web view. The screens in `ui` call Rust commands by name (`books`, `import`, `generate`, ...).
The commands in `crates/app/src/commands.rs` only unpack arguments and call `kikiyomu-core`. Nothing else lives there.

## Core modules

| Module | Job |
| --- | --- |
| `paths` | Folder layout of a library and safe file names. |
| `db` | SQLite, schema version 3, migration from versions 1 and 2. |
| `download` | Resumable download with a SHA-256 check. |
| `setup` | The list of what the app needs (ffmpeg, model, graphics card) and the ffmpeg download. |
| `settings` | `settings.json`, with defaults. Keys it does not know are kept. |
| `library` | One open library: list, progress, notes and bookmarks, delete, import, audiobook ZIPs, backups (replace or merge), generation jobs. |
| `importer` | Detects the format, reads title, author and cover, removes duplicates by content hash, copies the file in. |
| `text` | Turns a book into titled chapters of plain text (EPUB, FB2, FBZ, MOBI, AZW3, PDF; text and HTML were already turned into EPUB on import). |
| `convert` | Text, Markdown and HTML to EPUB (chapter guessing, inline Markdown). Also writes the EPUBs of web stories. |
| `tts` | The voice interface, sentence splitting and the shared request limit. |
| `tts::remote` | Kokoro-FastAPI over HTTP (the Kikiyomu server or your own). |
| `tts::auth` | The server token: registers by itself, and drops it only when the server says it does not know it. |
| `tts::providers` | OpenAI-style servers, AllTalk, ElevenLabs and Piper; their settings in `tts_providers`, keys in a file outside the database. |
| `tts::profiles` | Saved voices (engine, voice, speed, pauses) and which one reads each language. |
| `tts::audio`, `tts::limiter` | Turns WAV or raw audio at any rate into 24 kHz samples; spaces requests to stay under a provider's limit. |
| `tts::local` | Built-in Kokoro through sherpa-onnx: model files, download, CPU or CUDA, benchmark. |
| `tts::scheduler` | Runs several books at once on one shared voice limit; encodes AAC; builds the M4B. |
| `m4b` | Writes and reads M4B files with chapters. |
| `bundle` | Audiobook ZIPs (`bookheaven-bundle`, schema 1). |
| `backup` | Backups, with optional password encryption (`BHENC1`). |
| `dict` | Dictionary import (`dict::index`), word finding with Japanese, English and Russian base forms (`dict::deinflect`), lookup, saved words, Anki CSV. |
| `web` | Web stories: polite downloading (`web::http`), the two sites' pages (`web::sites`), saving as a book, update checks. |

The old names `.bookheaven`, `bookheaven.db`, `bookheaven-bundle` and `BHENC1` stay because files made by the phone apps use them. They are the only place the old name appears.

## Making an audiobook

1. `build_job` reads the book's text and splits it into chapters.
2. `queue_job` adds a row to `tts_jobs`, which the Queue screen shows.
3. The scheduler starts up to "Books at once" workers. Each takes the next job whose book is not already running, so two jobs for one book never overlap.
4. A chapter is cut into sentences. Sentences are spoken in parallel, but every request first takes a permit from one shared `Gate`. The gate size is the voice limit (the server's "requests at once", or the number of built-in voices). However many books run, the voice never sees more than that.
5. Each sentence is retried up to three times on network errors. A daily-limit or bad-token answer pauses the job instead and keeps the finished chapters.
6. The spoken sentences and pauses are joined and encoded to AAC by ffmpeg, one file per chapter in `audiobooks/<id>/.parts`.
7. `finalize` copies the AAC frames into one M4B with chapter marks (no second encode), writes `timing.json` and the `audiobooks` row, and removes `.parts`.

A paused or stopped job continues from the chapters already in `.parts/manifest.json`.

## Built-in Kokoro: cores, workers and threads

You choose how many processor cores to use. A voice is one Kokoro instance with some threads. The benchmark tries every way of splitting the cores into voices x threads (for 8 cores: 1x8, 2x4, 4x2, 8x1), speaks a test text with each, and keeps the one that makes the most audio per second. The result is saved as "Voices at once" and "Threads per voice".

## Compatibility with the phone apps

These are tested against files made by the Flutter code (`crates/core/tests`):

- Audiobook ZIPs from Android, iOS, Windows and Linux open: sizes and SHA-256 are checked, paths must stay inside the ZIP, and extraction stops at the declared size.
- Backups from all four platforms restore, including an old schema 1 database and a password-protected one.
- The M4B writer gives the same bytes as the Dart writer for the same input.
- A library folder opens as it is: the database is `.bookheaven/library.db`.

## Voices

A voice profile is an engine, a voice name, a speed and optional pause lengths, for one language. `generate` reads the book's language, takes the profile chosen for that language in the Voices tab, and builds that profile's engine. Books that need the same engine run together and share one request limit; a book in another language with another engine runs in its own group.

## Playing while generating

Each finished chapter is written to `audiobooks/<id>/.parts` with a manifest. Opening a book that is still being made offers the chapters that are ready. The list is read when the book is opened, so chapters that finish later show up the next time.

## Web stories

AO3 is read from its "entire work" page (one request, 8 seconds between requests), Syosetu from its API plus one page per episode (3 seconds between requests). Pages are kept on disk while a job runs, so an interrupted download resumes. A story becomes an EPUB with an "About" page and one file per chapter. Downloading the same story again rewrites its book in place, so reading progress and notes stay. An update check asks the site for the chapter count and last update first; only when something changed does it fetch. Syosetu adds the new episodes after the old ones read back from the EPUB. AO3 rebuilds every chapter, so author edits come along. One story job runs at a time, and the database is not held while waiting for a site.

## Reader

`ui/reader.js` drives foliate-js. `ui/reader-style.js` holds the four themes (ids match the phone: light, sepia, dark, black) plus "same as the app", and the CSS pushed into every book page. The colours are `!important` because books bring their own. Pages turn with the arrow keys, Page Up and Down, Space, a click on the left or right quarter of a page, or by scrolling in scroll mode. Keys pressed inside the book page are passed on to the window. The bar under the page has the chapter title, a slider and the percent; the position is saved after every page in the same locator JSON as the phone and restored on open.

## Long work never runs on the window's thread

Tauri runs a plain command on the thread that draws the window, so every command is `#[tauri::command(async)]` and runs on a worker. `generate` only reads the database and returns; loading the voice model, speaking and encoding run on their own thread, and the library lock is held only for short database steps. The UI follows with the `generating` event (stage, then chunks done of total) and stops a run with Stop all.

## Setup and installer

The installer installs only the program. On the first start `ui/setup.js` shows each extra as a card (ffmpeg, the built-in voice, a GPU pack when an NVIDIA card is found) with a description, size and a checkbox. Useful ones are ticked. "Install selected" downloads them with progress and speed; Cancel keeps the partial file so the next try carries on. "Not now" leaves everything off. Anything not installed shows "Not installed" with an Install button under Settings, Features, and "Make audiobook" offers to install what it is missing (`generate_needs`).

The list lives in one file, `crates/core/src/features.json`: per feature a size, the order of download links and a SHA-256 for each. The first link is the official pinned one. If it fails or the file is damaged, the next link is tried by itself (`features::install`, tested with a dead first link). An installer built with `-OfflineModel` carries the files, and they are used before any download. Set `KIKIYOMU_FEATURES` to a JSON file to test other links. The voice model has no second link.

## Where the library lives

The first start creates `Kikiyomu Library` next to the program (database, books, covers, audiobooks, cache, settings). If that folder cannot be written (Program Files, read-only disk) the library goes to `Documents\Kikiyomu` and Settings says so. The choice is remembered in `library-location.txt` next to the program, or in the app's config folder when that is not writable. Settings, Library location can open the folder, move the library, or open an existing one (a phone-app folder, an older Kikiyomu library). A move copies with progress, checks every file size, switches, and only then asks whether to delete the old copy. A cancelled or failed move leaves the old library untouched. Uninstalling the program does not touch the library. `location.rs` holds the logic and its tests. A move while an audiobook is being made is not blocked.

## What differs from the Flutter app

Not done:

- Other voice providers: Google Cloud TTS, Azure, Cartesia, Deepgram, Inworld, the phone's own voice and Pocket TTS. OpenAI-style servers (including AllTalk), ElevenLabs and Piper are done.
- Choosing a profile for a single book. The language decides; the command accepts a profile but no screen offers the choice.
- Web stories: signing in to AO3 (so works for logged-in users cannot be fetched), the browser check some sites ask for, the generic "any web page" source, the `download_jobs` queue (progress shows on the Stories screen instead), making audio of new chapters by itself ("auto audio" is stored but does nothing), and a generated cover.
- Read-along: the sentence is highlighted in a text panel below the player, not inside the reader view.
- Dictionaries: MDict (`.mdx`). Imports block other work on the database only while rows are written; indexing a large dictionary still takes minutes.
- Play while generating does not add chapters to an open player list as they finish.
- The built-in voice is not part of the default build (see RUNNING.md); the installer has it.
- The graphics card pack is Windows only (the Linux build of sherpa-onnx's GPU package exists but was not tried) and NVIDIA only.
- Per-book Pause in the queue is not possible: books made together share one scheduler, so Pause pauses all of them. Per-book Cancel only removes a book that is not running. Stop all asks first, and a book that is still running when it is pressed stays on the list until it has stopped.
- The player shows no "Voice: ..." line: the voice used is not stored with the audiobook.
- Page numbers in the reader are pages of the current chapter, with the percentage of the whole book.
- The setup screen opens only at start. There is no menu entry to run it again.

## Screens and look

`ui/style.css` starts with the colour tokens (light and dark, from the design: teal, amber, warm paper). Dark follows the system unless Settings, Appearance says otherwise (`appTheme`); the reader's own page colours (`readerTheme`: Light, Sepia, Dark, Pitch black, or follow the app) are chosen in the same place and in the reader's Aa panel. The sidebar (Library, Queue, Voices, Words, Stories, Settings, Ctrl 1 to 6) ends with the voice engine card from `ui/engine.js`: Ready or Working, where the voice runs (processor threads, the NVIDIA card, or a server), and the progress of what is being made. Library shows the book last read or listened to (`BookRow.last_at`) under "Continue", filter pills with counts, and covers with a status chip. Queue shows four numbers and a card per book. Settings is a list of sections; the voice engine settings that used to be on a Kokoro screen are under Voices & engine. Add books is a menu: choose files, import an export or backup (`import_archive`), or paste a link (AO3 or Syosetu). Extra audio folders are managed under Settings, Library folder.

Voices: twelve starter voices (four British, four American, French, Spanish, Japanese, Mandarin), the full 53-voice list with search and filters, genre recommendations (`tts/voices.json`, which also holds the preview sentences per language), a "How to make a voice" help card (`ui/voice-help.js`), a voice maker that blends any number of Kokoro voices with weights, speed, pitch, volume and pauses, and Preview on every voice (`tts::kokoro`, `tts::tweak`, `tts::profiles`). The built-in engine speaks one voice at a time, so a blend needs a Kokoro server.

## The graphics card pack

`features.json` entry `cuda` is a `dll-pack`: five downloads (the CUDA build of sherpa-onnx v1.12.9, then NVIDIA's cudart, cuBLAS, cuFFT and cuDNN zips from developer.download.nvidia.com, each with a second link on PyPI) of which only the named DLLs are kept. The sherpa-onnx CUDA build is made for CUDA 11.8 and cuDNN 8, so those are the versions fetched, not the newer ones. ``features::install_pack`` gathers all files in `pack.tmp` first, then swaps them in next to the program, moving a file that is already there (and may be in use) to `<name>.old`; the old copies are removed at the next start. All four voice-engine DLLs must be replaced together: the processor build of `sherpa-onnx-c-api.dll` with the graphics card `onnxruntime.dll` crashes the program.

Speed (RTX 3080): the small int8 model is no faster on the card than on the processor (0.5x and 0.6x real time). The full-precision model is, so installing the pack also installs it (`kokoro-full`), and `local::find_model` prefers it. A chapter of 320 s of audio took 131 s of work on the processor with the full model and 61 s on the card, 5.2x real time; end to end (voice loading, ffmpeg) 146 s against 71 s. `local::cuda_ready` loads the CUDA libraries before a card engine is made; if that fails the processor is used and the screen shows why, because a bad load inside the voice engine would close the whole program.

## What was checked and what was not

Checked by tests (`cargo test --workspace`: 84 unit tests and 5 compatibility tests, clippy clean; 4 Node tests): everything in `crates/core`, including a real ffmpeg encode, the path from an EPUB to an M4B with a fake voice, backups merging, the providers against a local test server, the dictionary formats and the story pages (AO3 and Syosetu pages are small fixtures written from the Dart code's selectors, not saved copies of the live sites). The timing lookup used by the read-along has two Node tests.
Checked on a real model: the built-in Kokoro on the processor (8 cores, a real chapter-length benchmark and a spoken sentence), after installing LLVM.
Checked by driving the real program (the debug exe, then the installed release exe, through WebView2's debugging port with scripted mouse and key events): theme (app, light, sepia, black), Page Down, Space, arrow keys, left and right click zones, scroll mode, chapter list, slider, position restored on reopen, the chapter title and percent; the setup screen with ffmpeg missing, then the real ffmpeg download and the real model download with checksums; Make audiobook with a fake server voice and with the built-in voice, with the window answering within 115 ms the whole time and Stop all working; the installer (silent install to a folder, files present, uninstall). The built-in voice made about 10 chunks a minute on this computer's processor, so a whole book takes hours; that is the speed of Kokoro on the processor, not a stall.

Not checked:

- The graphics card pack was tried on one computer (RTX 3080, driver 621.47, Windows 11). Other cards, older drivers, and a program folder that cannot be written (for example under Program Files) were not tried; the last gives a plain message.
- Any live site or paid service: AO3, Syosetu, ElevenLabs, OpenAI, Piper, AllTalk and the Kikiyomu server were only imitated by local test servers or fixtures.
- Playing audio, drag and drop, media keys, notes, and the Voices, Words and Stories screens were not clicked through. PDF reading in the window was not checked.
- Installing on a computer without WebView2 or the Visual C++ runtime. The hook that runs Microsoft's installer was written but never ran, because both were already present.
- The offline installer (`-OfflineModel`) and its install-from-the-copy path.
- The Linux packages and the GitHub workflow.
- Linux and macOS.


## Generation, speed figures and closing

- Nothing starts by itself. When the app opens, any book still marked queued or running from the last run is set to Paused ("Stopped when the app closed"), with its finished chapters kept; Queue has Resume per book and Resume all. Settings, Audio, "Resume unfinished audiobooks when the app starts" turns automatic resuming on (off by default).
- Closing the app stops the voices after the sentence in progress, records the books as paused and exits.
- Each progress event carries characters done, audio made, time elapsed and chapter; the UI works out speed (x real time, characters a minute) and the time left from the average blended with the last few seconds. A finished book keeps a short summary (time, audio, average speed).
- Previews: the sample is in the voice's language; the finished audio is cached on disk by voice, speed, pitch, volume and text, and the loaded engine is kept in memory (loaded in the background when the Voices screen opens).
- Every child program (ffmpeg, nvidia-smi, PowerShell) starts through `proc::command`, which hides the console window on Windows.
- AMD and Intel graphics are detected and shown in Settings, but not used: the speed-up is NVIDIA CUDA only. sherpa-onnx can use DirectML if built with `SHERPA_ONNX_ENABLE_DIRECTML`, and no prebuilt download exists.

## Languages

- Which language a book is in (`lang.rs`): its metadata when usable, else a guess from the first 4000 characters. Scripts decide Japanese, Chinese, Korean, Russian, Arabic, Hindi, Greek, Hebrew and Thai; common words decide among English, Spanish, French, German, Italian, Portuguese, Dutch, Swedish and Polish. A text that is plainly another script wins over wrong metadata; short or mixed text gives no guess and metadata (or English) is used.
- Voices: Kokoro (built in) covers English (US and UK), Japanese (5 voices, all in the default list), Mandarin, Spanish, French, Hindi, Italian and Brazilian Portuguese. The model has a dedicated text reader only for English and Chinese; the others are untested by ear.
- Piper (`tts/piper.rs`, `tts/piper.json`): one small int8 voice for 18 more languages, an optional download of about 21 MB each from the sherpa-onnx release, checked by SHA-256, kept in `models/piper/`. Voices screen, More languages. Korean and Thai have no download yet. Piper audio is 22050 Hz and is resampled to the 24000 Hz the scheduler uses.
- Text: sentences end at 。！？ and at Hindi and Arabic full stops without a following space; furigana readings (`<rt>`) are dropped so they are not read twice.
- Not built yet: right-to-left and vertical Japanese reader layout, dictionaries beyond the existing sources, interface translations.

## Engines and lanes

A book is made on one of three lanes, chosen in Make audiobook (Settings, Voices and engine, sets the default and what Resume uses). Each lane is its own engine with its own books-at-once setting, so books on different lanes are made at the same time.

| Lane | Engine | Needs | Measured here (same 1,491-character chapter, RTX 3080, 8 threads) |
|---|---|---|---|
| Processor | built-in Kokoro (sherpa-onnx) | the Kokoro voice | 2.3x real time; all languages |
| NVIDIA graphics card | built-in Kokoro with CUDA | the NVIDIA pack, a recent driver | 4.9x; all languages |
| Graphics card (Vulkan) | llama-voice.cpp server, Kokoro q8_0 GGUF | the Vulkan pack (about 290 MB, Settings, Features) | about 22x with start-up, 32x once running; English, Spanish, French, Italian, Portuguese only |

- The Vulkan engine (`tts/vulkan.rs`) runs `llama-voice-server` hidden on a random local port with a random key. It is stopped when the last book on it finishes, when the program closes, and by Windows if the program is killed (a job object). The first start on a computer takes about 20 seconds while the graphics driver prepares; later starts about a second.
- It names the graphics devices it sees; Settings lets you pick one (built-in or separate card). Not tested on AMD or Intel, only on the NVIDIA card here.
- Japanese, Chinese and Hindi text gives no sound in that engine (version 0.7.1), so a book picked for Vulkan in those languages is refused with a message, and a Vulkan default falls back to the voice's own engine with a notice. Its CPU mode crashes on the CPU used for testing ("illegal instruction"), so the processor lane stays on sherpa-onnx.
- Files: engine MIT licence, model Apache-2.0; both downloads are checked by SHA-256 (`features.json`, kind `files-pack`).
