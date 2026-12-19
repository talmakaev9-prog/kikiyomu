import 'dart:async';
import 'dart:io';

import 'package:bookheaven/app_state.dart';
import 'package:bookheaven/core/db.dart';
import 'package:bookheaven/core/paths.dart';
import 'package:bookheaven/core/settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('three books, two at once: no book in two loops, the third starts when one finishes', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('bookheaven/native'), (_) async => null);
    final dir = await Directory.systemTemp.createTemp('kiki-sched');
    final settings = await AppSettings.load(dir.path);
    settings.set('booksAtOnce', 2);
    final app = AppServices.forTest(LibraryPaths(dir.path), settings, await Db.open(path: ':memory:'));
    int add(int book) => app.db.insert('tts_jobs', {'book_id': book, 'status': 'queued'});
    final first = add(1);
    final again = add(1); // a second job for book 1 (new chapters, say)
    add(2);
    add(3);

    final running = <int, Completer<void>>{}; // job id -> finish
    final books = <int>[];
    var most = 0;
    app.tts.runJobOverride = (j) async {
      expect(books, isNot(contains(j.bookId)), reason: 'book ${j.bookId} is already running');
      books.add(j.bookId);
      most = books.length > most ? books.length : most;
      final c = running[j.id] = Completer<void>();
      await c.future;
      books.remove(j.bookId);
      app.db.update('tts_jobs', {'status': 'done'}, 'id=?', [j.id]);
    };
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 100));

    app.tts.kick();
    app.tts.kick(); // a second kick must not add loops
    await settle();
    expect(books.toSet(), {1, 2}, reason: 'book 3 waits, and so does the second job of book 1');
    expect(running.keys, isNot(contains(again)));

    running[first]!.complete();
    await settle();
    expect(books, hasLength(2), reason: 'the free slot is taken at once');
    expect(running.keys, contains(again));

    running[again]!.complete();
    await settle();
    expect(books.toSet(), {2, 3}, reason: 'book 3 starts when book 1 is finished');

    for (final c in running.values) {
      if (!c.isCompleted) c.complete();
    }
    await settle();
    expect(most, 2);
    expect(app.db.scalar("SELECT COUNT(*) FROM tts_jobs WHERE status='done'"), 4);
    expect(app.tts.busy, isFalse);

    await settings.save();
    app.db.close();
    await dir.delete(recursive: true);
  }, skip: Platform.isWindows || Platform.isLinux ? false : 'books at once is a desktop setting');
}
