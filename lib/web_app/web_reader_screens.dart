import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:web/web.dart' as web;

import '../epub/epub.dart' show TextChapter, TextPara;
import '../reader/pdf/pdf_reader_host.dart';
import '../reader/pdf/pdf_reader_view.dart';
import '../reader/reader_themes.dart';
import 'web_audiobook.dart';
import 'web_files.dart';
import 'web_store.dart';

/// Opens [book] in the right reader.
Route<void> readerRoute(WebStore store, WebBook book) => MaterialPageRoute(
      builder: (_) => book.isPdf ? WebPdfScreen(store: store, book: book) : WebEbookScreen(store: store, book: book),
    );

Future<Uint8List?> _loadBytes(WebStore store, WebBook book) async {
  book.openedAt = DateTime.now().millisecondsSinceEpoch;
  store.touch(book);
  return store.bytes(book.id);
}

class _Missing extends StatelessWidget {
  const _Missing();
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(),
        body: const Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'This book is no longer in this browser\'s storage. The browser may have cleared site data. '
              'Reload the page to fetch it again.',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
}

// ------------------------------------------------------------------ PDF

class WebPdfScreen extends StatefulWidget {
  const WebPdfScreen({super.key, required this.store, required this.book});
  final WebStore store;
  final WebBook book;

  @override
  State<WebPdfScreen> createState() => _WebPdfScreenState();
}

class _WebPdfScreenState extends State<WebPdfScreen> {
  late final Future<Uint8List?> _bytes = _loadBytes(widget.store, widget.book);

  @override
  Widget build(BuildContext context) {
    final theme = readerThemeById(widget.store.setting('readerTheme', 'black'));
    return Scaffold(
      backgroundColor: theme.bg,
      body: FutureBuilder<Uint8List?>(
        future: _bytes,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.done) return const Center(child: CircularProgressIndicator());
          final data = snap.data;
          if (data == null) return const _Missing();
          return PdfReaderView(host: _WebPdfHost(widget.store, widget.book, data, () => setState(() {})));
        },
      ),
    );
  }
}

class _WebPdfHost extends PdfReaderHost {
  _WebPdfHost(this.store, this.book, this.data, this.onChanged) : source = PdfBytesSource(data, book.fileName);
  final WebStore store;
  final WebBook book;
  final Uint8List data;
  final VoidCallback onChanged;

  @override
  List<Widget> extraActions(BuildContext context) => [
        IconButton(
          tooltip: 'Make an audiobook from this page',
          icon: const Icon(Icons.graphic_eq),
          onPressed: () => Navigator.of(context).push(audiobookRoute(AudiobookSource(
                title: book.title,
                author: book.author,
                startLabel: 'Page ${book.page}',
                load: _pdfText,
              ))),
        ),
      ];

  /// Text from the page on screen onwards, one "chapter" per page.
  Future<List<TextChapter>> _pdfText(int maxChars) async {
    final doc = await PdfDocument.openData(data);
    try {
      final out = <TextChapter>[];
      var used = 0;
      for (var i = (book.page - 1).clamp(0, doc.pages.length - 1); i < doc.pages.length && used < maxChars; i++) {
        final text = await doc.pages[i].loadStructuredText(ensureLoaded: true);
        final paras = takeParagraphs(pdfParagraphs(text.fullText), maxChars, used: used);
        used += paras.fold<int>(0, (a, p) => a + p.text.length);
        if (paras.isNotEmpty) out.add(TextChapter(index: i, title: out.isEmpty ? 'Page ${i + 1}' : '', href: 'page-${i + 1}', paragraphs: paras));
      }
      return out;
    } finally {
      await doc.dispose();
    }
  }

  @override
  final PdfSource source;

  @override
  String get title => book.title;

  @override
  int get initialPage => book.page;

  @override
  String get themeId => store.setting('readerTheme', 'black');

  @override
  set themeId(String id) {
    store.setSetting('readerTheme', id);
    onChanged();
  }

  @override
  PdfSpreadMode get spreadMode => PdfSpreadMode.parse(store.setting('pdfSpread', 'auto'));

  @override
  set spreadMode(PdfSpreadMode mode) => store.setSetting('pdfSpread', mode.name);

