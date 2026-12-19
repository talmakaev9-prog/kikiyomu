# Kikiyomu mobile app: maintenance and troubleshooting

For when something breaks, a build stops working, or you come back after months
and need to remember how things fit. Read `HOW-IT-WORKS.md` for the overview and
`BUILD-AND-RELEASE.md` for the build steps.

---

## 1. First moves when something is wrong

1. **Get the debug log.** In the app: *Settings > Debug log > Copy*. There is
   also a debug button overlay (`DebugButtonOverlay` in `main.dart`) and the
   error screen has *Copy debug log*. The log is written by `core/debug_log.dart`
   and flushed when the app goes to the background. Read it before pasting it
   anywhere: it can contain book titles and server addresses.
2. **Find out if it is the app or the server.** Settings > TTS > *Check* tests
   the TTS server. If the book reads fine but audiobooks fail, suspect the
   server or network first.
3. **For build problems, read the first error, not the last.** Gradle prints a
   long cascade; the cause is the first `error:` or `What went wrong:` block.

## 2. Build problems

Run `flutter doctor -v` first. Most "it used to work" cases are a tool update.

| Symptom | Fix |
|---|---|
| `flutter` not found | Flutter's `bin` folder is not on PATH (`D:\Programming\flutter_windows_3.50.2-stable\flutter\bin`). Open a new PowerShell after changing PATH. |
| Scripts will not run ("running scripts is disabled") | `Set-ExecutionPolicy -Scope Process Bypass` in that window. |
| "Android licenses not accepted" | `flutter doctor --android-licenses`. |
| `flutter.sdk not set in local.properties` | `android\local.properties` is missing. Run `.\setup.ps1` (or `flutter pub get`), which regenerates it. |
| `NDK version ... required by plugin` | Copy the version it prints into `ndkVersion = "..."` in `android/app/build.gradle.kts`. |
| `proguard-android.txt` error from a plugin (Android Gradle Plugin 9) | `flutter_inappwebview_android` is already patched in `third_party/` and pointed at by `dependency_overrides` in `pubspec.yaml`. For another plugin run `.\tool\patch_plugins.ps1` after `flutter pub get`. Remove the overrides when the plugins ship fixed versions. |
| Version conflict during `pub get` | `flutter pub upgrade --major-versions`, then fix what the analyzer reports. |
| Kotlin or Gradle plugin errors, odd cache errors | Delete `android\.gradle` and `build\`, run `flutter clean`, build again. |
| Out of memory in Gradle | `org.jetbrains` heap is set in `android/gradle.properties` (`-Xmx8G`). Lower it on a small PC, or close other programs. |
| Kotlin incremental cache errors | Already disabled (`kotlin.incremental=false`) because the project and the pub cache are on different drives. Keep them that way. |
| Build uses the debug key | `android\key.properties` is missing or in the wrong folder. Re-run `tool\make_keystore.ps1` or restore your backup. |
| Update will not install over the old app | Different signing key, or the build number did not go up. See below. |
| `JAVA_HOME` / wrong Java | Use Android Studio's bundled JDK (`C:\Program Files\Android\Android Studio\jbr`) and set `flutter config --jdk-dir "<that path>"`. The build targets Java 17. |

**Versions that matter** (`android/settings.gradle.kts`, `gradle-wrapper.properties`):
Android Gradle Plugin 9.3.1, Kotlin 2.4.20, Gradle 9.5.0, `compileSdk` 36,
`minSdk` 26, `targetSdk` 36. `pubspec.yaml` asks for Dart
3.10+ and Flutter 3.38+. If the Flutter on this PC is older than that, update
it (`flutter upgrade`) or the build will refuse to start. When you upgrade
Flutter, expect to touch these files; do it in a separate commit so you can
revert it.

**Upgrading dependencies safely**

1. Commit first. 2. `flutter pub outdated`. 3. Upgrade one risky package at a
time. The ones most likely to break the app: `flutter_inappwebview` (reader),
`pdfrx` (PDF), `sherpa_onnx` (on-phone voices), `audio_service` / `just_audio`
(playback), `workmanager` (background checks), `sqlite3`. 4. After each:
`flutter analyze`, `flutter test`, then the manual checks in section 8.

## 3. Install and signing problems

- **"App not installed" over an older version.** Either the new build is signed
  with a different key, or its `versionCode` (the number after `+` in
  `pubspec.yaml`) is not higher. Check with
  `& "$env:LOCALAPPDATA\Android\Sdk\build-tools\<version>\apksigner.bat" verify --print-certs app-arm64-v8a-release.apk`.
  If the key really was lost, users must uninstall first; their books are safe
  in the library folder (the app does not delete it), but their app-private
  database and secrets are not. They can restore from the library's mirrored
  `library.db` or a `.bhbackup`.
- **Play "upload key" mismatch.** Play only accepts `.aab` files signed with
  the upload key registered for the app. Key reset is possible through Play
  Console support but takes days. Keep the keystore backup.
- **GitHub APK vs Play install.** Different signing keys cannot update each
  other. See BUILD-AND-RELEASE section 6.4.

## 4. Runtime problems and where to look

### Library and storage

| Symptom | Likely cause and where to look |
|---|---|
| First-run screen appears again after an update | `LibraryPointer.read()` (`core/settings.dart`) found no `pointer.json`, the folder is gone, or *All files access* was revoked (`Native.hasAllFilesAccess`). Re-grant and pick the same folder; the library is restored from `.bookheaven/library.db`. |
| "Could not open the library" | Boot failed: copy the debug log. Often a corrupt `library.db`. Close the app, delete `<Library>\.bookheaven\library.db`, and restore from a `.bhbackup` (or re-import; the books folder is intact). |
| Library empty after changing folders | The live database belongs to one library folder (`kv.library_root`). Opening another folder swaps in that folder's `library.db`. Pick the original folder again. |
| Phone says storage full / app slow | `<Library>\cache\` is safe to delete (covers, TTS temp files, web cache). Unfinished job parts are in `audiobooks\<id>\.parts\`; deleting those cancels resuming. |
| Library "disappeared" on a Play-build install | The library is in the app's own storage and is deleted when the app is uninstalled (unless the user chose "keep app data"). Restore from a `.bhbackup`. |
| Play build and GitHub build library differ | They are different install types (different signing unless you used your own key for Play) and different folders. Move books between them with Backup and restore, not by copying folders. |
| *Move library* leaves files behind | By design only Kikiyomu's own folders are moved and removed (`belongsToLibrary` in `library/library_mover.dart`); other files in the old folder are untouched. |
| Settings lost | `.bookheaven/settings.json` is saved on a timer and when backgrounded. A force-stop within a second or two of a change can lose it. |

### Reading

| Symptom | Where to look |
|---|---|
| EPUB shows a blank white page | The reader WebView or its loopback server. `reader/local_server.dart`, `assets/reader/reader.js`. Impeller is pinned to OpenGL ES in `AndroidManifest.xml` (`ImpellerBackend=opengles`) because Vulkan left PDFs and the WebView undrawn on one phone. If a new phone shows blanks, try removing that line to compare. |
| A book will not import | `import/importer.dart`. DRM and KFX are refused on purpose. The error text names the reason; the debug log has detail. |
| PDF will not open | `reader/pdf/pdf_reader_view.dart` classifies the failure (missing, empty, wrong type, password, damaged). Scanned PDFs have no text layer, so "Open as text" cannot work and generation cannot read them (no OCR). |
| Dictionary lookup finds nothing | `dict/dictionary_service.dart`. Check the dictionary was fully indexed (Settings > Dictionaries) and the book language matches. |

### Audiobook generation

| Symptom | Where to look |
|---|---|
| Job sits at "Waiting" | A condition is not met (Wi-Fi only, charging, etc.). The job's error text says which (`_condLabel` in `tts/scheduler.dart`). |
| Job stops when the screen is off | Phone brand is killing the app. Settings > Audio > Battery optimisation; also see dontkillmyapp.com for the brand. The app resumes from saved chunks. |
| `paused_timeout` | The app held back phone jobs after a timeout; they re-queue on next resume (`scheduler.dart` around line 560-580). |
| Many failed chunks | Open the job's error. Server down, token rejected (401), rate limit, or a text chunk the engine could not speak. *Retry failed* resets them to pending. |
| "Token rejected" | `tts/server_auth.dart`. The app registers itself at `/api/v1/register` and stores the token in secure storage. Settings has an option to use the automatic token again, or to enter an owner token by hand. Changing the server address clears it. |
| Server build never finishes | `tts/server_builds.dart`: the session id is stored; reopen the app to fetch. Server builds expire after 48 hours and the server caps total storage (see the server's own docs). |
| On-phone voices sound wrong or crash | `tts/sherpa_local.dart`; models are in `<Library>\models\`. Delete a model folder and download again from Settings. Low-memory phones may need *Threads* lowered. |
| Output has pops or missing words | Text prep (`tts/text_prep.dart`) and chunk joins; pauses are set in settings (`sentencePauseMs`, `paragraphPauseMs`, `chapterPauseMs`). |
| Audio exists but chapters are wrong | `tts/mp4_writer.dart` writes the chapter marks; `audio/mp4_chapters.dart` reads them. |

### Playback

| Symptom | Where to look |
|---|---|
| Lock-screen controls vanish | `audio/player_service.dart`, the `AudioService` entry in the manifest. |
| Read-along highlight is off | `timing.json` is missing or from another version of the audio. Regenerate, or re-import the audiobook ZIP. |
| Position jumps | Per-book position is in `audio_progress`; smart resume rewinds a few seconds after pauses only. |
| Android Auto empty or no covers | Sideloaded builds need *Developer settings > Unknown sources* in the Android Auto app. Browse lists come from `browseItems` in `audio/player_service.dart`; covers come through `CoverProvider.kt` (check the provider authority `<applicationId>.covers` in the manifest still matches the code). |

### Server and network

- The default server is `https://tts.sutekihost.com` (`kDefaultServer` in
  `lib/core/settings.dart`). If you move or rename it, change the constant and
  ship an update; existing installs keep the address in their saved settings, so
  they must also change it in Settings or you keep the old name working with a
  redirect.
