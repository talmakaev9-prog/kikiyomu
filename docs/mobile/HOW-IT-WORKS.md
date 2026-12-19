# Kikiyomu mobile app: how it works

This explains how the Flutter app in `D:\Programming\BookHeaven\bookheaven\`
is put together, so you can find your way around the code. It was written against the local working copy of the code (16 Dec 2026, with
uncommitted changes), plus the project notes. It includes the Kikiyomu rename,
the tutorial, `targetSdk 36` and the Play build flavor.

> **Names.** The app is called Kikiyomu. Some internal ids keep the old name on
> purpose, because changing them would break existing installs and files:
> the Android `applicationId` / iOS bundle id `com.sutekihost.bookheaven`, the
> Dart package `bookheaven`, the `.bookheaven` folder inside a library, the
> `bookheaven-bundle` file format and the server protocol ids. Do not rename
> these.

## The big picture

Kikiyomu is a local-first e-reader that also turns books into audiobooks.

- **The library folder is the source of truth.** The user picks a folder.
  Books, audiobooks, dictionaries, voice models, settings and a copy of the
  database all live in it. Pointing a fresh install at the same folder brings
  everything back.
- **One Flutter package, plain building blocks.** SQLite with plain SQL,
  `ChangeNotifier` for state, `Navigator` for screens, no code generation.
  Platform features (file pickers, permissions, secure storage, audio encoding,
  the background service) go through one small native bridge instead of many
  plugins.
- **Audiobooks are made in chunks.** A book is split into small pieces of
  text, each piece is spoken by a TTS engine, saved, then encoded per chapter
  and finally joined into one M4B file with chapters and read-along timings.
  Every chunk is saved, so a job that was interrupted picks up where it stopped.

## Folder map (`lib/`)

| Folder | What it does |
|---|---|
| `main.dart` | Starts the app, shows first-run / loading / error / main shell, handles files and links shared into the app. |
| `app_state.dart` | `AppServices`: opens a library and creates every service. Also saves state when the app goes to the background. |
| `core/` | Database (`db.dart`), settings (`settings.dart`), library folder layout (`paths.dart`), data models, the native bridge (`native.dart`), secret storage, debug log, cover thumbnails. |
| `import/` | Adds files to the library: format detection, metadata (EPUB, MOBI, FB2, PDF, MP4, ID3), TXT/MD/HTML turned into EPUB. |
| `epub/` | Reads EPUB text (for TTS) and writes EPUB 3. |
| `library/` | Library queries and moving the library to another folder. |
| `reader/` | The reading screens: foliate-js in a WebView for EPUB/MOBI/AZW3/FB2/CBZ, a native text reader, the PDF reader (`pdf/`), and the loopback server that feeds files to the WebView. |
| `tts/` | Audiobook generation: text prep, the job scheduler, engines (Kokoro server, on-phone sherpa-onnx, phone voices, cloud and self-hosted providers in `providers/`), server builds, the M4B writer. |
| `audio/` | Playback (just_audio + audio_service), the player and mini player, M4B chapter reading, audiobook ZIP export/import. |
| `dict/` | Dictionary import and lookup (StarDict, Yomitan, Wiktionary, CC-CEDICT), Japanese de-inflection. |
| `web/` | Story downloads: polite HTTP client, AO3, Syosetu, a generic "next chapter" crawler, site recipes. |
| `backup/` | `.bhbackup` export, restore and merge. |
| `background/` | WorkManager job that checks followed stories for new chapters. |
| `ui/` | All other screens: library, book page, settings, queue, voice picker, first run, theme. |
| `web_app/`, `main_web.dart` | The unfinished browser version. Not part of the phone app. |

Native code:

- Android: `android/app/src/main/kotlin/com/sutekihost/bookheaven/`
  - `NativeBridge.kt`: the `bookheaven/native` method channel (pickers, All files
    access, notifications, battery optimisation, Keystore-backed secrets, AAC
    encode/decode, foreground service control, shared files and links,
    brightness).
  - `AacEncoder.kt`, `AudioDecoder.kt`: hardware audio via MediaCodec.
  - `CoverProvider.kt`: a read-only content provider that hands cover images to
    Android Auto (the car runs in another process and cannot open the app's files).
  - `GenerationService.kt`: the foreground service that keeps long jobs alive.
- iOS: everything is in `ios/Runner/AppDelegate.swift` (the same channel,
  implemented with UIDocumentPicker, AVAudioConverter, AVAudioFile and so on).
  Calls that make no sense on iOS (folder picking, All files access, secure
  storage through the bridge) just return empty; iOS secrets go through
  `flutter_secure_storage` instead. `Info.plist` declares the `audio`, `fetch`
  and `processing` background modes and opens documents in place.

## First run and the tutorial

On first run (`ui/first_run.dart`) the app asks for a library folder, plus
*All files access* on Android outside the Play build, and optionally a TTS
server. On iOS and in the Play build there is no choice: the library is
`Documents/Kikiyomu` on iOS and the app's own storage folder in the Play
build (`Native.storageRoot()`).

The first time the home screen appears, `showTutorialOnce` (`ui/tutorial.dart`)
opens a six-page guide: add a book, read, make an audiobook, listen, follow web
stories, make it yours. It remembers it showed it in the `tutorialSeen` setting
(per library), and users can reopen it in *Settings > Help > How to use
Kikiyomu*. To change the text edit the `_pages` list at the top of that file.

## The Play build

`--dart-define=PLAY=true` sets `kPlayBuild` (`core/native.dart`) in Dart, and
`android/app/build.gradle.kts` reads the same define to merge
`android/app/src/play/AndroidManifest.xml`, which removes the all-files and
battery-optimisation permissions. Dart code checks `kPlayBuild` to hide the
folder picker, *Move library* and the battery option. Everything else is the
same code.

## What happens when the app starts

1. `main()` sets up the image cache, the debug log, the native bridge and
   PDFium.
2. It reads the **library pointer** (`pointer.json` in the app's private
   storage). If there is no folder yet, or Android's *All files access* was
   taken away, the first-run screen asks for it.
3. `AppServices.boot(root)`:
   - creates the folder layout (`LibraryPaths.ensure()`),
   - loads `settings.json` from the library,
   - opens the **live database** in the app's private storage. If that
     database belongs to another library folder, it is replaced by the
     library's own copy (`.bookheaven/library.db`) or started fresh,
   - starts the loopback file server, the player, voice profile defaults,
     the TTS scheduler, server builds, the story downloader and background
     update checks.
4. The main shell appears: bottom bar on phones, side rail on tablets.

When the app goes to the background it copies the database into the library
(`mirrorNow`), saves settings and the playback position. While working it also
mirrors on a timer (about every 2 minutes, or every 30 s during generation).

## Where data lives

Inside the library folder:

```
<Library>/
  .bookheaven/    library.db (copy of the database), settings.json, schema_version, recipes/
  books/<Author>/<Title>/<file>
  audiobooks/<bookId>/<Title>.m4b, cover.jpg, timing.json, .parts/
  dictionaries/   models/   fonts/   backups/
  cache/          safe to delete at any time
