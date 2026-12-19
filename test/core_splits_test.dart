import 'package:bookheaven/tts/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the phone keeps its old benchmark splits', () {
    expect(coreSplits(4), [(1, 4), (2, 2), (4, 1)]);
  });

  test('no split uses more cores than allowed', () {
    for (var c = 1; c <= 64; c++) {
      for (final (w, t) in [...coreSplits(c), defaultSplit(c)]) {
        expect(w, inInclusiveRange(1, 8), reason: 'cores $c');
        expect(t, inInclusiveRange(1, 8), reason: 'cores $c');
        expect(w * t, lessThanOrEqualTo(c), reason: 'cores $c: $w × $t');
      }
    }
  });

  test('the default split uses every core where it divides', () {
    expect(defaultSplit(16), (4, 4));
    expect(defaultSplit(6), (2, 3));
    expect(defaultSplit(64), (8, 8));
    expect(defaultSplit(1), (1, 1));
  });
}
