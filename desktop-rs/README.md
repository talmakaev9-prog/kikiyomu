# Kikiyomu for desktop (Rust)

Read books, listen to audiobooks, and turn any book into an audiobook on your own computer.
This is the Rust desktop app.

- Library for EPUB, PDF, MOBI, AZW3, FB2, CBZ, TXT, Markdown, HTML, MP3, M4B and folders of audio. Text files become EPUBs.
- Reader (EPUB, MOBI, FB2, CBZ with foliate-js; PDF in the window's own viewer) with a chapter list, progress bar, themes (same as the app, light, sepia, dark, pitch black), text size, page turning by keys, clicks or scrolling, highlights, notes, bookmarks and dictionary lookup.
- Audiobook player: chapters, speed, sleep timer, media keys, a read-along text panel, and playing the finished chapters of a book that is still being made.
- Makes audiobooks from a Kokoro server (the Kikiyomu server or your own), the built-in Kokoro voice, OpenAI-style servers, AllTalk, ElevenLabs or Piper. Each language has its own voice.
- Offline dictionaries (StarDict, Yomitan, Wiktionary, CC-CEDICT) and a saved word list you can export for Anki.
- Web stories from Archive of Our Own and Syosetu, with checks for new chapters.
- Opens library folders, audiobook ZIPs and backups made by the phone apps. A backup can be added to a library without replacing it.

## Start here

1. Run the installer (or `kikiyomu.exe`). A setup screen offers the extras (ffmpeg, the voice model) with checkboxes; skipped ones can be installed later in Settings. The library folder `Kikiyomu Library` is created next to the program the first time (changeable in Settings).
2. Drop a book into the window.
3. Open Voices to choose who reads each language (twelve starter voices, the full list, or make your own blend), and Settings, Voices & engine, to choose where the voice runs (processor or NVIDIA card).
4. Open the book and press **Make audiobook**.

The first screen walks through the same three steps. Press `?` in the app for the keyboard shortcuts.

## Folders

| Folder | What is in it |
| --- | --- |
| `crates/core` | All the logic: database, importers, text extraction, scheduler, voices, M4B, backups. Has the tests. |
| `crates/app` | The Tauri 2 window. Each command is a few lines that call the core. |
| `ui` | The screens: plain HTML, CSS and JavaScript, no build step. `ui/vendor/foliate-js` is the EPUB reader. |
| `docs` | [How it works](docs/HOW-IT-WORKS.md) and [Running and building](docs/RUNNING.md). |

## Status

What works, what was tested and what is still missing compared with the Flutter app is listed at the end of [How it works](docs/HOW-IT-WORKS.md).