```

Outside it (app-private, lost on uninstall): the live database, `pointer.json`,
and secrets (server token, API keys, site cookies) in Android Keystore-backed
storage or the iOS Keychain. Secrets never go into the library or backups.

The database (`core/db.dart`, schema version 3) has these main tables:
`books`, `progress`, `annotations`, `audiobooks`, `audio_progress`,
`voice_profiles`, `tts_jobs` / `tts_chapters` / `tts_chunks` (generation
state), `tts_providers`, `web_sources` / `download_jobs` (story downloads),
`dictionaries` / `dict_entries` / `dict_forms`, `vocab` (saved words), and
`kv` (small key/value facts such as which library owns the database).

On iOS the library is always `Documents/Kikiyomu` (visible in the Files app).
Moving the library, MP3-folder import and the battery option are hidden there.

*Move library* (`library/library_mover.dart`) only copies and deletes what
belongs to Kikiyomu (`belongsToLibrary`: `.bookheaven`, `books`, `audiobooks`,
`dictionaries`, `models`, `fonts`, `backups`, `cache` and imported MP3 folders),
because the chosen folder may be a shared one such as Downloads. If the
target is not empty the library goes into a `Kikiyomu` subfolder.

## Reading

- **EPUB, MOBI, AZW3, FB2, CBZ** open in foliate-js (vendored in
  `assets/foliate-js/`) inside a WebView. `assets/reader/reader.html` and
  `reader.js` are the bridge between Dart and foliate-js. The book file is
  streamed from disk by `reader/local_server.dart`, a loopback HTTP server on
  127.0.0.1 with a per-file token (that is why the network config allows plain
  HTTP to localhost only).
- **PDF** always opens in the page reader (`reader/pdf/`, pdfrx/PDFium):
  password prompt, clear error messages, dark themes painted per page, facing
  pages on wide screens. "Open as text" switches to the reflowed reader.
- **TXT, Markdown, HTML** are converted to EPUB when imported.
- DRM and KFX files are detected and refused with a message.

## Making an audiobook

The pipeline lives in `tts/scheduler.dart`:

1. **Prepare.** The book's text is extracted per chapter (`extract.dart`) and
   cleaned and split into chunks of 200 to 400 characters (`text_prep.dart`).
   The generate sheet shows an estimate (length, time, size) first.
2. **Queue.** `createJob` writes a `tts_jobs` row, one `tts_chapters` row per
   chapter and one `tts_chunks` row per chunk. Job states: `queued`,
   `running`, `waiting` (for conditions like Wi-Fi or charging), `paused`,
   `paused_timeout`, `failed`, `cancelled`, done.
3. **Speak.** Workers take pending chunks and send them to the chosen
   engine. Each result is saved as PCM in `cache/tts/`. Failed chunks are
   retried; *Retry failed* resets them.
4. **Encode.** As soon as a chapter's chunks are all done it is encoded to AAC
   (hardware encoder on the phone) into `audiobooks/<id>/.parts/`, while the
   next chapter is still being spoken. You can listen while it generates.
5. **Finish.** `mp4_writer.dart` (pure Dart) joins the parts into one M4B with
   chapter marks, cover and tags, and writes `timing.json` (sentence and
   optional word timings) for read-along.

On Android the job runs in the main Flutter engine, kept alive by
`GenerationService` (a foreground service with a notification). If Android
kills the app anyway, the job resumes from the saved chunks next launch.

**Engines** (`tts/engine.dart`, `tts/providers/registry.dart`):

- *Kikiyomu server* (the default, `kDefaultServer` =
  `https://tts.sutekihost.com`): a Kokoro-FastAPI server. The app uses
  `GET /v1/audio/voices`, `POST /v1/audio/speech` (PCM) and, for word-level
  read-along, `POST /dev/captioned_speech`.
