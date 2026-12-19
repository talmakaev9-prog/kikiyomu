import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../audio/player_screen.dart';
import '../core/debug_log.dart';
import '../core/models.dart';
import '../core/native.dart';
import '../dict/lookup_sheet.dart';
import 'native_reader_screen.dart';
import 'pdf_reader_screen.dart';
import 'reader_style.dart';

class ReaderScreen extends StatelessWidget {
  const ReaderScreen({super.key, required this.book, this.initialCfi, this.initialHref});
  final Book book;

  /// Open at this spot instead of the saved position (e.g. from a saved word).
  final String? initialCfi;

  /// Open at this chapter (a contents entry's file path, optionally with
  /// #fragment) instead of the saved position.
  final String? initialHref;

  @override
  Widget build(BuildContext context) {
    // Native reader (default): Flutter lays out and paints the text itself.
    // The web reader (full EPUB styling, images, highlights, dictionary) is
    // used when chosen in Settings, or to open a specific saved spot (CFI).
    //
    // PDFs always open in the page-layout reader. They used to fall through to
    // the native text reader (the default engine), which extracted the text of
    // every page before showing anything: minutes on a large PDF, and a
    // "No readable text" failure on scanned ones. Text reflow is still offered
    // from the PDF reader's error panel.
    if (book.isPdf) return PdfReaderScreen(book: book);
    // Linux has no webview: always the native reader, which explains formats it cannot open.
    if (Platform.isLinux || AppServices.I.settings.get<String>('readerEngine') == 'native' && initialCfi == null) {
      return NativeReaderScreen(book: book, initialHref: initialHref);
    }
    return EbookReader(book: book, initialCfi: initialCfi, initialHref: initialHref);
  }
}

class TocEntry {
  TocEntry(this.label, this.href, this.depth, this.index);
  final String label;
  final String href;
  final int depth;
  final int? index;
}

class EbookReader extends StatefulWidget {
  const EbookReader({super.key, required this.book, this.initialCfi, this.initialHref});
  final String? initialHref;
  final Book book;
  final String? initialCfi;

  @override
  State<EbookReader> createState() => _EbookReaderState();
}

class _EbookReaderState extends State<EbookReader> with WidgetsBindingObserver {
  AppServices get app => AppServices.I;
  Book get book => widget.book;

  InAppWebViewController? _web;
  bool _controls = false;
  bool _opened = false;
  String? _error;
  List<TocEntry> _toc = [];
  String _bookLang = '';

  // Current position
  String? _cfi;
  double _fraction = 0;
  int _sectionIndex = 0;
  String? _sectionHref;
  String? _tocLabel;
  String _pageText = '';
  int? _page;
  int? _pages;
  double? _dragFraction;

  Map<String, dynamic>? _selection;
  Timer? _saveTimer;
  Timer? _openTimeout;
  int _openAttempts = 0;
  bool _opening = false;
  Timer? _pageTimeout;

  /// How the WebView reaches the screen (Settings → Reading → Reader display):
  /// 'hybrid'   Android draws the WebView itself (hybrid composition)
  /// 'texture'  the WebView is copied into a Flutter texture
  /// 'snapshot' compatibility: the WebView draws itself into a picture that
  ///            Flutter shows; taps and swipes are handled by Flutter. Works on
  ///            GPUs where both of the others stay blank (e.g. Mali-G615).
  late final String _mode = app.settings.get<String>('readerDisplayMode');
  bool get _snapshotMode => _mode == 'snapshot';
  ui.Image? _shot;
  Timer? _shotTimer;
  bool _shooting = false;
  bool _shotAgain = false;
  List<Annotation> _annotations = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _bookLang = book.language;
    _logFile();
    // If the page never even finishes loading, say so instead of staying blank.
    _pageTimeout = Timer(const Duration(seconds: 20), () {
      if (mounted && !_opened && !_opening && _error == null) {
        DebugLog.error('reader', 'Reader page did not finish loading in 20 s', null);
        setState(() => _error = 'The reader page did not load.');
      }
    });
    _annotations = app.library.annotations(book.id);
    app.library.markOpened(book.id);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  void _log(String m) => DebugLog.info('reader', m);