- The server is a Kokoro-FastAPI behind Nginx Proxy Manager on the VPS, with
  the Kikiyomu Server API in front, on the Linux box "scrappyserver" under
  `/opt/bookheaven`. Jellyfin shares its GPU. Server-side problems (service
  down, disk full on `/mnt/hdd/BookHeavenUserBooks`, certificate expiry) show
  in the app as failed health checks or HTTP 5xx; the app's *Check* button is
  the quickest test.
- Cleartext HTTP is blocked except for localhost
  (`res/xml/network_security_config.xml`). A self-hosted `http://` server needs
  HTTPS or a change there.

## 5. Data safety and backups

- The library folder is the user's data. Back it up by copying it, or use
  Settings > Backup (`.bhbackup`, optionally encrypted; the password cannot be
  recovered).
- Backups and exports never include secrets (tokens, API keys, cookies). After
  restoring on a new phone the user re-enters their own provider keys; the
  server token is re-issued automatically.
- Database changes: bump `kSchemaVersion` in `core/db.dart`, add a migration for
  older databases, and keep mirrored `library.db` files readable. Never ship
  a change that only works on a fresh install.
- File formats (`.bhpack.zip`, audiobook ZIP): add new optional fields without
  changing `schemaVersion`; only bump it for changes an older importer would
  misread.

