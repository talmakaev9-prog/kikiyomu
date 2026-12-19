// Entry point for the browser build:
//   flutter build web --release -t lib/main_web.dart --base-href /app/
//
// The Android entry point (main.dart) pulls in dart:io, SQLite, the Kotlin
// bridge, TTS and the loopback server; none of that exists in a browser. This
// entry point uses only platform-free modules (themes, the PDF reader module,
// the EPUB parser) plus browser adapters in lib/web_app/.
import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';

import 'web_app/web_app.dart';
import 'web_app/web_store.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await pdfrxFlutterInitialize();
  } catch (e) {
    debugPrint('Kikiyomu: PDFium (WASM) init failed: $e');
  }
  final store = await WebStore.open();
  runApp(WebReaderApp(store: store));
}
