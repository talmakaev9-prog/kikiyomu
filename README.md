# Kikiyomu

**A local-first ebook reader, web-novel downloader and audiobook maker, built with Flutter.**

Your books live in a folder you own. Kikiyomu reads them, can turn them into
audiobooks (on your phone, on your own server, or through a TTS provider you
choose), and plays them back with read-along text. No account, no cloud lock-in.

> **Made with AI:** this project was built with the help of AI (Claude, by
> Anthropic), directed and tested by its author. Expect rough edges, review the
> code before relying on it, and please report anything that looks wrong.

> **Status:** the Android app is the main, working product. The **web version is
> not finished** (see [Web version](#web-version-work-in-progress)). Contributions
> and forks are very welcome; see [Contributing](#contributing).

> **Desktop:** a Rust desktop app (Windows, Linux) lives in [`desktop-rs/`](desktop-rs/README.md).
> This README covers the Android app. The website is in a separate repository,
> [kikiyomu-website](https://github.com/talmakaev9-prog/kikiyomu-website).

## Features

- **Reader**: EPUB, MOBI, AZW3, FB2, CBZ (foliate-js in a WebView, fed by a
  loopback server that streams files from disk), PDF (pdfrx / PDFium), TXT,
  Markdown and HTML (turned into EPUB on import). KFX and DRM files are
  detected and declined with a clear message. Kikiyomu never removes DRM.
- **Library folder is the source of truth**: books, audiobooks, dictionaries,
  models, settings and a mirrored `library.db` all live in the folder you pick.
- **Story downloads**: AO3 (one request per work), Syosetu (Narou API +
  episode pages, keeps furigana), a generic "next chapter" crawler and JSON
  site recipes. Polite by design: per-site delays, Retry-After, back-off, no
  crawling. Follow stories for updates (WorkManager checks; new chapters are
  appended).
- **Audiobooks**: chunked pipeline with resumable jobs. Kokoro-FastAPI on a
  server, Pocket TTS and Kokoro on the phone via sherpa-onnx, the phone's own
  system voices, or bring-your-own cloud/self-hosted TTS providers. Hardware
  AAC encoding per chapter while synthesis continues, then a pure-Dart M4B
  writer (Nero `chpl` + QuickTime chapter track, cover, tags) and a
  `timing.json` for read-along.
- **Player**: just_audio + audio_service (lock screen, headset), smart resume,
  0.5-3x speed, sleep timer (minutes or end of chapter), chapter list, audio
  bookmarks, read-along text with sentence (and optional word) highlighting,
  play-while-generating.
- **Dictionary lookup**: StarDict, Yomitan, Wiktionary/kaikki JSONL and
  CC-CEDICT, indexed into SQLite. Longest-match + de-inflection for Japanese,
  longest-match + pinyin for Chinese, Wiktionary form tables + rules for
  Russian/English. Saved words export to Anki CSV.
- **Backup**: one `.bhbackup` (zip, optional AES-256-GCM with an Argon2id
  key). Restore by replace or merge (by content hash; furthest position wins).
- **Tablet and OLED friendly**: adaptive navigation (bar / rail / extended
  rail), facing-page PDF spreads, and a true-black "Pitch Black" theme.

## Web version (work in progress)

There is an experimental browser build (`lib/main_web.dart`, `lib/web_app/`,
`web/`). It is **not complete**: expect missing features, rough edges and bugs.
What exists so far:

- One sample book, Frankenstein from Project Gutenberg (public domain), in
  `web/books/frankenstein.epub`. Visitors cannot add their own books; the
  Android app is for that. Reading position stays in the browser.
- PDF reading through the same page-layout reader as Android; EPUB, MOBI,
  AZW3, FB2 and CBZ through foliate-js in an iframe.
- A start on in-browser audiobook generation (`web/tts/kokoro_worker.js`).

Build and try it locally:

```powershell
.\tool\build_web.ps1 -Local    # builds to build\web, served at /
.\tool\serve_web.ps1           # local test server on http://localhost:8000/
```

Anyone is free to pick this up, finish it, or take it in a different direction.
See [`docs/UPGRADE-NOTES.md`](docs/UPGRADE-NOTES.md) for how it is put together
and what still needs checking.

## Download

Website: <https://kikiyomu.pages.dev> (browser sample at <https://bookheaven.sutekihost.com>).

Prebuilt Android APKs are on the [Releases](../../releases) page. For almost
every phone, download `app-arm64-v8a-release.apk`, open it on the phone and
allow "Install unknown apps" when asked.

## Build the APK (Windows)

### 1. Install the tools (once)

1. **Flutter stable 3.38 or newer**: <https://docs.flutter.dev/get-started/install/windows/mobile>.
   Unzip it (e.g. `C:\src\flutter`) and add its `bin` folder to PATH.
2. **Android Studio**: install it, open it once, and in *SDK Manager* make
   sure these are installed: Android SDK Platform 36, Android SDK
   Command-line Tools, Android SDK Build-Tools, and NDK (Side by side).
3. In a new PowerShell window:
   ```powershell
   flutter doctor --android-licenses   # answer y to each
   flutter doctor                      # Android toolchain should be OK
   ```
   Git is also needed (Flutter uses it): <https://git-scm.com/download/win>.

### 2. Set up the project (once)

```powershell
cd path\to\bookheaven
Set-ExecutionPolicy -Scope Process Bypass   # lets the .ps1 scripts run in this window
.\setup.ps1
```

`setup.ps1` runs `flutter create` to add the standard Android files that are
not in this repository (Gradle wrapper, launcher icons, styles). It does not
overwrite Kikiyomu's own files. Then it runs `flutter pub get`.

If the build fails in `flutter_inappwebview_android` with Android Gradle
Plugin 9, run `.\tool\patch_inappwebview.ps1` once (see `pubspec.yaml`).

### 3. Make your own signing key (optional)

```powershell
.\tool\make_keystore.ps1
```

This creates `android\app\bookheaven-release.jks` and `android\key.properties`.
Both are git-ignored: **never commit them**, and back them up, because every
later version must be signed with the same key to install over the previous
one. Without a key the build falls back to the debug key (fine for testing).

### 4. Build

```powershell
.\build_apk.ps1
```

The APKs land in `build\app\outputs\flutter-apk\`. For almost every phone use
**`app-arm64-v8a-release.apk`**. Copy it to the phone and open it (allow
"Install unknown apps" for your file manager when asked).

The first build takes a while: Gradle, the NDK, pdfium, sherpa-onnx's native
libraries and SQLite are all downloaded.

### If the build complains

Parts of this code were written without a Flutter toolchain at hand, so a build
may stop on small compile errors (a renamed parameter in a package version,
etc.). The error names the file and line; most fixes are one line. Common ones:

- *"NDK version ... required by plugin X"*: copy the version it prints into
  `ndkVersion = "..."` in `android/app/build.gradle.kts`.
- *Package version conflict during `pub get`*: run `flutter pub upgrade --major-versions`.
- *Kotlin/Gradle plugin errors*: delete the `android\.gradle` folder and build again.

## First run on the phone

1. **Library folder**: grant *All files access*, then pick a folder. If the
   folder already has a Kikiyomu library, it is restored with progress and
   bookmarks.
2. **TTS server**: set the server address in *Settings -> TTS*. Any
   Kokoro-FastAPI-compatible server works; if yours checks a bearer token,
   enter it there (stored in Android Keystore-backed storage, never in
   backups) and tap *Check*. The app ships with a default server address
   (`kDefaultServer` in `lib/core/settings.dart`); change it if you run your own.
3. **On-device voices** (optional): *Settings -> TTS and voices -> On-device
   models*: Pocket TTS (English) and Kokoro multi-lang (Chinese), about
   130-140 MB each, downloaded from the sherpa-onnx releases on GitHub.

Then also allow *Settings -> Audio -> Battery optimisation* so long generation
jobs survive aggressive phone brands.

### Server

The app uses three Kokoro-FastAPI routes with `Authorization: Bearer <token>`:
`GET /v1/audio/voices`, `POST /v1/audio/speech` (`response_format: "pcm"`) and,
only when *Word-level read-along* is on, `POST /dev/captioned_speech`. One
request at a time by default (*Requests in flight* = 1, friendly to small
GPUs). Each chunk is 200-400 characters, so requests stay well under typical
proxy timeouts (for example Cloudflare's ~100 s limit).

## Project layout

```
lib/
  app_state.dart          services container, boot, lifecycle
  core/                   db (sqlite3, mirrored), settings, paths, models, native bridge
  import/                 importer, metadata (EPUB/MOBI/FB2/PDF/MP4/ID3), TXT/MD/HTML -> EPUB
  epub/                   EPUB reader (text for TTS) and EPUB 3 writer
  reader/                 foliate-js reader, loopback server, PDF reader, styles
  dict/                   dictionary import/index/lookup, de-inflection, lookup sheet
  web/                    polite HTTP, AO3, Syosetu, generic + recipes, downloader
  web_app/                browser build (work in progress)
  tts/                    engines (Kokoro remote, sherpa-onnx local, providers), text prep, scheduler, M4B writer
  audio/                  player service, MP4 chapter reader, player + mini-player
  backup/                 .bhbackup export / restore / merge
  background/             WorkManager update checks
  ui/                     screens
assets/reader/            reader.html + reader.js (bridge to foliate-js)
assets/foliate-js/        foliate-js (MIT), vendored
android/app/src/main/kotlin/...  NativeBridge (pickers, permissions, Keystore token,
                          share intents), AacEncoder (MediaCodec), GenerationService
web/                      browser build shell, EPUB iframe reader, Kokoro web worker
third_party/              patched copy of flutter_inappwebview_android (Apache-2.0)
tool/                     build and helper scripts (PowerShell)
```

## Design notes

- **Single Flutter package**; folders mirror what could become separate packages.
- **sqlite3 with plain SQL** and **ChangeNotifier/Listenable** (no code
  generation, no build_runner step).
- **Navigator** rather than a routing package.
- **Pickers, permissions, secure token storage and share intents** are a small
  Kotlin bridge instead of separate plugins.
- The generation scheduler runs in the **cached Flutter engine** kept alive by
  the foreground service. If Android kills the process, the job resumes from
  saved chunks on next launch.
- **Scheduled update checks** run in the background, but downloading new
  chapters and auto-generating their audio happen the next time the app is open.

## Not built yet

Good places to start if you want to contribute:

- Finish the web version (see above).
- Google Drive "cloud folder" mode and per-device DB snapshots.
- A Storage Access Framework library mode (needed for a Google Play listing,
  since `MANAGE_EXTERNAL_STORAGE` is restricted there).
- MDict (.mdx) dictionaries; Hunspell/OpenCorpora lemmatisers; ML Kit
  translation and language detection; OCR for scanned PDFs.
- Pitch control in voice profiles; Android Auto; golden tests.
- Bundled reader fonts (the reader uses Android's Noto fonts, and you can add
  your own font files in Settings).
- Text selection lookup inside PDFs.
- iOS build.

## Contributing

Issues and pull requests are welcome, and so are forks. See
[CONTRIBUTING.md](CONTRIBUTING.md).

## Licence

Kikiyomu is released under the [MIT License](LICENSE).

Third-party code and models keep their own licences: foliate-js (c) John
Factotum, MIT (`assets/foliate-js/LICENSE`); flutter_inappwebview_android,
Apache-2.0 (`third_party/flutter_inappwebview_android/LICENSE`); sherpa-onnx (c)
k2-fsa, Apache-2.0; Kokoro-82M (c) hexgrad, Apache-2.0; Pocket TTS weights (c)
Kyutai, CC BY 4.0 (downloaded by the user, not bundled). Dictionaries keep
their own licences.
