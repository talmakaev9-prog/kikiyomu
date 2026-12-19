import '../epub/epub.dart';

class PreparedChunk {
  PreparedChunk({
    required this.chapterIndex,
    required this.seq,
    required this.text,
    required this.lang,
    required this.kind,
    required this.paraEnd,
    required this.href,
    required this.paraIndex,
  });
  final int chapterIndex;
  final int seq;
  final String text;
  final String lang;
  final String kind; // title | text
  final bool paraEnd;
  final String href;
  final int paraIndex;
}

class PreparedChapter {
  PreparedChapter(this.index, this.title, this.href, this.chunks);
  final int index;
  final String title;
  final String href;
  final List<PreparedChunk> chunks;
}

final _sepLine = RegExp(r'^[\s\*＊\-－—–_=~〜・･·•◇◆□■○●☆★◎※#＃+＋.。…⁂]{3,}$');
final _punctRow = RegExp(r'([!?！？。、,.…\-—=~〜♪☆★◆◇■□●○※]{4,})');
final _emoji = RegExp(r'[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{1F000}-\u{1F2FF}\u{FE0F}]', unicode: true);
final _htmlTag = RegExp(r'<[^>]{1,200}>');
final _url = RegExp(r'https?://\S+');
final _footRef = RegExp(r'\[\d{1,3}\]|[¹²³⁰-⁹]+');

/// Web-text clean-up before speech: separators, punctuation rows, emoji and
/// stray HTML are removed (separators become pauses).
String cleanForSpeech(String s) {
  var t = s.replaceAll('­', '').replaceAll('​', '');
  t = t.replaceAll(_htmlTag, ' ');
  t = t.replaceAll(_url, ' ');
  t = t.replaceAll(_footRef, '');
  t = t.replaceAll(_emoji, '');
  t = t.replaceAllMapped(_punctRow, (m) => m.group(1)!.substring(0, 1));
  t = t.replaceAll(RegExp(r'[\s 　]+'), ' ').trim();
  return t;
}

bool isSeparator(String s) => _sepLine.hasMatch(s.trim());

/// Script-based language of a chunk inside a book of [bookLang].
String chunkLanguage(String text, String bookLang) {
  var kana = 0, han = 0, hangul = 0, latin = 0, cyr = 0, deva = 0, greek = 0, arab = 0;
  for (final r in text.runes) {
    if (r >= 0x3040 && r <= 0x30FF) {
      kana++;
    } else if (r >= 0x4E00 && r <= 0x9FFF) {
      han++;
    } else if ((r >= 0xAC00 && r <= 0xD7AF) || (r >= 0x1100 && r <= 0x11FF) || (r >= 0x3130 && r <= 0x318F)) {
      hangul++;
    } else if ((r >= 0x41 && r <= 0x5A) || (r >= 0x61 && r <= 0x7A) || (r >= 0xC0 && r <= 0x24F)) {
      latin++;
    } else if (r >= 0x0400 && r <= 0x04FF) {
      cyr++;
    } else if (r >= 0x0900 && r <= 0x097F) {
      deva++;
    } else if ((r >= 0x0370 && r <= 0x03FF) || (r >= 0x1F00 && r <= 0x1FFF)) {
      greek++;
    } else if (r >= 0x0600 && r <= 0x06FF) {
      arab++;
    }
  }
  if (kana > 0) return 'ja';
  if (hangul > 0) return 'ko';
  if (han > 0) return bookLang == 'ja' ? 'ja' : (bookLang == 'ko' ? 'ko' : 'zh');
  if (deva > latin) return 'hi';
  if (greek > latin) return 'el';
  if (arab > latin) return 'ar';
  if (cyr > latin) return bookLang == 'uk' ? 'uk' : 'ru';
  // A Latin-script passage inside a book in another script: read it in English.
  if (latin > 12 && const {'ja', 'zh', 'ko', 'hi', 'ru', 'uk', 'el', 'ar'}.contains(bookLang)) return 'en';
  return bookLang.isEmpty ? 'en' : bookLang;
}

bool _isCjk(String lang) => lang == 'ja' || lang == 'zh';

const _abbrev = {
  'Mr.': 'Mister',
  'Mrs.': 'Missus',
  'Ms.': 'Miz',
  'Dr.': 'Doctor',
  'Prof.': 'Professor',
  'Sr.': 'Senior',
  'Jr.': 'Junior',
  'vs.': 'versus',
  'etc.': 'et cetera',
  'e.g.': 'for example',
  'i.e.': 'that is',
  'approx.': 'approximately',
  'Capt.': 'Captain',
  'Lt.': 'Lieutenant',
  'Gen.': 'General',
  'Sgt.': 'Sergeant',
};

const _ones = ['zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine', 'ten', 'eleven', 'twelve',
  'thirteen', 'fourteen', 'fifteen', 'sixteen', 'seventeen', 'eighteen', 'nineteen'];