  @override
  void savePosition(int page, int pageCount) {
    book
      ..page = page
      ..pageCount = pageCount
      ..progress = pageCount > 0 ? page / pageCount : 0;
    store.touch(book);
  }

  @override
  List<int> bookmarkedPages() => book.bookmarks;

  @override
  void toggleBookmark(int page) {
    if (!book.bookmarks.remove(page)) book.bookmarks.add(page);
    store.touch(book);
  }

  @override
  void log(String message, {Object? error, StackTrace? stackTrace}) =>
      debugPrint('[pdf] $message${error != null ? ': $error' : ''}');
}

// ------------------------------------------------- EPUB, MOBI, FB2, CBZ

/// foliate-js in a same-origin iframe (web/reader/epub.html), driven by
/// postMessage. Flutter draws the bars over it.
class WebEbookScreen extends StatefulWidget {
  const WebEbookScreen({super.key, required this.store, required this.book});
  final WebStore store;
  final WebBook book;

  @override
  State<WebEbookScreen> createState() => _WebEbookScreenState();
}

class _TocItem {
  _TocItem(this.label, this.href, this.depth);
  final String label;
  final String href;
  final int depth;
}

class _WebEbookScreenState extends State<WebEbookScreen> {
  WebStore get store => widget.store;
  WebBook get book => widget.book;

  web.HTMLIFrameElement? _frame;
  String? _url;
  bool _frameReady = false;
  bool _chrome = true;
  String? _error;
  String? _section;
  List<_TocItem> _toc = const [];
  final _fraction = ValueNotifier<double>(0);
  JSFunction? _listener;
  Uint8List? _bytes;
  var _textReq = 0;
  final _textWaiting = <int, Completer<List<TextChapter>>>{};

  /// Text from the start of the chapter on screen, for the audiobook sample.
  Future<List<TextChapter>> _chapterText(int maxChars) {
    final req = ++_textReq;
    final c = Completer<List<TextChapter>>();
    _textWaiting[req] = c;
    _send({'type': 'text', 'req': req, 'max': maxChars});
    return c.future.timeout(const Duration(seconds: 30), onTimeout: () {
      _textWaiting.remove(req);
      throw TimeoutException('The book did not return its text in time.');
    });
  }

  void _openAudiobook() {
    Navigator.of(context).push(audiobookRoute(AudiobookSource(
      title: book.title,
      author: book.author,
      startLabel: 'The start of this chapter',
      load: _chapterText,
    )));
  }

  @override
  void initState() {
    super.initState();
    _fraction.value = book.progress;
    _listener = ((web.MessageEvent e) => _onMessage(e)).toJS;
    web.window.addEventListener('message', _listener);
    _loadBytes(store, book).then((b) {
      if (!mounted) return;
      if (b == null) {
        setState(() => _error = 'missing');
        return;
      }
      _bytes = b;
      _maybeOpen();
    });
  }

  @override
  void dispose() {
    web.window.removeEventListener('message', _listener);
    if (_url != null) revokeObjectUrl(_url!);
    _fraction.dispose();
    super.dispose();
  }

  Map<String, Object?> get _style => {
        'theme': store.setting('readerTheme', 'black'),
        'fontSize': int.tryParse(store.setting('fontSize', '100')) ?? 100,
        'spread': store.setting('pdfSpread', 'auto') != 'single',
      };

  void _send(Map<String, Object?> msg) {
    _frame?.contentWindow?.postMessage({'bh': 1, ...msg}.jsify(), web.window.location.origin.toJS);
  }

  /// The iframe takes every click over it, even where a sheet is drawn on
  /// top, so it ignores clicks while one is open.
  void _frameClicks(bool on) => _frame?.style.pointerEvents = on ? '' : 'none';

  void _maybeOpen() {
    if (!_frameReady || _bytes == null || _url != null) return;
    _url = objectUrl(_bytes!);
    _bytes = null; // the blob holds the data now
    _send({'type': 'open', 'url': _url, 'name': book.fileName, 'lastCfi': book.cfi, 'style': _style});
  }

