import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../audio/audio_library.dart';
import '../audio/player_screen.dart';
import '../core/debug_log.dart';
import '../core/models.dart';
import '../epub/epub.dart';
import '../tts/extract.dart';
import '../ui/debug_log_screen.dart';
import 'pdf_reader_screen.dart';
import 'reader_style.dart';

// Native reader: the book's text is laid out and painted by Flutter itself
// (TextPainter, one per paragraph, sliced into pages by line). No WebView and
// no images are involved, so it works on GPUs where the WebView reader and
// image-based views stay blank.
//
// Approach inspired by flutter_read (ysbing/flutter_read, LGPLv3): paginate
// text with Flutter's text engine and draw each page directly on a canvas.
// No code is copied from it; the layout works per paragraph with
// TextPainter.computeLineMetrics, which handles kerning, ligatures, any
// script and justification properly.

class NativeReaderScreen extends StatefulWidget {
  const NativeReaderScreen({super.key, required this.book, this.initialHref});
  final Book book;

  /// Open at this chapter (contents entry path, optionally with #fragment)
  /// instead of the saved position.
  final String? initialHref;

  @override
  State<NativeReaderScreen> createState() => _NativeReaderScreenState();
}

/// One piece of a paragraph shown on a page: the vertical range [from, to)
/// of the paragraph's TextPainter, drawn at [dy] from the top of the page.
class _Slice {
  _Slice(this.tp, this.from, this.to, this.dy, this.dx, this.width, this.paraStart);
  final TextPainter tp;
  final double from;
  final double to;
  final double dy;
  final double dx;
  final double width;
  final int paraStart; // chapter char offset of the paragraph's first character
}

class _Page {
  _Page(this.startChar);
  final int startChar; // offset in the chapter's text where the page starts
  final List<_Slice> slices = [];
  String preview = '';
}

class _ChapterLayout {
  _ChapterLayout(this.pages, this.painters, this.totalChars);
  final List<_Page> pages;
  final List<TextPainter> painters;
  final int totalChars;

  int pageForChar(int c) {
    var i = 0;
    while (i + 1 < pages.length && pages[i + 1].startChar <= c) {
      i++;
    }
    return i;
  }

  void dispose() {
    for (final t in painters) {
      t.dispose();
    }
  }
}

/// Everything that changes the layout. Equal specs share layouts.
class _Spec {
  _Spec({
    required this.width,
    required this.height,
    required this.fontSize,
    required this.lineHeight,
    required this.justify,
    required this.fontFamily,
    required this.fg,
  });
  final double width;
  final double height;
  final double fontSize;
  final double lineHeight;
  final bool justify;
  final String? fontFamily;
  final Color fg;

  String get key => '$width|$height|$fontSize|$lineHeight|$justify|$fontFamily|${fg.toARGB32()}';
}

class _NativeReaderScreenState extends State<NativeReaderScreen> with WidgetsBindingObserver {
  AppServices get app => AppServices.I;
  Book get book => widget.book;

  List<TextChapter>? _chapters;
  List<int> _chapterChars = const [];
  int _bookChars = 1;
  String? _error;

  int _ch = 0;
  int _page = 0;
  int _pendingChar = 0; // char offset to restore after (re)layout
  bool _restorePending = true;
  int _direction = 1;
  bool _controls = false;

  final Map<int, _ChapterLayout> _layouts = {};
  String? _layoutKey;
  Timer? _saveTimer;
  static final Set<String> _loadedFonts = {};

  // Read-along with the audiobook: the spoken sentence is highlighted and the page follows it.
  Audiobook? _ab;
  List<TimingEntry> _timing = const [];
  List<int> _entryCh = const []; // chapter of each timing entry
  final Map<int, Map<int, (int, int)>> _ranges = {}; // chapter -> entry -> (start, end) chars
  bool _follow = true;
  bool _wasActive = false;
  int _entry = -1;
  StreamSubscription? _posSub;

