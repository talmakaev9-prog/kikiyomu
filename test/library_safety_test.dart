import 'dart:io';

import 'package:bookheaven/core/paths.dart';
import 'package:bookheaven/library/library_mover.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a library move only touches what belongs to the library', () {
    // The library folder may be Download or Documents.
    for (final mine in ['.bookheaven/settings.json', 'books/A/B/b.epub', 'audiobooks/3/x.m4b', r'cache\covers\t.png', 'My MP3s/01.mp3']) {
      expect(belongsToLibrary(mine, ['My MP3s']), isTrue, reason: mine);
    }
    for (final theirs in ['passport.pdf', 'Photos/cat.jpg', 'books.zip', 'booksmarks/a', 'books/../tax.pdf', 'My MP3s 2/01.mp3']) {
      expect(belongsToLibrary(theirs, ['My MP3s']), isFalse, reason: theirs);
    }
    expect(belongsToLibrary('passport.pdf', ['.']), isFalse);
  });

  test('atomic writes replace an existing file', () async {
    final dir = Directory.systemTemp.createTempSync('kiki');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/f.txt';
    await atomicWriteString(path, 'one');
    await atomicWriteString(path, 'two');
    await atomicWriteBytes(path, 'three'.codeUnits);
    expect(File(path).readAsStringSync(), 'three');
    expect(dir.listSync(), hasLength(1));
  });
}
