# Kikiyomu mobile app: build and release

How to build the Android APK and app bundle on your Windows PC, publish on
GitHub Releases and Google Play, and what the iOS App Store needs. Paths assume
the project is at `D:\Programming\BookHeaven\bookheaven\` and Flutter at
`D:\Programming\flutter_windows_3.50.2-stable\flutter`.

Store rules quoted here were checked on 16 Dec 2026. They change every year, so
re-check the linked pages before a first submission.

---

## 1. One-time setup on the PC

1. **Flutter.** Add `D:\Programming\flutter_windows_3.50.2-stable\flutter\bin`
   to your user PATH (Start, "Edit environment variables for your account",
   Path, New). Open a new PowerShell and check `flutter --version`.
2. **Android Studio.** In *More Actions > SDK Manager* install: Android SDK
   Platform 36, SDK Command-line Tools, SDK Build-Tools, NDK (Side by side).
   Android Studio also brings the Java 17 runtime the build needs.
3. **Git** for Windows (Flutter uses it).
   The Windows machine runs Flutter **3.50.2**; the iOS workflow pins the same
   version, so keep them together.
4. Accept licences and check:
   ```powershell
   flutter doctor --android-licenses   # answer y to each
   flutter doctor                      # "Android toolchain" must be green
   ```
5. In the project folder, once:
   ```powershell
   cd D:\Programming\BookHeaven\bookheaven
   Set-ExecutionPolicy -Scope Process Bypass   # lets the .ps1 scripts run in this window
   .\setup.ps1
   ```
   This fills in the standard Android files that are not in git and runs
   `flutter pub get`.

## 2. Your signing key (once, then guard it)

```powershell
.\tool\make_keystore.ps1
```

It creates `android\app\bookheaven-release.jks` and `android\key.properties`.
Both are git-ignored. **Back them up somewhere safe (password manager plus an
offline copy).** Android only installs an update over an existing install if it
is signed with the same key. Lose it and every user has to uninstall and
reinstall.

Without `key.properties` the build silently falls back to the debug key, which
is fine for testing but not for releases.

## 3. Set the version

In `pubspec.yaml`:

```yaml
version: 0.2.0+2
```

- `0.2.0` is the name people see.
- `+2` is the build number (Android `versionCode`). **It must go up with every
  release** you publish anywhere, or Android and Play refuse the update.

## 4. Build

Check the code first:

```powershell
flutter analyze
flutter test
```

**APKs for GitHub (sideloading):**

```powershell
.\build_apk.ps1
```

This runs `flutter build apk --release --split-per-abi` and lists the files in
`build\app\outputs\flutter-apk\`:

- `app-arm64-v8a-release.apk`: almost every phone. Publish this one first.
- `app-armeabi-v7a-release.apk`: old 32-bit phones.
- `app-x86_64-release.apk`: emulators and a few Chromebooks.

**App bundle for Google Play:**

```powershell
flutter build appbundle --release --dart-define=PLAY=true
```

Output: `build\app\outputs\bundle\release\app-release.aab`. Play only accepts
`.aab` files; it makes the per-phone APKs itself.

**`--dart-define=PLAY=true` is what makes it the Play build.** It switches
off *All files access* and the battery-optimisation dialog (see 6.1), and the
library lives in the app's own storage. Never use this flag for the GitHub
APKs: those keep the "pick any folder" library. A bundle built without the
flag still declares `MANAGE_EXTERNAL_STORAGE`, and Play will reject it.

**Test on a real phone before publishing:** enable USB debugging, plug it in,
then `flutter install --release` (or copy the arm64 APK across). Open an EPUB,
a PDF, play an audiobook, start a short generation and lock the phone for a
few minutes.

## 5. Publish on GitHub Releases

1. Commit and push the version bump.
2. On GitHub: *Releases > Draft a new release*, tag `v0.2.0`, title
   `Kikiyomu 0.2.0`.
3. Attach the APKs (rename to e.g. `Kikiyomu-0.2.0-arm64-v8a.apk` if you like;
   the file name does not matter to Android).
4. Write what changed and publish. The website's download button points at
   Releases.

Users install by opening the APK and allowing "Install unknown apps".

> **Coming change for sideloaded apps.** Google's Android developer
> verification starts on certified phones on 30 Sep 2026 in Brazil,
> Indonesia, Singapore and Thailand, and worldwide in 2027. After that, an APK
> from an unregistered developer needs extra steps to install (an "advanced
> flow" with a waiting period, or ADB). To avoid this, register as a developer
> and register the package name `com.sutekihost.bookheaven` with your signing
> key in the Play Console (if you have a Play account) or the Android Developer
> Console. A free limited account exists for hobby apps, but it only covers up
> to 20 devices. Source:
> [Android Developers Blog](https://android-developers.googleblog.com/2026/03/android-developer-verification-rolling-out-to-all-developers.html),
> [timeline](https://www.androidauthority.com/android-sideloading-changes-timeline-3679204/).

## 6. Google Play

### 6.1 What the Play build already handles, and what is left to check

1. **Target API 36: done.** `android/app/build.gradle.kts` has
   `targetSdk = 36`. Since 31 Aug 2026, new apps and updates on Play must
   target Android 16 (API 36)
   ([source](https://developer.android.com/google/play/requirements/target-sdk)).
   Android 16 changes edge-to-edge and foreground-service behaviour, so test a
   release build on an Android 16 phone or emulator before uploading.
2. **All files access: handled by the Play build.** Play only allows
   `MANAGE_EXTERNAL_STORAGE` for apps whose core job is managing files, and an
   e-reader would be refused. With `--dart-define=PLAY=true`,
   `android/app/src/play/AndroidManifest.xml` is merged over the main manifest
   and removes `MANAGE_EXTERNAL_STORAGE`, `READ_EXTERNAL_STORAGE` and
   `WRITE_EXTERNAL_STORAGE`. The first-run screen skips the permission step,
   and the library lives in the app's own storage
   (`Android/data/com.sutekihost.bookheaven/files/Kikiyomu`, chosen by
   `storageRoot()` in `NativeBridge.kt` when the permission is not declared).
   Consequences to know about: users cannot pick or move the library folder in
   this build, the folder is hard to reach from file managers on Android 11+,
   and uninstalling the app removes it (the manifest sets
   `hasFragileUserData` so Android offers "keep app data"). Point users at
   Settings > Backup for a safety copy.
3. **Battery optimisation dialog: removed from the Play build.**
   `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` is stripped by the same manifest, and
   the related option is hidden. Long generation still works through the
   foreground service; users on aggressive phone brands may have to allow
   background use in the phone's own settings.
4. **Android Auto.** Both builds declare a media app for cars. Play reviews
   car apps separately; if it asks, say it is a media-browsing app with no
   driver-distracting screens. If it blocks the release, remove the
   `com.google.android.gms.car.application` meta-data from the manifest (in
   `src/play/AndroidManifest.xml` use `tools:node="remove"` on it) and keep
   Auto on the GitHub build only.
5. **Foreground services.** The manifest declares `mediaPlayback`,
   `dataSync` and `mediaProcessing`. Play asks you to declare each one, say
   what it is for, and give a short video of it in use.
6. **16 KB memory pages.** Play requires apps targeting Android 15+ to work on
   16 KB page devices. The native libraries (sherpa-onnx, PDFium, sqlite3)
   must be built for it. After building the `.aab`, check Play Console's
   *App bundle explorer* (or Android Studio's *Build > Analyze APK*) for
   16 KB warnings, and update the package versions if one is flagged.

### 6.2 Developer account

1. Sign up at <https://play.google.com/console> (one-time USD 25 fee, ID
   verification).
2. **New personal accounts must run a closed test first:** at least 12 testers
   opted in for 14 days in a row before you can apply for production
   ([source](https://support.google.com/googleplay/android-developer/answer/14151465)).
   Plan two to three weeks for this. Organisation accounts (needs a D-U-N-S
   number) skip it.

### 6.3 Create the app

*Create app*, name **Kikiyomu**, type App, free. Then fill in every item under
*Dashboard > Set up your app*:

- **Privacy policy URL.** Host a page on the website (e.g.
  `kikiyomu.sutekihost.com/privacy`). Say what leaves the phone: book text
  sent to the TTS server the user picks, and the anonymous per-install server
  token. Nothing else is collected.
- **App access:** no login needed.
- **Ads:** no.
- **Content rating** questionnaire.
- **Target audience:** 13+ or 18+ is simplest (the app downloads arbitrary web
  fiction).
- **Data safety form:** matches the privacy policy. Data sent to your TTS
  server is "shared/processed" for app functionality, encrypted in transit,
  not sold.
- **Store listing:** short and full description, the 512 px icon (the project
  has `play_store_512.png` from the December icon work), a 1024x500 feature
  graphic, at least 2 phone screenshots, ideally tablet screenshots too.

### 6.4 App signing

Play signs the APKs it sends to phones. On the first upload Play offers to
create the signing key. **Choose to use your own key instead** (*Use a
different app signing key > Export and upload a key from Java keystore*, and
follow Google's PEPK tool steps with `bookheaven-release.jks`). That way the
Play version and the GitHub APK have the same signature and users can switch
between them without uninstalling. If you let Google make a new key, GitHub
APKs and Play installs will never update each other.

### 6.5 Upload and release

1. *Testing > Closed testing > Create track*, add your testers' email list,
   upload `app-release.aab`, write release notes, *Review and roll out*.
2. Share the opt-in link with the testers. Wait 14 days with 12+ testers
   opted in.
3. *Apply for production* and answer the questions about the test.
4. After approval: *Production > Create new release*, upload the same or a
   newer `.aab` (build number must be higher than any uploaded before), roll
   out. Start with a staged rollout (for example 20%) if you like.

For each later update: bump `version`, build the `.aab`, upload to Production
(or a testing track first). Reviews usually take a few hours to a few days.

## 7. iOS App Store (for later)

The `ios/` folder (added 14 Dec 2026) is ready: bundle id
`com.sutekihost.bookheaven`, iOS 15 minimum, CocoaPods, all native code in
`ios/Runner/AppDelegate.swift`.

What you need:

- **A Mac with Xcode 26 or newer.** Since 28 Apr 2026 App Store uploads must be
  built with Xcode 26 and the iOS 26 SDK
  ([source](https://developer.apple.com/news/upcoming-requirements/)). A
  Windows PC cannot build or sign iOS apps. Options: a Mac, a rented cloud Mac,
  or a GitHub Actions macOS runner (`.github/workflows/ios.yml` already builds
  an unsigned `.ipa`; for the store it also needs your certificates as
  secrets). It runs on `macos-15` with Flutter 3.50.2, starts from the
  Actions tab ("Run workflow") **and on every pushed tag starting with `v`**,
  so tagging a GitHub release also starts an iOS build. The `.ipa` is kept as
  a run artifact for 14 days.
- **Apple Developer Program** membership (USD 99 per year).

Steps on the Mac:

1. `flutter pub get`, then `cd ios && pod install`.
2. Open `ios/Runner.xcworkspace` in Xcode, *Runner > Signing & Capabilities*,
   pick your team, keep the bundle id. `Info.plist` already lists the audio,
   fetch and processing background modes; if Xcode shows them missing under
   *Background Modes*, turn them on (audio is needed for playback with the
   screen off).
3. In App Store Connect create the app with the same bundle id.
4. Build: `flutter build ipa --release`, then upload
   `build/ios/ipa/*.ipa` with the Transporter app or
   `xcrun altool`/Xcode's *Organizer > Distribute App*.
5. Test through **TestFlight** first, then submit for review with
   screenshots (6.9" and 13" iPad sizes), privacy details (same as Play's
   Data safety) and a privacy policy URL.

Things App Review may ask about: on-device voice models downloaded after
install (allowed, they are data, not code), the story downloader (make sure the
listing does not promise content from specific sites), and the TTS server (say
it is the developer's own service).

Not available on iOS yet: links shared from Safari, CarPlay, and generation
while the app is in the background.

## Release checklist

- [ ] Version name and build number bumped in `pubspec.yaml`
- [ ] `flutter analyze` and `flutter test` clean
- [ ] Built with `key.properties` present (not the debug key)
- [ ] Play bundle built with `--dart-define=PLAY=true`; GitHub APKs built without it
- [ ] Tested on a real phone: read, play, generate, lock screen
- [ ] GitHub release with the arm64 APK and notes
- [ ] Play: `.aab` uploaded to the right track, release notes written
- [ ] Keystore backup still exists