  void _onMessage(web.MessageEvent e) {
    if (e.origin != web.window.location.origin) return;
    final data = e.data.dartify();
    if (data is! Map || data['bh'] == null) return;
    switch (data['type']) {
      case 'ready':
        _frameReady = true;
        _maybeOpen();
      case 'opened':
        final t = (data['title'] as String?)?.trim();
        final a = (data['author'] as String?)?.trim();
        if (t != null && t.isNotEmpty && book.title != t) book.title = t;
        if (a != null && a.isNotEmpty) book.author = a;
        setState(() {
          _toc = [
            for (final it in (data['toc'] as List? ?? const []))
              if (it is Map) _TocItem('${it['label'] ?? ''}', '${it['href'] ?? ''}', (it['depth'] as num?)?.toInt() ?? 0),
          ];
        });
        store.touch(book);
      case 'relocate':
        final f = (data['fraction'] as num?)?.toDouble() ?? 0;
        _fraction.value = f;
        book
          ..progress = f
          ..cfi = data['cfi'] as String?;
        final label = data['tocLabel'] as String?;
        if (label != _section) setState(() => _section = label);
        store.touch(book);
      case 'text':
        final c = _textWaiting.remove((data['req'] as num?)?.toInt());
        if (c == null) return;
        final err = data['error'] as String?;
        if (err != null) {
          c.completeError(err);
          return;
        }
        var i = 0;
        c.complete([
          for (final ch in (data['chapters'] as List? ?? const []))
            if (ch is Map)
              TextChapter(
                index: i++,
                title: '${ch['title'] ?? ''}',
                href: 'section-$i',
                paragraphs: [
                  for (final p in (ch['paragraphs'] as List? ?? const []))
                    if (p is Map) TextPara('${p['text'] ?? ''}', isHeading: p['heading'] == true),
                ],
              ),
        ]);
      case 'tap':
        setState(() => _chrome = !_chrome);
      case 'error':
        setState(() => _error = '${data['message']}');
    }
  }