## 6. Routine maintenance

| How often | Task |
|---|---|
| Every release | Bump version and build number; `flutter analyze`; `flutter test`; real-phone check; keep the keystore backup. |
| Monthly | `flutter pub outdated`; watch for security fixes in `flutter_inappwebview`, `pdfrx`, `dio`, `archive`. Check the TTS server (disk space, certificate, GPU driver). |
| Every August to November | Play raises the required target API level; change `targetSdk`, then test foreground services, storage, notifications and edge-to-edge screens. |
| Every spring | Apple raises the minimum Xcode/SDK for uploads. |
| After a phone OS release | Test on a beta or the new release: audio focus, background limits, and permissions change most. |
| When a story site breaks | The story downloaders parse site HTML (`web/ao3.dart`, `web/syosetu.dart`, `web/generic.dart`). Site changes break them quietly; recipes in `<Library>/.bookheaven/recipes/` can patch simple sites without a new release. |

## 7. Where things are (cheat sheet)

| I want to change… | File |
|---|---|
| App name shown under the icon | `android/app/src/main/AndroidManifest.xml` (`android:label`), iOS `Info.plist` |
| Version | `pubspec.yaml` |
| Android permissions or services | `AndroidManifest.xml` |
| Min/target SDK, signing | `android/app/build.gradle.kts` |
| Default server address | `lib/core/settings.dart` (`kDefaultServer`) |
| Setting defaults | `AppSettings.defaults` in `lib/core/settings.dart` |
| Colours, themes | `lib/ui/theme.dart`, `lib/reader/reader_themes.dart` |
| Database tables | `lib/core/db.dart` |
| Library folder layout | `lib/core/paths.dart` |
| Audiobook pipeline | `lib/tts/scheduler.dart` |
| Add a new TTS provider | `lib/tts/providers/` and register it in `registry.dart` |
| Reader behaviour | `assets/reader/reader.js`, `lib/reader/reader_screen.dart` |
| Android native bridge | `NativeBridge.kt` and `lib/core/native.dart` (both sides must match) |
| iOS native bridge | `ios/Runner/AppDelegate.swift` |
| iOS CI build | `.github/workflows/ios.yml` (Flutter version must match the Windows PC) |
| Tutorial text | `lib/ui/tutorial.dart` (`_pages`); reset with the `tutorialSeen` setting |
| Play build differences | `android/app/src/play/AndroidManifest.xml`, `kPlayBuild` in `lib/core/native.dart`, the `playBuild` check in `android/app/build.gradle.kts` |
| Android Auto | `audio/player_service.dart`, `res/xml/automotive_app_desc.xml`, `CoverProvider.kt` |
| Launcher icon | `android/app/src/main/res/mipmap-*` (and `mipmap-anydpi-v26`) |