  void _log(String m) => DebugLog.info('native-reader', m);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    app.library.markOpened(book.id);
    _load();
    _initReadAlong();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _posSub?.cancel();
    app.player.nowPlaying.removeListener(_tick);
    _saveNow();
    _saveTimer?.cancel();
    for (final l in _layouts.values) {
      l.dispose();
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _saveNow();
  }

  // ----------------------------------------------------------------- loading

  Future<void> _load() async {
    final sw = Stopwatch()..start();
    final path = app.library.absPath(book);
    _log('Opening "${book.title}" (${book.format}) from $path');
    try {
      if (!File(path).existsSync()) throw StateError('Book file not found: $path');
      await _loadUserFont();
      final chapters = await extractChapters(app, book, includeNotes: true);
      if (chapters.isEmpty) throw StateError('No readable text found in this book.');
      final chars = [for (final c in chapters) c.paragraphs.fold<int>(0, (a, b) => a + b.text.length + 1)];
      // Restore the saved position (shared with the web reader by chapter file).
      final last = app.library.progress(book.id);
      var ch = 0;
      var charOffset = 0;
      if (last != null) {
        final href = last.chapterHref;
        var i = href == null ? -1 : chapters.indexWhere((c) => c.href == href || p.basename(c.href) == p.basename(href));
        if (i < 0 && last.cfi == null) i = last.chapterIndex.clamp(0, chapters.length - 1);
        if (i < 0) i = _chapterForFraction(chars, last.totalProgression);
        ch = i;
        charOffset = (last.progression.clamp(0.0, 1.0) * chars[ch]).round();
        if (last.cfi != null && href != null && last.progression == 0) {
          // Saved by the web reader, which keeps only the whole-book fraction.
          final before = chars.take(ch).fold<int>(0, (a, b) => a + b);
          final total = chars.fold<int>(0, (a, b) => a + b);
          charOffset = (last.totalProgression * total - before).round().clamp(0, chars[ch]);
        }
      }
      final want = widget.initialHref?.split('#').first;
      if (want != null && want.isNotEmpty) {
        var i = chapters.indexWhere((c) => c.href == want);
        if (i < 0) i = chapters.indexWhere((c) => p.basename(c.href) == p.basename(want));
        if (i >= 0) {
          ch = i;
          charOffset = 0;
          _log('Opening at chosen chapter $i ($want)');
        } else {
          _log('Chosen chapter $want not found in the text; using saved position');
        }
      }
      if (!mounted) return;
      setState(() {
        _chapters = chapters;
        _chapterChars = chars;
        _bookChars = chars.fold<int>(0, (a, b) => a + b).clamp(1, 1 << 62);
        _ch = ch;
        _pendingChar = charOffset;
        _restorePending = true;
      });
      _mapEntries();
      _tick();
      _log('Ready: ${chapters.length} chapters, $_bookChars characters, in ${sw.elapsedMilliseconds} ms; '
          'starting at chapter $ch, char $charOffset');
    } catch (e, st) {
      DebugLog.error('native-reader', e, st);
      if (mounted) setState(() => _error = '$e');
    }
  }

  int _chapterForFraction(List<int> chars, double f) {
    final total = chars.fold<int>(0, (a, b) => a + b);
    var acc = 0;
    for (var i = 0; i < chars.length; i++) {
      acc += chars[i];
      if (acc >= f * total) return i;
    }
    return chars.length - 1;
  }

  /// Fonts added in Settings → Reading fonts.
  Future<void> _loadUserFont() async {
    final name = app.settings.get<String>('readerFont');
    if (readerFonts.containsKey(name) || _loadedFonts.contains(name)) return;
    for (final f in (app.settings.get<List>('userFonts')).cast<String>()) {
      if (p.basenameWithoutExtension(f) != name) continue;
      try {
        final file = File(f);
        if (!file.existsSync()) return;
        final loader = FontLoader(name)..addFont(file.readAsBytes().then((b) => ByteData.sublistView(b)));
        await loader.load();
        _loadedFonts.add(name);
      } catch (e) {
        _log('Could not load font $f: $e');
      }
      return;
    }
  }

