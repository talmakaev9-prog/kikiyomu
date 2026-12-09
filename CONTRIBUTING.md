# Contributing to BookHeaven

Thanks for helping. Bug reports, fixes, story-site recipes, translations and
new features are all welcome.

## Report a bug or ask for something

Open an [issue](../../issues). For a bug, say what you did, what happened, and
what you expected, plus your Android version and phone. Settings → Debug log →
Copy gives a log you can paste (check it for anything private first).

## Send a change

1. For anything bigger than a small fix, open an issue first so two people do
   not build the same thing.
2. Fork the repository and make a branch.
3. Set up and build as described in the [README](README.md#build-the-apk-windows).
4. Run `flutter analyze` and fix what it reports. Add a test in `test/` for
   new logic that is easy to get wrong (parsers, file handling, anything
   security related).
5. Keep the change focused, and explain the why in the pull request.

For UI work, use the colours, motion and widgets in `lib/ui/theme.dart`,
`lib/ui/cover_frame.dart` and `lib/ui/widgets.dart` instead of adding new
styles.

## Licence

By contributing you agree that your work is released under the
[MIT License](LICENSE).
