// Files shaped like each platform's exports, in test/fixtures, must keep importing:
// one audiobook bundle and one backup per platform, plus an encrypted (BHENC1) backup.
// The Android backup uses the old schema 1.
import 'dart:io';

import 'package:bookheaven/app_state.dart';
import 'package:bookheaven/audio/audiobook_pack.dart';
import 'package:bookheaven/core/db.dart';
import 'package:bookheaven/core/paths.dart';
import 'package:bookheaven/core/settings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late AppServices app;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('kiki-cross');
    final paths = LibraryPaths(dir.path);
    await paths.ensure();
    app = AppServices.forTest(paths, await AppSettings.load(dir.path), await Db.open(path: ':memory:'));
  });

  tearDown(() async {
    app.db.close();
    await dir.delete(recursive: true);
  });

  for (final from in ['android', 'ios', 'windows', 'linux']) {
    test('audiobook bundle from $from', () async {
      final zip = 'test/fixtures/$from-audiobook.zip';
      expect(await AudiobookPack.isPack(zip), isTrue);
      final r = await AudiobookPack(app).import(zip);
      expect(r.error, isNull);
      expect(r.book!.title, 'From $from');
      final ab = app.db.first('SELECT * FROM audiobooks WHERE book_id=?', [r.book!.id])!;
      expect(File(app.paths.abs(ab['path'] as String)).readAsStringSync(), 'not really audio');
      expect(File(app.paths.abs(ab['timing_path'] as String)).existsSync(), isTrue);
    });
  }

  for (final (name, from, password) in [
    ('android', 'android', null),
    ('ios', 'ios', null),
    ('windows', 'windows', null),
    ('linux', 'linux', null),
    ('ios-encrypted', 'ios', 'kikiyomu'),
  ]) {
    test('backup $name', () async {
      final r = await app.backup.restore('test/fixtures/$name.bhbackup', password: password, replace: false);
      expect(r.booksMissing, 0);
      final books = app.db.query('SELECT * FROM books');
      expect(books, hasLength(1));
      expect(books.single['title'], 'From $from');
      expect(File(app.paths.abs(books.single['path'] as String)).existsSync(), isTrue);
      expect(app.db.scalar('SELECT total FROM progress WHERE book_id=?', [books.single['id']]), 0.5);
    });
  }
}