  // ------------------------------------------------------------------ layout

  _Spec _spec(Size viewport) {
    final s = app.settings;
    final theme = readerThemeById(s.get<String>('readerTheme'));
    final marginPct = s.get<int>('readerMargin').clamp(0, 20);
    final hPad = 16 + viewport.width * marginPct / 100;
    const top = 34.0, bottom = 30.0;
    final font = s.get<String>('readerFont');
    String? family;
    if (font.startsWith('serif')) {
      family = 'serif';
    } else if (font.startsWith('sans') || font == 'atkinson') {
      family = 'sans-serif';
    } else if (font == 'publisher') {
      family = 'serif';
    } else if (_loadedFonts.contains(font)) {
      family = font;
    }
    return _Spec(
      width: (viewport.width - hPad * 2).floorToDouble(),
      height: (viewport.height - top - bottom).floorToDouble(),
      fontSize: 18 * s.get<int>('readerFontSize') / 100,
      lineHeight: s.get<double>('readerLineHeight'),
      justify: s.get<bool>('readerJustify'),
      fontFamily: family,
      fg: theme.fg,
    );
  }

  _ChapterLayout _layout(int index, _Spec spec) {
    final key = spec.key;
    if (_layoutKey != key) {
      // Settings or screen size changed: keep the reading spot, redo pages.
      if (_layoutKey != null && _layouts.containsKey(_ch) && !_restorePending) {
        final cur = _layouts[_ch]!;
        _pendingChar = cur.pages[_page.clamp(0, cur.pages.length - 1)].startChar;
        _restorePending = true;
      }
      for (final l in _layouts.values) {
        l.dispose();
      }
      _layouts.clear();
      _layoutKey = key;
    }
    final cached = _layouts[index];
    if (cached != null) return cached;

    // Keep only the chapters around the current one.
    for (final k in _layouts.keys.toList()) {
      if ((k - index).abs() > 1 && (k - _ch).abs() > 1) {
        _layouts.remove(k)!.dispose();
      }
    }
    final sw = Stopwatch()..start();
    final l = _buildLayout(_chapters![index], spec);
    if (sw.elapsedMilliseconds > 300) _log('Laid out chapter $index: ${l.pages.length} pages in ${sw.elapsedMilliseconds} ms');
    _layouts[index] = l;
    return l;
  }

  _ChapterLayout _buildLayout(TextChapter chapter, _Spec spec) {
    final body = TextStyle(
      color: spec.fg,
      fontSize: spec.fontSize,
      height: spec.lineHeight,
      fontFamily: spec.fontFamily,
    );
    final heading = body.copyWith(fontSize: spec.fontSize * 1.35, fontWeight: FontWeight.w700, height: 1.3);
    final note = body.copyWith(fontSize: spec.fontSize * 0.85, color: spec.fg.withValues(alpha: 0.75));
    final paraGap = spec.fontSize * 0.55;
    final headingGap = spec.fontSize * 1.1;

    final pages = <_Page>[];
    final painters = <TextPainter>[];
    var page = _Page(0);
    var y = 0.0;
    var charPos = 0;

    void newPage(int startChar) {
      if (page.slices.isNotEmpty) pages.add(page);
      page = _Page(startChar);
      y = 0;
    }

    for (final para in chapter.paragraphs) {
      final text = para.text.trim();
      if (text.isEmpty) {
        charPos += para.text.length + 1;
        continue;
      }
      final style = para.isHeading ? heading : (para.isNote ? note : body);
      final tp = TextPainter(
        text: TextSpan(text: text, style: style),
        textAlign: para.isHeading ? TextAlign.center : (spec.justify ? TextAlign.justify : TextAlign.start),
        textDirection: _isRtl(text) ? TextDirection.rtl : TextDirection.ltr,
        textScaler: TextScaler.noScaling,
      )..layout(minWidth: spec.width, maxWidth: spec.width);
      painters.add(tp);

      // Space above the paragraph (not at the top of a page).
      if (y > 0) {
        y += para.isHeading ? headingGap : paraGap;
        if (y >= spec.height) newPage(charPos);
      }

      final lines = tp.computeLineMetrics();
      var lineTop = 0.0;
      var sliceFrom = 0.0;
      var sliceDy = y;
      for (var i = 0; i < lines.length; i++) {
        final lh = lines[i].height;
        if (y + lh > spec.height && y > 0) {
          // This line does not fit: close the slice, continue on a new page.
          if (lineTop > sliceFrom) {
            page.slices.add(_Slice(tp, sliceFrom, lineTop, sliceDy, 0, spec.width, charPos));
          }
          final offsetInPara = tp.getPositionForOffset(Offset(0, lineTop + 1)).offset;
          newPage(charPos + offsetInPara);
          sliceFrom = lineTop;
          sliceDy = 0;
        }
        y += lh;
        lineTop += lh;
      }
      if (lineTop > sliceFrom) page.slices.add(_Slice(tp, sliceFrom, lineTop, sliceDy, 0, spec.width, charPos));
      if (page.preview.isEmpty) page.preview = text.length > 80 ? text.substring(0, 80) : text;
      charPos += para.text.length + 1;
    }
    if (page.slices.isNotEmpty || pages.isEmpty) pages.add(page);
    return _ChapterLayout(pages, painters, charPos);
  }