  /// Diagnostic: ask the WebView to draw itself into a bitmap. If that picture
  /// has the book in it but the screen is blank, the problem is in how Flutter
  /// puts the WebView on screen, not in the reader.
  Future<void> _logSnapshot() async {
    if (!mounted || _web == null) return;
    try {
      final png = await _web!.takeScreenshot();
      if (png == null) {
        _log('WebView snapshot: none returned');
        return;
      }
      final codec = await ui.instantiateImageCodec(png, targetWidth: 60);
      final frame = await codec.getNextFrame();
      final img = frame.image;
      final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return;
      var sum = 0.0, sumSq = 0.0;
      final n = data.lengthInBytes ~/ 4;
      for (var i = 0; i < n; i++) {
        final r = data.getUint8(i * 4), g = data.getUint8(i * 4 + 1), b = data.getUint8(i * 4 + 2);
        final l = (r * 0.299 + g * 0.587 + b * 0.114);
        sum += l;
        sumSq += l * l;
      }
      final mean = sum / n;
      final spread = (sumSq / n - mean * mean).abs();
      _log('WebView snapshot ${img.width}x${img.height}: mean brightness ${mean.toStringAsFixed(0)}/255, '
          'variation ${spread.toStringAsFixed(0)} (${spread > 30 ? 'has text/content' : 'flat, nothing drawn'})');
      img.dispose();
    } catch (e) {
      _log('WebView snapshot failed: $e');
    }
  }

