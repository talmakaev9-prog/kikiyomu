import 'package:bookheaven/audio/audiobook_pack.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('bundle paths stay inside the pack', () {
    expect(safeBundlePath('audio/My Book.m4b'), isTrue);
    expect(safeBundlePath('book/My Book.epub'), isTrue);
    for (final bad in [
      '',
      'README.txt', // not under book/ or audio/
      '/etc/passwd',
      'audio/../../x',
      'audio//x.m4b',
      'audio/./x.m4b',
      r'audio\x.m4b',
      'C:/x.m4b',
      'audio/x\u0000.m4b',
      'audio/${'a' * 240}',
    ]) {
      expect(safeBundlePath(bad), isFalse, reason: bad);
    }
  });
}
