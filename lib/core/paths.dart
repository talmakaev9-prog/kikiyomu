import 'dart:io';

import 'package:path/path.dart' as p;

/// Layout of the user-picked library folder (the source of truth).
///
/// <Library>/
///   .bookheaven/   library.db (mirror), settings.json, schema_version, recipes/
///   books/<Author>/<Title>/<file>
///   audiobooks/<bookId>/<Title>.m4b, cover.jpg, timing.json, .parts/
///   dictionaries/
///   models/
///   fonts/
///   backups/
///   cache/         safe to delete
class LibraryPaths {
  LibraryPaths(this.root);
  final String root;

  String get meta => p.join(root, '.bookheaven');
  String get dbMirror => p.join(meta, 'library.db');
  String get schemaVersion => p.join(meta, 'schema_version');
  String get recipes => p.join(meta, 'recipes');
  String get books => p.join(root, 'books');
  String get audiobooks => p.join(root, 'audiobooks');
  String get dictionaries => p.join(root, 'dictionaries');
  String get models => p.join(root, 'models');
  String get fonts => p.join(root, 'fonts');
  String get backups => p.join(root, 'backups');
  String get cache => p.join(root, 'cache');
  String get webCache => p.join(cache, 'web');
  String get ttsCache => p.join(cache, 'tts');
  String get covers => p.join(cache, 'covers');

  String audiobookDir(int bookId) => p.join(audiobooks, '$bookId');
  String partsDir(int bookId) => p.join(audiobookDir(bookId), '.parts');

  Future<void> ensure() async {
    for (final d in [meta, recipes, books, audiobooks, dictionaries, models, fonts, backups, cache, webCache, ttsCache, covers]) {
      await Directory(d).create(recursive: true);
    }
    final nomedia = File(p.join(cache, '.nomedia'));
    if (!await nomedia.exists()) await nomedia.writeAsString('');
  }

  /// Library-relative path for storage in the database.
  String rel(String absolute) => p.relative(absolute, from: root).replaceAll('\\', '/');
  String abs(String relative) => p.isAbsolute(relative) ? relative : p.join(root, relative);
}

/// Safe file/folder name.
String safeName(String s, {int max = 80}) {
  var t = s.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_').trim();
  t = t.replaceAll(RegExp(r'\s+'), ' ');
  if (t.startsWith('.')) t = '_${t.substring(1)}';
  if (t.isEmpty) t = 'Untitled';
  if (t.length > max) t = t.substring(0, max).trim();
  return t;
}

/// Write via a temp file then rename, so a crash never leaves half a file.
Future<void> atomicWriteBytes(String path, List<int> bytes) async {
  final tmp = File('$path.tmp${DateTime.now().microsecondsSinceEpoch}');
  await tmp.parent.create(recursive: true);
  await tmp.writeAsBytes(bytes, flush: true);
  await tmp.rename(path);
}

Future<void> atomicWriteString(String path, String s) async {
  final tmp = File('$path.tmp${DateTime.now().microsecondsSinceEpoch}');
  await tmp.parent.create(recursive: true);
  await tmp.writeAsString(s, flush: true);
  await tmp.rename(path);
}