  static final _rtlChars = RegExp(r'[֐-ࣿיִ-﷿ﹰ-﻿]');
  bool _isRtl(String s) => _rtlChars.hasMatch(s.length > 40 ? s.substring(0, 40) : s);

  // -------------------------------------------------------------- navigation

  void _go(int ch, int page, {int direction = 1}) {
    setState(() {
      _follow = false;
      _ch = ch;
      _page = page;
      _direction = direction;
    });
    if (app.settings.get<bool>('pageTurnHaptics')) HapticFeedback.selectionClick();
    _scheduleSave();
  }

  void _next(_Spec spec) {
    final l = _layout(_ch, spec);
    if (_page < l.pages.length - 1) {
      _go(_ch, _page + 1);
    } else if (_ch < _chapters!.length - 1) {
      _go(_ch + 1, 0);
    }
  }

  void _prev(_Spec spec) {
    if (_page > 0) {
      _go(_ch, _page - 1, direction: -1);
    } else if (_ch > 0) {
      final l = _layout(_ch - 1, spec);
      _go(_ch - 1, l.pages.length - 1, direction: -1);
    }
  }

  void _jumpToChapter(int ch) {
    setState(() {
      _follow = false;
      _ch = ch.clamp(0, _chapters!.length - 1);
      _page = 0;
      _pendingChar = 0;
      _restorePending = false;
    });
    _scheduleSave();
  }

  void _jumpToFraction(double f) {
    _follow = false;
    final target = (f * _bookChars).round();
    var acc = 0;
    for (var i = 0; i < _chapterChars.length; i++) {
      if (acc + _chapterChars[i] > target || i == _chapterChars.length - 1) {
        setState(() {
          _ch = i;
          _pendingChar = (target - acc).clamp(0, _chapterChars[i]);
          _restorePending = true;
        });
        _scheduleSave();
        return;
      }
      acc += _chapterChars[i];
    }
  }

  // ---------------------------------------------------------------- progress