  void _openToc() {
    _frameClicks(false);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SizedBox(
        height: MediaQuery.sizeOf(ctx).height * 0.7,
        child: _toc.isEmpty
            ? const Center(child: Text('This book has no table of contents.'))
            : ListView.builder(
                itemCount: _toc.length,
                itemBuilder: (c, i) {
                  final t = _toc[i];
                  return ListTile(
                    contentPadding: EdgeInsets.only(left: 16.0 + t.depth * 16, right: 16),
                    title: Text(t.label, maxLines: 2, overflow: TextOverflow.ellipsis),
                    onTap: () {
                      Navigator.pop(ctx);
                      _send({'type': 'goto', 'href': t.href});
                    },
                  );
                },
              ),
      ),
    ).whenComplete(() => _frameClicks(true));
  }

  void _openDisplay() {
    _frameClicks(false);
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSheet) {
        final current = store.setting('readerTheme', 'black');
        final size = int.tryParse(store.setting('fontSize', '100')) ?? 100;
        void apply() {
          setSheet(() {});
          setState(() {});
          _send({'type': 'style', 'style': _style});
        }

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Page colour', style: Theme.of(ctx).textTheme.titleSmall),
              const SizedBox(height: 12),
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (final t in readerThemes)
                  ChoiceChip(
                    label: Text(t.label),
                    selected: t.id == current,
                    onSelected: (_) {
                      store.setSetting('readerTheme', t.id);
                      apply();
                    },
                  ),
              ]),
              const SizedBox(height: 16),
              Text('Text size  $size%', style: Theme.of(ctx).textTheme.titleSmall),
              Slider(
                value: size.toDouble(),
                min: 70,
                max: 200,
                divisions: 13,
                label: '$size%',
                onChanged: (v) {
                  store.setSetting('fontSize', '${v.round()}');
                  apply();
                },
              ),
            ]),
          ),
        );
      }),
    ).whenComplete(() => _frameClicks(true));
  }

  @override
  Widget build(BuildContext context) {
    final theme = readerThemeById(store.setting('readerTheme', 'black'));
    if (_error == 'missing') return const _Missing();
    final motion = MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 180);
    return Scaffold(
      backgroundColor: theme.bg,
      body: Stack(children: [
        Positioned.fill(
          child: HtmlElementView.fromTagName(
            tagName: 'iframe',
            onElementCreated: (Object el) {
              final f = el as web.HTMLIFrameElement;
              f.src = 'reader/epub.html';
              f.title = book.title;
              f.style
                ..border = '0'
                ..width = '100%'
                ..height = '100%';
              _frame = f;
            },
          ),
        ),
        if (_error != null)
          Positioned.fill(
            child: _OverFrame(child: ColoredBox(
              color: theme.bg,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.broken_image_outlined, size: 40, color: theme.fg),
                    const SizedBox(height: 12),
                    Text('This book could not be opened', style: TextStyle(color: theme.fg, fontSize: 20)),
                    const SizedBox(height: 8),
                    Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: theme.fg.withValues(alpha: 0.8))),
                    const SizedBox(height: 16),
                    FilledButton(onPressed: () => Navigator.maybePop(context), child: const Text('Back to library')),
                  ]),
                ),
              ),
            )),
          ),
        AnimatedPositioned(
          duration: motion,
          curve: Curves.easeOutCubic,
          top: _chrome ? 0 : -140,
          left: 0,
          right: 0,
          child: _OverFrame(child: ExcludeFocus(
            excluding: !_chrome,
            child: Material(
            color: theme.bg,
            shape: Border(bottom: BorderSide(color: theme.fg.withValues(alpha: 0.12))),
            child: SafeArea(
              bottom: false,
              child: IconTheme(
                data: IconThemeData(color: theme.fg),
                child: SizedBox(
                  height: 56,
                  child: Row(children: [
                    IconButton(tooltip: 'Back to library', icon: const Icon(Icons.arrow_back), onPressed: () => Navigator.maybePop(context)),
                    Expanded(
                      child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(book.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: theme.fg, fontSize: 16)),
                        if (_section != null)
                          Text(_section!, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: theme.fg.withValues(alpha: 0.7), fontSize: 12)),
                      ]),
                    ),
                    IconButton(tooltip: 'Previous page', icon: const Icon(Icons.chevron_left), onPressed: () => _send({'type': 'nav', 'dir': -1})),
                    IconButton(tooltip: 'Next page', icon: const Icon(Icons.chevron_right), onPressed: () => _send({'type': 'nav', 'dir': 1})),
                    IconButton(tooltip: 'Make an audiobook from this chapter', icon: const Icon(Icons.graphic_eq), onPressed: _openAudiobook),
                    IconButton(tooltip: 'Contents', icon: const Icon(Icons.toc), onPressed: _openToc),
                    IconButton(tooltip: 'Page colour and text size', icon: const Icon(Icons.contrast), onPressed: _openDisplay),
                  ]),
                ),
              ),
            ),
          ),
          )),
        ),
        AnimatedPositioned(
          duration: motion,
          curve: Curves.easeOutCubic,
          bottom: _chrome ? 0 : -140,
          left: 0,
          right: 0,
          child: _OverFrame(child: ExcludeFocus(
            excluding: !_chrome,
            child: Material(
            color: theme.bg,
            shape: Border(top: BorderSide(color: theme.fg.withValues(alpha: 0.12))),
            child: SafeArea(
              top: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: ValueListenableBuilder<double>(
                      valueListenable: _fraction,
                      builder: (context, f, _) => Row(children: [
                        Expanded(
                          child: Slider(
                            value: f.clamp(0.0, 1.0),
                            activeColor: theme.fg,
                            inactiveColor: theme.fg.withValues(alpha: 0.2),
                            semanticFormatterCallback: (v) => '${(v * 100).round()} percent read',
                            onChanged: (v) => _fraction.value = v,
                            onChangeEnd: (v) => _send({'type': 'goto', 'fraction': v}),
                          ),
                        ),
                        SizedBox(
                          width: 52,
                          child: Text('${(f * 100).round()}%',
                              textAlign: TextAlign.end,
                              style: TextStyle(color: theme.fg, fontFeatures: const [FontFeature.tabularFigures()])),
                        ),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
          ),
          )),
        ),
      ]),
    );
  }
}

/// On the web an iframe takes the clicks over it, even where Flutter draws
/// on top, so the reader's bars could not be used (each click turned the page
/// and hid the bars). A transparent element under [child] takes them back for
/// Flutter, the same trick as package:pointer_interceptor.
class _OverFrame extends StatelessWidget {
  const _OverFrame({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(children: [
        Positioned.fill(child: HtmlElementView.fromTagName(tagName: 'div', isVisible: false)),
        child,
      ]);
}