- *Server builds* (`tts/server_builds.dart`): instead of chunk by chunk, the
  whole book is uploaded and the server builds the audiobook; the app keeps a
  session id and downloads the result later, even after being closed. It uses
  `/api/v1/health` and the build routes. Each install gets its own token
  automatically from `/api/v1/register` (`tts/server_auth.dart`); an owner
  token entered by hand has no daily limit.
- *On the phone*: Pocket TTS and Kokoro through sherpa-onnx
  (`sherpa_local.dart`); models are downloaded into the library's `models/`.
- *The phone's own voices* (`providers/os_tts_provider.dart`, flutter_tts).
- *Bring your own*: cloud APIs and self-hosted servers
  (`providers/cloud_providers.dart`, `selfhosted_providers.dart`,
  `http_provider.dart`). API keys are stored as secrets.

Voice profiles (`tts/voices.dart`) pick an engine and voice per language.

`AppSettings.defaults` in `core/settings.dart` is the list of every setting and
its default (reader look, pause lengths, bitrate, chunk size, update checks,
when to auto-generate: `autoGenCondition`). Some keys there (`localDevice`,
`localCores`, `desktopWorkers`, `booksAtOnce`) are for the desktop app and do
nothing on the phone.

## Listening

`audio/player_service.dart` wraps just_audio and audio_service, which gives the
lock-screen and headset controls and Android Auto. Features: smart resume
(rewinds a few seconds after a pause, not after a jump), per-book speed (the
`bookSpeed` setting maps book id to speed; books without one use
`playbackSpeed`), a sleep timer that only counts while audio plays, chapters,
audio bookmarks, read-along text with the current sentence highlighted. The
full player closes by dragging down. Read-along timings load on a background
isolate.

**Android Auto.** The app is declared a media app
(`res/xml/automotive_app_desc.xml`, manifest meta-data). `PlayerService`
answers the browse calls: *Continue listening* and *All audiobooks* lists,
search and voice play, the chapters as the play queue, and a progress bar per
book. Covers come through `CoverProvider`.

## Other features

- **Story downloads** (`web/`): AO3, Syosetu and a generic crawler, with
  per-site delays and back-off. Followed stories are checked by WorkManager in
  the background (`background/background.dart`); new chapters are downloaded,
  and optionally voiced, the next time the app is open.
- **Dictionaries** (`dict/`): imported into SQLite; tap a word in the reader
  to look it up. Saved words export to Anki CSV.
- **Backup** (`backup/`): one `.bhbackup` ZIP, optionally encrypted
  (AES-256-GCM, Argon2id key). Restore replaces or merges.
- **Sharing a book with its audiobook**: the `.bhpack.zip` bundle and the
  plain audiobook ZIP. Formats are described in `bundle-format.md` and
  `audiobook-pack.md` in the project's knowledge files.

## Platform differences

| | Android | iOS |
|---|---|---|
| Library folder | Any folder, needs *All files access* (GitHub build); the app's own folder (Play build) | Always `Documents/Kikiyomu` |
| Background generation | Foreground service | Only for the short time iOS grants after leaving the app (`startGenerationService` starts an iOS background task) |
| Links shared from the browser | Yes | No (needs a Share Extension) |
| Car | Android Auto (media browser, search, voice) | No CarPlay yet |
| Secrets | Keystore via `NativeBridge` | Keychain (flutter_secure_storage) |