  double get _total {
    final l = _layouts[_ch];
    if (l == null || _chapters == null) return 0;
    final before = _chapterChars.take(_ch).fold<int>(0, (a, b) => a + b);
    final c = l.pages[_page.clamp(0, l.pages.length - 1)].startChar;
    return ((before + c) / _bookChars).clamp(0.0, 1.0);
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 1500), _saveNow);
  }

  void _saveNow() {
    _saveTimer?.cancel();
    final chapters = _chapters;
    final l = _layouts[_ch];
    if (chapters == null || l == null) return;
    final pg = l.pages[_page.clamp(0, l.pages.length - 1)];
    final c = chapters[_ch];
    app.library.saveProgress(Locator(
      bookId: book.id,
      format: book.format,
      chapterIndex: c.index,
      chapterHref: c.href,
      chapterTitle: c.title,
      progression: _chapterChars[_ch] == 0 ? 0 : pg.startChar / _chapterChars[_ch],
      totalProgression: _total,
      textHighlight: pg.preview.length > 40 ? pg.preview.substring(0, 40) : pg.preview,
      textAfter: pg.preview.length > 40 ? pg.preview.substring(40) : '',
    ));
  }

  // -------------------------------------------------------------- read-along

  bool get _readAlong => _timing.isNotEmpty && _entryCh.isNotEmpty && app.player.nowPlaying.value?.audiobook.id == _ab?.id;

  Future<void> _initReadAlong() async {
    final ab = app.audio.audiobookForBook(book.id);
    if (ab == null || !ab.generated || ab.timingPath == null) return;
    final t = await app.audio.loadTiming(ab);
    if (!mounted || t.isEmpty) return;
    _ab = ab;
    _timing = t;
    app.player.nowPlaying.addListener(_tick);
    _posSub = app.player.player.positionStream.listen((_) => _tick());
    _mapEntries();
    _tick();
  }

  int _chapterOf(String href) {
    final h = href.split('#').first, cs = _chapters!;
    final i = cs.indexWhere((c) => c.href == h);
    return i >= 0 ? i : cs.indexWhere((c) => p.basename(c.href) == p.basename(h));
  }

  void _mapEntries() {
    if (_chapters == null || _timing.isEmpty || _entryCh.isNotEmpty) return;
    final byHref = <String, int>{};
    var cur = 0;
    _entryCh = [
      for (final e in _timing)
        () {
          final h = e.href;
          if (h != null) {
            final i = byHref.putIfAbsent(h, () => _chapterOf(h));
            if (i >= 0) cur = i;
          }
          return cur;
        }()
    ];
  }

  /// Where each spoken sentence of chapter [ch] sits in the chapter text (same offsets as the page layout).
  Map<int, (int, int)> _rangesOf(int ch) => _ranges[ch] ??= _locateAll(ch);

  Map<int, (int, int)> _locateAll(int ch) {
    final paras = _chapters![ch].paragraphs;
    final starts = <int>[];
    var pos = 0;
    for (final q in paras) {
      starts.add(pos);
      pos += q.text.length + 1;
    }
    final texts = [for (final q in paras) q.text.trim()];
    (int, int, int)? find(String t, int from, int off) {
      final key = t.length > 30 ? t.substring(0, 30) : t;
      for (var i = from; i < texts.length; i++) {
        final o = i == from ? off : 0;
        var at = texts[i].indexOf(t, o);
        if (at >= 0) return (i, at, t.length);
        at = texts[i].indexOf(key, o);
        if (at >= 0) return (i, at, math.min(t.length, texts[i].length - at));
      }
      return null;
    }

    final out = <int, (int, int)>{};
    var pi = 0, off = 0;
    for (var k = 0; k < _timing.length; k++) {
      if (_entryCh[k] != ch) continue;
      final t = _timing[k].text.trim();
      if (t.isEmpty) continue;
      final hit = find(t, pi, off) ?? find(t, 0, 0);
      if (hit == null) continue;
      out[k] = (starts[hit.$1] + hit.$2, starts[hit.$1] + hit.$2 + hit.$3);
      pi = hit.$1;
      off = hit.$2 + hit.$3;
    }
    return out;
  }

  /// The spoken sentence if it is in the chapter on screen.
  (int, int)? _highlight() => _readAlong && _entry >= 0 && _entryCh[_entry] == _ch ? _rangesOf(_ch)[_entry] : null;

  /// The timing entry under [local] (a point of the text area of [page]), or null.
  int? _entryAt(_Page page, Offset local) {
    for (final s in page.slices) {
      if (local.dy < s.dy || local.dy >= s.dy + (s.to - s.from)) continue;
      final c = s.paraStart + s.tp.getPositionForOffset(Offset(local.dx - s.dx, local.dy - s.dy + s.from)).offset;
      for (final e in _rangesOf(_ch).entries) {
        if (c >= e.value.$1 && c < e.value.$2) return e.key;
      }
      return null;
    }
    return null;
  }

  /// Called as the audio plays: tracks the spoken sentence and, when following, turns the page to it.
  void _tick() {
    final ab = _ab;
    if (!mounted || ab == null || _entryCh.isEmpty) return;
    final active = _readAlong;
    final n = active ? app.audio.indexAt(ab, app.player.absolutePositionMs) : -1;
    if (n == _entry && active == _wasActive) return;
    setState(() {
      _wasActive = active;
      _entry = n;
      if (n < 0 || !_follow) return;
      final ch = _entryCh[n], r = _rangesOf(ch)[n], l = _layouts[ch];
      if (r == null) return;
      if (ch == _ch && l != null) {
        final pg = l.pageForChar(r.$1);
        if (pg != _page) {
          _direction = pg > _page ? 1 : -1;
          _page = pg;
          _scheduleSave();
        }
      } else {
        _ch = ch;
        _pendingChar = r.$1;
        _restorePending = true;
        _scheduleSave();
      }
    });
  }

  Widget _followChip(ReaderTheme theme) {
    final on = _follow;
    return Material(
      color: theme.fg.withValues(alpha: on ? 0.16 : 0.1),
      shape: const StadiumBorder(),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: () {
          setState(() => _follow = !on);
          if (!on) {
            _wasActive = false; // make the next tick turn the page to the sentence being spoken
            _entry = -2;
            _tick();
          }
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Text(on ? 'Following audio' : 'Follow audio', style: TextStyle(color: theme.fg.withValues(alpha: 0.8), fontSize: 12)),
        ),
      ),
    );
  }

  Future<void> _listen() async {
    final ab = app.audio.audiobookForBook(book.id);
    if (ab == null) return;
    int? startMs;
    final l = _layouts[_ch];
    if (ab.generated && l != null) {
      startMs = await app.audio.audioPositionForText(ab, _chapters![_ch].href, l.pages[_page.clamp(0, l.pages.length - 1)].preview);
    }
    if (!mounted) return;
    _follow = true;
    await app.player.openAudiobook(ab, startAtMs: startMs);
    if (!mounted) return;
    openPlayer(context);
  }

  // --------------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final theme = readerThemeById(app.settings.get<String>('readerTheme'));
    final dark = theme.bg.computeLuminance() < 0.4;
    final overlayStyle = dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: Scaffold(
        backgroundColor: theme.bg,
        body: SafeArea(
          child: _chapters == null ? _loadingOrError(theme, dark) : _reader(theme, dark),
        ),
      ),
    );
  }

  Widget _loadingOrError(ReaderTheme theme, bool dark) {
    final fg = theme.fg;
    return Stack(children: [
      Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: _error == null
              ? Column(mainAxisSize: MainAxisSize.min, children: [
                  CircularProgressIndicator(color: fg),
                  const SizedBox(height: 16),
                  Text('Preparing "${book.title}"…', style: TextStyle(color: fg), textAlign: TextAlign.center),
                ])
              : Column(mainAxisSize: MainAxisSize.min, children: [
                  Text('Could not open this book:\n$_error', style: TextStyle(color: fg), textAlign: TextAlign.center),
                  const SizedBox(height: 16),
                  Wrap(spacing: 8, alignment: WrapAlignment.center, children: [
                    TextButton(onPressed: () => Navigator.pop(context), child: const Text('Back')),
                    FilledButton(onPressed: () => DebugLog.copyToClipboard(), child: const Text('Copy debug log')),
                  ]),
                ]),
        ),
      ),
      Positioned(
        top: 0,
        left: 0,
        child: IconButton(
          tooltip: 'Back',
          icon: Icon(Icons.arrow_back, color: fg.withValues(alpha: 0.7)),
          onPressed: () => Navigator.pop(context),
        ),
      ),
    ]);
  }

  Widget _reader(ReaderTheme theme, bool dark) {
    return LayoutBuilder(builder: (context, box) {
      final viewport = Size(box.maxWidth, box.maxHeight);
      final spec = _spec(viewport);
      final l = _layout(_ch, spec);
      if (_restorePending) {
        _page = l.pageForChar(_pendingChar);
        _restorePending = false;
      }
      _page = _page.clamp(0, l.pages.length - 1);
      final page = l.pages[_page];
      final chapter = _chapters![_ch];
      final hPad = (viewport.width - spec.width) / 2;
      final dim = theme.fg.withValues(alpha: 0.55);

      final pageView = KeyedSubtree(
        key: ValueKey('$_ch:$_page:${spec.key}'),
        child: ColoredBox(
          color: theme.bg,
          child: Stack(children: [
            Positioned(
              left: hPad,
              right: hPad,
              top: 10,
              child: Text(chapter.title, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center,
                  style: TextStyle(color: dim, fontSize: 12)),
            ),
            Positioned(
              left: hPad,
              top: 34,
              width: spec.width,
              height: spec.height,
              child: CustomPaint(painter: _PagePainter(page, _highlight(), theme.fg.withValues(alpha: dark ? 0.28 : 0.2))),
            ),
            Positioned(
              left: hPad,
              right: hPad,
              bottom: 8,
              child: Row(children: [
                Text('${_page + 1} / ${l.pages.length}', style: TextStyle(color: dim, fontSize: 12)),
                const Spacer(),
                Text('${(_total * 100).toStringAsFixed(_total < 0.1 ? 1 : 0)}%', style: TextStyle(color: dim, fontSize: 12)),
              ]),
            ),
          ]),
        ),
      );

      return Stack(children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (d) {
              final x = d.localPosition.dx / viewport.width;
              if (_controls) {
                setState(() => _controls = false);
              } else if (x < 0.3) {
                _prev(spec);
              } else if (x > 0.7) {
                _next(spec);
              } else {
                final k = _readAlong ? _entryAt(page, d.localPosition - Offset(hPad, 34)) : null;
                if (k != null) {
                  setState(() => _follow = true);
                  app.player.seekAbsolute(_timing[k].startMs);
                } else {
                  setState(() => _controls = true);
                }
              }
            },
            onLongPress: () => setState(() => _controls = !_controls),
            onHorizontalDragEnd: (d) {
              final v = d.primaryVelocity ?? 0;
              if (v < -150) _next(spec);
              if (v > 150) _prev(spec);
            },
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 180),
              transitionBuilder: (child, anim) {
                final incoming = child.key == pageView.key;
                final begin = Offset((incoming ? 1.0 : -1.0) * _direction * 0.25, 0);
                return FadeTransition(
                  opacity: anim,
                  child: SlideTransition(position: Tween(begin: begin, end: Offset.zero).animate(anim), child: child),
                );
              },
              child: pageView,
            ),
          ),
        ),
        if (_readAlong && !_controls) Positioned(left: 0, right: 0, bottom: 3, child: Center(child: _followChip(theme))),
        if (_controls) ..._controlsOverlay(theme, dark, spec, l),
      ]);
    });
  }

  List<Widget> _controlsOverlay(ReaderTheme theme, bool dark, _Spec spec, _ChapterLayout l) {
    // Pitch Black keeps the bars at #000 so no OLED pixels light up around the page.
    final bar = theme.id == 'black' ? Colors.black : (dark ? const Color(0xF0202024) : const Color(0xF0F4F2F7));
    final fg = dark ? Colors.white : Colors.black87;
    return [
      Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: Material(
          color: bar,
          child: Row(children: [
            IconButton(icon: Icon(Icons.arrow_back, color: fg), tooltip: 'Back', onPressed: () => Navigator.pop(context)),
            Expanded(
              child: Text(book.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: fg, fontSize: 16)),
            ),
            if (app.audio.audiobookForBook(book.id) != null)
              IconButton(icon: Icon(Icons.headphones, color: fg), tooltip: 'Listen', onPressed: _listen),
            IconButton(icon: Icon(Icons.toc, color: fg), tooltip: 'Contents', onPressed: _showContents),
            IconButton(icon: Icon(Icons.text_fields, color: fg), tooltip: 'Text settings', onPressed: _showSettings),
            PopupMenuButton<String>(
              iconColor: fg,
              onSelected: (v) {
                switch (v) {
                  case 'layout':
                    _saveNow();
                    Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => PdfReaderScreen(book: book)));
                  case 'log':
                    openDebugLog(context);
                }
              },
              itemBuilder: (_) => [
                if (book.isPdf) const PopupMenuItem(value: 'layout', child: Text('Open original PDF layout')),
                const PopupMenuItem(value: 'log', child: Text('Debug log')),
              ],
            ),
          ]),
        ),
      ),
      Positioned(
        left: 0,
        right: 0,
        bottom: 0,
        child: Material(
          color: bar,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(_chapters![_ch].title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: fg, fontSize: 13)),
              Row(children: [
                IconButton(
                  icon: Icon(Icons.skip_previous, color: fg),
                  tooltip: 'Previous chapter',
                  onPressed: _ch > 0 ? () => _jumpToChapter(_ch - 1) : null,
                ),
                Expanded(
                  child: Slider(
                    value: _total,
                    onChanged: (v) => _jumpToFraction(v),
                  ),
                ),
                IconButton(
                  icon: Icon(Icons.skip_next, color: fg),
                  tooltip: 'Next chapter',
                  onPressed: _ch < _chapters!.length - 1 ? () => _jumpToChapter(_ch + 1) : null,
                ),
              ]),
            ]),
          ),
        ),
      ),
    ];
  }

  void _showContents() {
    final chapters = _chapters!;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.7,
        builder: (ctx, scroll) => ListView.builder(
          controller: scroll,
          itemCount: chapters.length,
          itemBuilder: (ctx, i) => ListTile(
            title: Text(chapters[i].title, maxLines: 2, overflow: TextOverflow.ellipsis),
            selected: i == _ch,
            onTap: () {
              Navigator.pop(ctx);
              setState(() => _controls = false);
              _jumpToChapter(i);
            },
          ),
        ),
      ),
    );
  }

  void _showSettings() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (_) => ReaderSettingsSheet(
        onChanged: () async {
          await _loadUserFont();
          if (mounted) setState(() {});
        },
      ),
    );
  }
}

class _PagePainter extends CustomPainter {
  _PagePainter(this.page, this.hl, this.hlColor);
  final _Page page;
  final (int, int)? hl; // spoken sentence, as chapter char offsets
  final Color hlColor;

  @override
  void paint(Canvas canvas, Size size) {
    for (final s in page.slices) {
      canvas.save();
      // Exactly the slice's lines (a few px sideways for italics overhang).
      canvas.clipRect(Rect.fromLTWH(-4, s.dy, s.width + 8, s.to - s.from));
      final h = hl;
      if (h != null) {
        final n = s.tp.plainText.length;
        final a = (h.$1 - s.paraStart).clamp(0, n), b = (h.$2 - s.paraStart).clamp(0, n);
        if (b > a) {
          final paint = Paint()..color = hlColor;
          for (final box in s.tp.getBoxesForSelection(TextSelection(baseOffset: a, extentOffset: b))) {
            canvas.drawRRect(RRect.fromRectAndRadius(box.toRect().translate(s.dx, s.dy - s.from).inflate(1), const Radius.circular(3)), paint);
          }
        }
      }
      s.tp.paint(canvas, Offset(s.dx, s.dy - s.from));
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_PagePainter old) => old.page != page || old.hl != hl || old.hlColor != hlColor;
}