## 8. Manual test checklist

`flutter test` covers file handling and logic only (bundle and library
safety, cross-device exports, the scheduler, the tutorial widget; see `test/`).
There are no tests for reading, playback or real devices, so check these by
hand before a release:

1. Fresh install: first run, pick a folder, grant access.
2. Import an EPUB, a PDF, a TXT and an audiobook (M4B); open each.
3. Rotate and switch themes, including Pitch Black.
4. Look up a word with a dictionary installed.
5. Generate a short audiobook (server) and one with an on-phone voice; lock the
   phone during it; confirm the notification and that it finishes.
6. Play it: lock-screen controls, sleep timer, chapter jump, read-along.
7. Export a `.bhbackup`, clear the app's data, restore it.
8. Update over the previous release without uninstalling.

## 9. Adding tests worth having

Good targets, because they are easy to get wrong and easy to test without a
phone: `text_prep.dart` (chunk splitting), `import/metadata.dart`, `backup`
restore/merge, `safeBundlePath` and the pack importer, `deinflect.dart`. Put
them in `test/` and run `flutter test`.

## 10. Known gaps (from the code and project notes)

- Google Play: the Play build keeps the library in the app's own storage;
  there is no folder picker (Storage Access Framework) mode, so users cannot
  keep the library in Documents or on an SD card.
- iOS: no Share Extension, no CarPlay, no background generation.
- No OCR for scanned PDFs, no text-selection lookup inside PDFs.
- Audiobook ZIP: no zip-bomb guard while unpacking, folder (multi-file MP3)
  audiobooks and unfinished generations cannot be exported.
- The web version is unfinished and not part of the phone app.