const _tens = ['', '', 'twenty', 'thirty', 'forty', 'fifty', 'sixty', 'seventy', 'eighty', 'ninety'];

String _under1000(int n) {
  final parts = <String>[];
  if (n >= 100) {
    parts.add('${_ones[n ~/ 100]} hundred');
    n %= 100;
  }
  if (n >= 20) {
    parts.add(n % 10 == 0 ? _tens[n ~/ 10] : '${_tens[n ~/ 10]}-${_ones[n % 10]}');
  } else if (n > 0 || parts.isEmpty) {
    parts.add(_ones[n]);
  }
  return parts.join(' ');
}

String numberToWords(int n) {
  if (n < 0) return 'minus ${numberToWords(-n)}';
  if (n < 1000) return _under1000(n);
  const scales = ['', 'thousand', 'million', 'billion'];
  final parts = <String>[];
  var i = 0;
  while (n > 0 && i < scales.length) {
    final chunk = n % 1000;
    if (chunk > 0) parts.insert(0, '${_under1000(chunk)}${scales[i].isEmpty ? '' : ' ${scales[i]}'}');
    n ~/= 1000;
    i++;
  }
  return parts.join(' ');
}

String _year(int y) {
  if (y >= 2000 && y < 2010) return numberToWords(y);
  final hi = y ~/ 100, lo = y % 100;
  if (lo == 0) return '${numberToWords(hi)} hundred';
  return '${numberToWords(hi)} ${lo < 10 ? 'oh ${numberToWords(lo)}' : numberToWords(lo)}';
}

/// English normaliser for engines that do not normalise themselves (Pocket TTS).
String normalizeEnglish(String s) {
  var t = s;
  _abbrev.forEach((k, v) => t = t.replaceAll(k, v));
  t = t.replaceAllMapped(RegExp(r'\$(\d+)(?:\.(\d\d))?'), (m) {
    final d = int.parse(m[1]!);
    final c = m[2] == null ? 0 : int.parse(m[2]!);
    return '${numberToWords(d)} dollar${d == 1 ? '' : 's'}${c > 0 ? ' and ${numberToWords(c)} cents' : ''}';
  });
  t = t.replaceAllMapped(RegExp(r'(\d+)%'), (m) => '${m[1]} percent');
  t = t.replaceAllMapped(RegExp(r'\b(\d+)(st|nd|rd|th)\b'), (m) {
    final w = numberToWords(int.parse(m[1]!));
    if (w.endsWith('one')) return '${w.substring(0, w.length - 3)}first';
    if (w.endsWith('two')) return '${w.substring(0, w.length - 3)}second';
    if (w.endsWith('three')) return '${w.substring(0, w.length - 5)}third';
    if (w.endsWith('five')) return '${w.substring(0, w.length - 4)}fifth';
    if (w.endsWith('eight')) return '${w}h';
    if (w.endsWith('nine')) return '${w.substring(0, w.length - 1)}th';
    if (w.endsWith('twelve')) return '${w.substring(0, w.length - 2)}fth';
    if (w.endsWith('y')) return '${w.substring(0, w.length - 1)}ieth';
    return '${w}th';
  });
  t = t.replaceAllMapped(RegExp(r'\b(1[1-9]\d\d|20\d\d)\b'), (m) => _year(int.parse(m[1]!)));
  t = t.replaceAllMapped(RegExp(r'\b\d{1,3}(,\d{3})+\b'), (m) => numberToWords(int.parse(m[0]!.replaceAll(',', ''))));
  t = t.replaceAllMapped(RegExp(r'\b(\d+)\.(\d+)\b'), (m) => '${numberToWords(int.parse(m[1]!))} point ${m[2]!.split('').map((d) => _ones[int.parse(d)]).join(' ')}');
  t = t.replaceAllMapped(RegExp(r'\b\d{1,12}\b'), (m) => numberToWords(int.parse(m[0]!)));
  t = t.replaceAll('&', ' and ');
  return t;
}

/// Splits a paragraph into sentences.
List<String> splitSentences(String p, String lang) {
  final out = <String>[];
  if (_isCjk(lang)) {
    final re = RegExp(r'[^。！？!?…]*[。！？!?…]+[」』）】"”]*|[^。！？!?…]+$');
    for (final m in re.allMatches(p)) {
      final s = m.group(0)!.trim();
      if (s.isNotEmpty) out.add(s);
    }
  } else {
    // Latin, Cyrillic, Hangul and Devanagari (। ॥) sentence ends.
    for (final s in p.split(RegExp(r'''(?<=[.!?…।॥]["'”’»)\]]*)\s+'''))) {
      if (s.trim().isNotEmpty) out.add(s.trim());
    }
  }
  // Never lose text: fall back to the whole paragraph.
  final kept = out.fold<int>(0, (a, b) => a + b.replaceAll(RegExp(r'\s'), '').length);
  if (out.isEmpty || kept < p.replaceAll(RegExp(r'\s'), '').length * 0.9) return [p.trim()];
  return out;
}