  void _logFile() {
    final path = app.library.absPath(book);
    try {
      final f = File(path);
      final ok = f.existsSync();
      _log('Opening "${book.title}" (${book.format}) from $path: ${ok ? '${f.lengthSync()} bytes' : 'FILE NOT FOUND'}');
    } catch (e) {
      _log('Opening "${book.title}": cannot check file $path: $e');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _openTimeout?.cancel();
    _pageTimeout?.cancel();
    _shotTimer?.cancel();
    _shot?.dispose();
    _saveNow();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    Native.setBrightness(-1);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _saveNow();
  }

  // --------------------------------------------------------------- progress

  Locator _locator({String? textOverride}) => Locator(
        bookId: book.id,
        format: book.format,
        chapterIndex: _sectionIndex,
        chapterHref: _sectionHref,
        chapterTitle: _tocLabel,
        totalProgression: _fraction,
        cfi: _cfi,
        textHighlight: (textOverride ?? _pageText).substring(0, (textOverride ?? _pageText).length.clamp(0, 40)),
        textAfter: _pageText.length > 40 ? _pageText.substring(40, _pageText.length.clamp(40, 80)) : '',
      );

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 2), _saveNow);
  }

  void _saveNow() {
    _saveTimer?.cancel();
    if (_cfi == null) return;
    app.library.saveProgress(_locator());
  }

  // ------------------------------------------------------------------- JS

  Future<void> _js(String code) async {
    try {
      await _web?.evaluateJavascript(source: code);
    } catch (_) {}
  }

  List<Map<String, dynamic>> _annotationJson() => [
        for (final a in _annotations)
          if (a.kind != 'bookmark' && a.locator.cfi != null)
            {'value': a.locator.cfi, 'color': a.color ?? 'rgba(255,214,0,0.45)', 'kind': a.kind == 'note' ? 'highlight' : a.kind},
      ];

  /// The page loaded: hand it the book. If reader.js did not load (or the
  /// WebView stalls) show an error with Retry instead of a blank white page.
  Future<void> _openBook() async {
    if (_opened || _opening) return;
    _opening = true;
    _openAttempts++;
    final attempt = _openAttempts;
    String? kind;
    try {
      kind = (await _web?.evaluateJavascript(source: 'typeof window.bhOpen'))?.toString();
    } catch (_) {}
    _log('Reader page loaded; bhOpen is $kind');
    if (kind != 'function') {
      _opening = false;
      if (mounted) setState(() => _error = 'The reader page did not load (reader.js missing or failed).');
      return;
    }
    _openTimeout?.cancel();
    _openTimeout = Timer(const Duration(seconds: 45), () {
      if (mounted && !_opened && _error == null && attempt == _openAttempts) {
        _log('ERROR timed out waiting for the book to open');
        setState(() => _error = 'The book is taking too long to open.');
      }
    });
    final path = app.library.absPath(book);
    final last = app.library.progress(book.id);
    final cfg = {
      'url': app.server.fileUrl(path),
      'name': p.basename(path),
      'lastCfi': widget.initialCfi ?? last?.cfi,
      'lang': book.language,
      'style': _style(),
      'annotations': _annotationJson(),
    };
    _log('Display mode: $_mode');
    await _js('window.bhOpen(${jsonEncode(cfg)})');
  }

  void _onTapZone(String zone) {
    if (_selection != null) {
      _clearSelection();
      return;
    }
    if (zone == 'center' || _controls) {
      setState(() => _controls = !_controls);
    } else if (zone == 'left') {
      _js('window.bhLeft()');
    } else {
      _js('window.bhRight()');
    }
  }

  Map<String, dynamic> _style() {
    final style = readerStyleJson(app);
    // Page-turn animation would be caught half-way in compatibility mode.
    if (_snapshotMode) style['animated'] = false;
    return style;
  }

  void _applyStyle() {
    final style = _style();
    style['forceVertical'] = style['verticalJa'] == true && _bookLang.startsWith('ja');
    _js('window.bhSetStyle(${jsonEncode(style)})');
    setState(() {});
    _requestShot();
  }

  // ------------------------------------------------- compatibility display

  /// Refresh the picture of the page shortly after anything changed (twice:
  /// once quickly, once after images and fonts have settled).
  void _requestShot() {
    if (!_snapshotMode) return;
    _shotTimer?.cancel();
    _shotTimer = Timer(const Duration(milliseconds: 90), () {
      _takeShot();
      _shotTimer = Timer(const Duration(milliseconds: 700), _takeShot);
    });
  }

  Future<void> _takeShot() async {
    if (!mounted || _web == null) return;
    if (_shooting) {
      _shotAgain = true;
      return;
    }
    _shooting = true;
    try {
      final bytes = await _web!.takeScreenshot(
        screenshotConfiguration: ScreenshotConfiguration(compressFormat: CompressFormat.JPEG, quality: 92),
      );
      if (bytes != null && mounted) {
        final codec = await ui.instantiateImageCodec(bytes);
        final img = (await codec.getNextFrame()).image;
        if (mounted) {
          final old = _shot;
          setState(() => _shot = img);
          old?.dispose();
        } else {
          img.dispose();
        }
      }
    } catch (e) {
      _log('Page picture failed: $e');
    } finally {
      _shooting = false;
      if (_shotAgain) {
        _shotAgain = false;
        _takeShot();
      }
    }
  }

  Widget _snapshotLayer(Color bg) {
    return Positioned.fill(
      child: SafeArea(
        child: LayoutBuilder(
          builder: (context, box) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (d) {
              final x = d.localPosition.dx / box.maxWidth;
              _onTapZone(x < 0.3 ? 'left' : x > 0.7 ? 'right' : 'center');
            },
            onHorizontalDragEnd: (d) {
              final v = d.primaryVelocity ?? 0;
              if (v.abs() < 150) return;
              _js(v < 0 ? 'window.bhRight()' : 'window.bhLeft()');
            },
            onVerticalDragEnd: (d) {
              final v = d.primaryVelocity ?? 0;
              if (v.abs() < 150) return;
              _js(v < 0 ? 'window.bhNext()' : 'window.bhPrev()');
            },
            child: ColoredBox(
              color: bg,
              child: _shot == null ? const SizedBox.expand() : RawImage(image: _shot, fit: BoxFit.fill),
            ),
          ),
        ),
      ),
    );
  }

  void _registerHandlers(InAppWebViewController c) {
    c.addJavaScriptHandler(handlerName: 'opened', callback: (List<dynamic> args) {
      final m = Map<String, dynamic>.from(args.first as Map);
      final toc = <TocEntry>[];
      for (final t in (m['toc'] as List? ?? const [])) {
        final e = Map<String, dynamic>.from(t as Map);
        toc.add(TocEntry(e['label'] as String? ?? '', e['href'] as String? ?? '', (e['depth'] as num?)?.toInt() ?? 0,
            (e['index'] as num?)?.toInt()));
      }
      final lang = (m['language'] as String?) ?? '';
      _log('Book opened: ${m['sections']} sections, ${toc.length} TOC entries, language "$lang"');
      final href = widget.initialHref;
      if (href != null && widget.initialCfi == null) {
        _log('Jumping to chapter $href');
        _js('window.bhGoTo(${jsonEncode(href)})');
      }
      Timer(const Duration(seconds: 3), _logSnapshot);
      _openTimeout?.cancel();
      setState(() {
        _opened = true;
        _error = null;
        _toc = toc;
        if (lang.isNotEmpty && _bookLang.isEmpty) _bookLang = lang.split('-').first.toLowerCase();
      });
      return null;
    });
    c.addJavaScriptHandler(handlerName: 'relocate', callback: (List<dynamic> args) {
      final m = Map<String, dynamic>.from(args.first as Map);
      final prevIndex = _sectionIndex;
      if (_cfi == null) _log('First page shown (section ${m['index']}, page ${m['page']}/${m['pages']})');
      _requestShot();
      setState(() {
        _cfi = m['cfi'] as String?;
        _fraction = (m['fraction'] as num?)?.toDouble() ?? 0;
        _sectionIndex = (m['index'] as num?)?.toInt() ?? 0;
        _sectionHref = m['sectionHref'] as String?;
        _tocLabel = m['tocLabel'] as String?;
        _pageText = m['text'] as String? ?? '';
        _page = (m['page'] as num?)?.toInt();
        _pages = (m['pages'] as num?)?.toInt();
      });
      if (app.settings.get<bool>('pageTurnHaptics')) HapticFeedback.selectionClick();
      if (prevIndex != _sectionIndex) HapticFeedback.lightImpact();
      _scheduleSave();
      return null;
    });
    c.addJavaScriptHandler(handlerName: 'tap', callback: (List<dynamic> args) {
      final m = Map<String, dynamic>.from(args.first as Map);
      final zone = m['zone'] as String;
      _onTapZone(zone);
      return null;
    });
    c.addJavaScriptHandler(handlerName: 'selection', callback: (List<dynamic> args) {
      setState(() => _selection = Map<String, dynamic>.from(args.first as Map));
      return null;
    });
    c.addJavaScriptHandler(handlerName: 'selectionCleared', callback: (List<dynamic> args) {
      if (_selection != null) setState(() => _selection = null);
      return null;
    });
    c.addJavaScriptHandler(handlerName: 'annotationTapped', callback: (List<dynamic> args) {
      final value = args.first as String?;
      final a = _annotations.where((x) => x.locator.cfi == value).firstOrNull;
      if (a != null) _showAnnotation(a);
      return null;
    });
    c.addJavaScriptHandler(handlerName: 'externalLink', callback: (List<dynamic> args) {
      final url = args.first as String?;
      if (url != null) Native.openUrl(url);
      return null;
    });
    c.addJavaScriptHandler(handlerName: 'error', callback: (List<dynamic> args) {
      DebugLog.error('reader', 'reader.js: ${args.first}', null);
      _openTimeout?.cancel();
      setState(() => _error = args.first?.toString());
      return null;
    });
  }

  /// Reader page URL with the theme background, so the page is the right
  /// colour from the first frame (no white flash in dark themes).
  String _readerPageUrl(Color bg) {
    final hex = (bg.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0');
    return '${app.server.readerUrl()}?bg=$hex';
  }

  /// Reload the reader page from scratch (after an error or a WebView crash).
  Future<void> _retry() async {
    _openTimeout?.cancel();
    setState(() {
      _error = null;
      _opened = false;
      _opening = false;
      _selection = null;
    });
    try {
      final bg = readerThemeById(app.settings.get<String>('readerTheme')).bg;
      await _web?.loadUrl(urlRequest: URLRequest(url: WebUri(_readerPageUrl(bg))));
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  void _clearSelection() {
    _js('window.bhClearSelection()');
    setState(() => _selection = null);
  }

  // ------------------------------------------------------------ annotations

  bool get _isBookmarked => _annotations.any((a) => a.kind == 'bookmark' && a.locator.cfi == _cfi);

  void _toggleBookmark() {
    HapticFeedback.mediumImpact();
    final existing = _annotations.where((a) => a.kind == 'bookmark' && a.locator.cfi == _cfi).toList();
    if (existing.isNotEmpty) {
      for (final a in existing) {
        app.library.deleteAnnotation(a.id);
      }
    } else if (_cfi != null) {
      app.library.addAnnotation(book.id, 'bookmark', _locator(), text: _pageText.substring(0, _pageText.length.clamp(0, 120)));
    }
    setState(() => _annotations = app.library.annotations(book.id));
  }

  Future<void> _highlight(String color, {bool withNote = false}) async {
    final sel = _selection;
    if (sel == null || sel['cfi'] == null) return;
    String? note;
    if (withNote) {
      note = await _editNote(context, '');
      if (note == null) return;
    }
    final loc = Locator(
      bookId: book.id,
      format: book.format,
      chapterIndex: (sel['index'] as num?)?.toInt() ?? _sectionIndex,
      chapterHref: _sectionHref,
      chapterTitle: _tocLabel,
      totalProgression: _fraction,
      cfi: sel['cfi'] as String,
      textBefore: sel['before'] as String? ?? '',
      textHighlight: sel['text'] as String? ?? '',
      textAfter: (sel['following'] as String? ?? ''),
    );
    final a = app.library.addAnnotation(book.id, withNote ? 'note' : 'highlight', loc,
        color: color, text: sel['text'] as String?, note: note);
    await _js('window.bhAddAnnotation(${jsonEncode({'value': a.locator.cfi, 'color': color})})');
    _clearSelection();
    setState(() => _annotations = app.library.annotations(book.id));
  }

  Future<String?> _editNote(BuildContext context, String initial) {
    final ctrl = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Note'),
        content: TextField(controller: ctrl, autofocus: true, maxLines: 6, minLines: 3),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Save')),
        ],
      ),
    );
  }

  void _showAnnotation(Annotation a) {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (a.text != null) Text('“${a.text}”', style: Theme.of(ctx).textTheme.bodyLarge),
              if (a.note != null && a.note!.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(a.note!, style: Theme.of(ctx).textTheme.bodyMedium),
              ],
              const SizedBox(height: 12),
              Row(children: [
                TextButton.icon(
                  icon: const Icon(Icons.edit_note),
                  label: const Text('Edit note'),
                  onPressed: () async {
                    Navigator.pop(ctx);
                    final n = await _editNote(context, a.note ?? '');
                    if (n != null) {
                      app.library.updateAnnotationNote(a.id, n);
                      setState(() => _annotations = app.library.annotations(book.id));
                    }
                  },
                ),
                const Spacer(),
                TextButton.icon(
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Delete'),
                  onPressed: () {
                    Navigator.pop(ctx);
                    app.library.deleteAnnotation(a.id);
                    _js('window.bhRemoveAnnotation(${jsonEncode(a.locator.cfi)})');
                    setState(() => _annotations = app.library.annotations(book.id));
                  },
                ),
              ]),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _lookup() async {
    final sel = _selection;
    if (sel == null) return;
    final loc = _locator(textOverride: sel['text'] as String?);
    _clearSelection();
    await showLookupSheet(
      context,
      selected: sel['text'] as String? ?? '',
      following: sel['following'] as String? ?? '',
      sentence: sel['sentence'] as String? ?? '',
      lang: _bookLang.isEmpty ? 'en' : _bookLang,
      bookId: book.id,
      locator: loc,
    );
  }

  // ------------------------------------------------------------------- UI

  void _openToc() {
    final bookmarks = _annotations.where((a) => a.kind == 'bookmark').toList();
    final marks = _annotations.where((a) => a.kind != 'bookmark').toList();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => DefaultTabController(
        length: 3,
        child: SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.8,
          child: Column(children: [
            const TabBar(tabs: [Tab(text: 'Contents'), Tab(text: 'Bookmarks'), Tab(text: 'Highlights')]),
            Expanded(
              child: TabBarView(children: [
                _toc.isEmpty
                    ? const Center(child: Text('This book has no table of contents.'))
                    : ListView.builder(
                        itemCount: _toc.length,
                        itemBuilder: (c, i) {
                          final t = _toc[i];
                          final current = t.index != null && t.index == _sectionIndex;
                          return ListTile(
                            dense: t.depth > 0,
                            contentPadding: EdgeInsets.only(left: 16.0 + t.depth * 16, right: 16),
                            title: Text(t.label,
                                style: current ? TextStyle(color: Theme.of(c).colorScheme.primary, fontWeight: FontWeight.w600) : null),
                            onTap: () {
                              Navigator.pop(ctx);
                              _js('window.bhGoTo(${jsonEncode(t.href)})');
                            },
                          );
                        },
                      ),
                bookmarks.isEmpty
                    ? const Center(child: Text('No bookmarks yet. Tap the bookmark icon to add one.'))
                    : ListView(children: [
                        for (final b in bookmarks)
                          ListTile(
                            leading: const Icon(Icons.bookmark),
                            title: Text(b.locator.chapterTitle ?? 'Bookmark'),
                            subtitle: Text(b.text ?? '', maxLines: 2, overflow: TextOverflow.ellipsis),
                            trailing: Text('${(b.locator.totalProgression * 100).round()}%'),
                            onTap: () {
                              Navigator.pop(ctx);
                              _js('window.bhGoTo(${jsonEncode(b.locator.cfi)})');
                            },
                          ),
                      ]),
                marks.isEmpty
                    ? const Center(child: Text('Select text to highlight it or add a note.'))
                    : ListView(children: [
                        for (final h in marks)
                          ListTile(
                            leading: Icon(h.kind == 'note' ? Icons.sticky_note_2_outlined : Icons.format_color_fill,
                                color: _parseColor(h.color)),
                            title: Text(h.text ?? '', maxLines: 3, overflow: TextOverflow.ellipsis),
                            subtitle: h.note == null || h.note!.isEmpty ? null : Text(h.note!),
                            onTap: () {
                              Navigator.pop(ctx);
                              _js('window.bhGoTo(${jsonEncode(h.locator.cfi)})');
                            },
                          ),
                      ]),
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  Color? _parseColor(String? c) {
    if (c == null) return null;
    final m = RegExp(r'rgba?\((\d+),\s*(\d+),\s*(\d+)').firstMatch(c);
    if (m != null) return Color.fromARGB(255, int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!));
    if (c.startsWith('#') && c.length == 7) return Color(int.parse('FF${c.substring(1)}', radix: 16));
    return null;
  }

  void _openStyle() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => ReaderSettingsSheet(onChanged: _applyStyle),
    );
  }

  Future<void> _listen() async {
    final ab = app.audio.audiobookForBook(book.id);
    if (ab == null) return;
    int? startMs;
    if (ab.generated) {
      startMs = await app.audio.audioPositionForText(ab, _sectionHref, _pageText);
    }
    if (!mounted) return;
    await app.player.openAudiobook(ab, startAtMs: startMs);
    if (!mounted) return;
    openPlayer(context);
  }

  @override
  Widget build(BuildContext context) {
    final theme = readerThemeById(app.settings.get<String>('readerTheme'));
    final dark = theme.bg.computeLuminance() < 0.3;
    final hasAudio = app.audio.audiobookForBook(book.id) != null;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: PopScope(
        canPop: _selection == null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _selection != null) _clearSelection();
        },
        child: Scaffold(
          backgroundColor: theme.bg,
          body: Stack(
            children: [
              Positioned.fill(
                child: SafeArea(
                  child: InAppWebView(
                    initialUrlRequest: URLRequest(url: WebUri(_readerPageUrl(theme.bg))),
                    initialSettings: InAppWebViewSettings(
                      // Opaque: the page paints the theme colour itself (?bg=).
                      transparentBackground: false,
                      supportZoom: false,
                      builtInZoomControls: false,
                      disableContextMenu: true,
                      verticalScrollBarEnabled: false,
                      horizontalScrollBarEnabled: false,
                      mediaPlaybackRequiresUserGesture: true,
                      useHybridComposition: _mode == 'hybrid',
                      allowFileAccess: false,
                      javaScriptEnabled: true,
                      useShouldOverrideUrlLoading: false,
                    ),
                    onWebViewCreated: (c) {
                      _web = c;
                      _registerHandlers(c);
                    },
                    onLoadStop: (c, url) {
                      if (!_opened) _openBook();
                    },
                    onReceivedError: (c, request, error) {
                      DebugLog.error('reader', 'WebView load error ${error.type}: ${error.description} (${request.url})', null);
                      if (request.isForMainFrame != false && !_opened) {
                        setState(() => _error = 'Could not load the reader: ${error.description}');
                      }
                    },
                    onReceivedHttpError: (c, request, response) {
                      if (request.url.path.endsWith('favicon.ico')) return;
                      DebugLog.error('reader', 'WebView HTTP ${response.statusCode} for ${request.url}', null);
                      if (request.isForMainFrame != false && !_opened) {
                        setState(() => _error = 'Could not load the reader (HTTP ${response.statusCode}).');
                      }
                    },
                    // The WebView's renderer was killed (usually out of memory on a
                    // big book). Without this the page just stays white.
                    onRenderProcessGone: (c, detail) {
                      DebugLog.error('reader', 'WebView renderer gone (crashed: ${detail.didCrash})', null);
                      _openTimeout?.cancel();
                      setState(() {
                        _opened = false;
                        _opening = false;
                        _error = detail.didCrash
                            ? 'The reader crashed while showing this book.'
                            : 'Android closed the reader to free memory.';
                      });
                    },
                    onConsoleMessage: (c, msg) => DebugLog.info('reader-js', '${msg.messageLevel}: ${msg.message}'),
                    onLoadStart: (c, url) => _log('WebView loading $url'),
                  ),
                ),
              ),
              if (_snapshotMode) _snapshotLayer(theme.bg),
              if (!_opened && _error == null)
                const Center(child: CircularProgressIndicator()),
              if (_error != null)
                Center(
                  child: Card(
                    margin: const EdgeInsets.all(24),
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Text('Could not open this book:\n$_error', textAlign: TextAlign.center),
                        const SizedBox(height: 16),
                        Wrap(alignment: WrapAlignment.center, spacing: 8, children: [
                          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Back')),
                          TextButton(onPressed: () => DebugLog.copyToClipboard(), child: const Text('Copy debug log')),
                          FilledButton(onPressed: _retry, child: const Text('Retry')),
                        ]),
                      ]),
                    ),
                  ),
                ),
              // Until the book is open the page cannot report taps, so the
              // normal controls cannot be reached: always offer a way back.
              if (!_opened && !_controls)
                Positioned(
                  top: 0,
                  left: 0,
                  child: SafeArea(
                    child: IconButton(
                      tooltip: 'Back',
                      icon: Icon(Icons.arrow_back, color: dark ? Colors.white70 : Colors.black54),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ),
                ),
              if (_selection != null) _selectionBar(context),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 220),
                child: _controls ? _controlsOverlay(context, hasAudio) : const SizedBox.shrink(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _selectionBar(BuildContext context) {
    final sel = _selection!;
    final rect = Map<String, dynamic>.from(sel['rect'] as Map);
    final top = (rect['top'] as num).toDouble();
    final bottom = (rect['bottom'] as num).toDouble();
    final pad = MediaQuery.of(context).padding.top;
    final above = top > 90;
    final y = above ? top + pad - 60 : bottom + pad + 12;
    const colors = ['rgba(255,214,0,0.45)', 'rgba(110,200,120,0.45)', 'rgba(100,170,255,0.45)', 'rgba(255,120,160,0.45)'];
    return Positioned(
      left: 12,
      right: 12,
      top: y.clamp(8.0, MediaQuery.of(context).size.height - 70).toDouble(),
      child: Material(
        elevation: 6,
        borderRadius: BorderRadius.circular(16),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(children: [
            TextButton.icon(onPressed: _lookup, icon: const Icon(Icons.search), label: const Text('Look up')),
            for (final c in colors)
              IconButton(
                tooltip: 'Highlight',
                onPressed: () => _highlight(c),
                icon: Icon(Icons.circle, color: _parseColor(c)),
              ),
            IconButton(
              tooltip: 'Add note',
              onPressed: () => _highlight(colors.first, withNote: true),
              icon: const Icon(Icons.sticky_note_2_outlined),
            ),
            IconButton(
              tooltip: 'Copy',
              onPressed: () {
                Clipboard.setData(ClipboardData(text: sel['text'] as String? ?? ''));
                _clearSelection();
              },
              icon: const Icon(Icons.copy),
            ),
            IconButton(
              tooltip: 'Other apps',
              onPressed: () {
                Native.processText(sel['text'] as String? ?? '');
                _clearSelection();
              },
              icon: const Icon(Icons.open_in_new),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _controlsOverlay(BuildContext context, bool hasAudio) {
    final scheme = Theme.of(context).colorScheme;
    final ticks = <double>[];
    final secCount = _toc.where((t) => t.index != null).map((t) => t.index!).toSet();
    final maxIndex = secCount.isEmpty ? 0 : secCount.reduce((a, b) => a > b ? a : b);
    if (maxIndex > 0) {
      for (final i in secCount) {
        ticks.add(i / (maxIndex + 1));
      }
    }
    final shown = _dragFraction ?? _fraction;
    return Stack(
      key: const ValueKey('controls'),
      children: [
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: Material(
            color: scheme.surface.withValues(alpha: 0.96),
            elevation: 2,
            child: SafeArea(
              bottom: false,
              child: Row(children: [
                IconButton(tooltip: 'Back', icon: const Icon(Icons.arrow_back), onPressed: () => Navigator.pop(context)),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(book.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.titleMedium),
                      if (_tocLabel != null)
                        Text(_tocLabel!, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall),
                    ],
                  ),
                ),
                if (hasAudio) IconButton(tooltip: 'Listen from here', icon: const Icon(Icons.headphones), onPressed: _listen),
                IconButton(
                  tooltip: _isBookmarked ? 'Remove bookmark' : 'Add bookmark',
                  icon: Icon(_isBookmarked ? Icons.bookmark : Icons.bookmark_border),
                  onPressed: _toggleBookmark,
                ),
                IconButton(tooltip: 'Contents', icon: const Icon(Icons.toc), onPressed: _openToc),
                IconButton(tooltip: 'Text and theme', icon: const Icon(Icons.text_fields), onPressed: _openStyle),
              ]),
            ),
          ),
        ),
        Positioned(
          bottom: 0,
          left: 0,
          right: 0,
          child: Material(
            color: scheme.surface.withValues(alpha: 0.96),
            elevation: 2,
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  SizedBox(
                    height: 36,
                    child: Stack(alignment: Alignment.center, children: [
                      Positioned.fill(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: LayoutBuilder(
                            builder: (c, cons) => Stack(children: [
                              for (final t in ticks)
                                Positioned(
                                  left: cons.maxWidth * t,
                                  top: 22,
                                  child: Container(width: 2, height: 6, color: scheme.outline),
                                ),
                            ]),
                          ),
                        ),
                      ),
                      Slider(
                        value: shown.clamp(0.0, 1.0).toDouble(),
                        onChanged: (v) => setState(() => _dragFraction = v),
                        onChangeEnd: (v) {
                          setState(() => _dragFraction = null);
                          _js('window.bhGoToFraction($v)');
                        },
                        semanticFormatterCallback: (v) => '${(v * 100).round()} percent',
                      ),
                    ]),
                  ),
                  Row(children: [
                    IconButton(tooltip: 'Previous page', icon: const Icon(Icons.chevron_left), onPressed: () => _js('window.bhPrev()')),
                    Expanded(
                      child: Text(
                        '${(shown * 100).toStringAsFixed(1)}%'
                        '${_page != null && _pages != null && _pages! > 0 ? ' · ${_page! + 1} / $_pages' : ''}',
                        textAlign: TextAlign.center,
                      ),
                    ),
                    IconButton(tooltip: 'Next page', icon: const Icon(Icons.chevron_right), onPressed: () => _js('window.bhNext()')),
                  ]),
                ]),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