/// Splits [text] into pieces of at most [max] characters at sentence (then
/// clause) boundaries, for providers that take less than a chunk.
List<String> splitToLimit(String text, String lang, int max) {
  if (text.length <= max) return [text];
  final out = <String>[];
  final buf = StringBuffer();
  for (final s in splitSentences(text, lang).expand((s) => _splitLong(s, max))) {
    if (buf.isNotEmpty && buf.length + s.length + 1 > max) {
      out.add(buf.toString().trim());
      buf.clear();
    }
    if (buf.isNotEmpty && !_isCjk(lang)) buf.write(' ');
    buf.write(s);
  }
  if (buf.isNotEmpty) out.add(buf.toString().trim());
  return out;
}

List<String> _splitLong(String s, int max) {
  if (s.length <= max) return [s];
  final out = <String>[];
  var rest = s;
  while (rest.length > max) {
    var cut = -1;
    for (final sep in ['、', '，', ',', ';', '；', ':', '：', ' — ', ' ']) {
      final i = rest.lastIndexOf(sep, max);
      if (i > max ~/ 3) {
        cut = i + sep.length;
        break;
      }
    }
    if (cut <= 0) cut = max;
    out.add(rest.substring(0, cut).trim());
    rest = rest.substring(cut).trim();
  }
  if (rest.isNotEmpty) out.add(rest);
  return out;
}

/// Chapters -> chunks near each engine's sweet spot. Chunks never cross a
/// paragraph, so paragraph pauses fall in the right place.
List<PreparedChapter> prepareChapters(
  List<TextChapter> chapters, {
  required String bookLang,
  required int targetChars,
  bool speakNotes = false,
  Map<String, String> pronunciations = const {},
  Set<int>? onlyChapters,
}) {
  final out = <PreparedChapter>[];
  for (final ch in chapters) {
    if (onlyChapters != null && !onlyChapters.contains(ch.index)) continue;
    final chunks = <PreparedChunk>[];
    var seq = 0;
    String applyPron(String s) {
      var t = s;
      pronunciations.forEach((k, v) {
        if (k.isNotEmpty) t = t.replaceAll(k, v);
      });
      return t;
    }

    final title = cleanForSpeech(applyPron(ch.title));
    if (title.isNotEmpty) {
      chunks.add(PreparedChunk(
        chapterIndex: ch.index,
        seq: seq++,
        text: title,
        lang: chunkLanguage(title, bookLang),
        kind: 'title',
        paraEnd: true,
        href: ch.href,
        paraIndex: -1,
      ));
    }
    for (var pi = 0; pi < ch.paragraphs.length; pi++) {
      final para = ch.paragraphs[pi];
      if (para.isNote && !speakNotes) continue;
      if (isSeparator(para.text)) {
        if (chunks.isNotEmpty) {
          // Turn the separator into a longer pause by marking a paragraph end.
          final last = chunks.removeLast();
          chunks.add(PreparedChunk(
            chapterIndex: last.chapterIndex,
            seq: last.seq,
            text: last.text,
            lang: last.lang,
            kind: last.kind,
            paraEnd: true,
            href: last.href,
            paraIndex: last.paraIndex,
          ));
        }
        continue;
      }
      final text = cleanForSpeech(applyPron(para.text));
      if (text.isEmpty) continue;
      // Skip a heading that repeats the chapter title.
      if (para.isHeading && pi < 3 && text == title) continue;
      final lang = chunkLanguage(text, bookLang);
      final target = _isCjk(lang) ? (targetChars * 0.45).round() : targetChars;
      final max = (target * 1.35).round();
      final sentences = splitSentences(text, lang).expand((s) => _splitLong(s, max)).toList();
      final buf = StringBuffer();
      void emit(bool paraEnd) {
        final t = buf.toString().trim();
        buf.clear();
        if (t.isEmpty || !RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(t)) return;
        chunks.add(PreparedChunk(
          chapterIndex: ch.index,
          seq: seq++,
          text: t,
          lang: chunkLanguage(t, bookLang),
          kind: 'text',
          paraEnd: paraEnd,
          href: ch.href,
          paraIndex: pi,
        ));
      }

      for (final s in sentences) {
        if (buf.isNotEmpty && buf.length + s.length + 1 > target) emit(false);
        if (buf.isNotEmpty && !_isCjk(lang)) buf.write(' ');
        buf.write(s);
      }
      emit(true);
    }
    if (chunks.any((c) => c.kind == 'text')) out.add(PreparedChapter(ch.index, ch.title, ch.href, chunks));
  }
  return out;
}
