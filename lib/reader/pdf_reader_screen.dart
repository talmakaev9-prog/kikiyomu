import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../core/debug_log.dart';
import '../core/models.dart';
import '../ui/debug_log_screen.dart';
import 'native_reader_screen.dart';
import 'pdf/pdf_reader_host.dart';
import 'pdf/pdf_reader_view.dart';
import 'reader_themes.dart';

/// Android adapter for the PDF reader module: library folder files, SQLite
/// progress and annotations, the debug log.
class PdfReaderScreen extends StatefulWidget {
  const PdfReaderScreen({super.key, required this.book});
  final Book book;

  @override
  State<PdfReaderScreen> createState() => _PdfReaderScreenState();
}

class _PdfReaderScreenState extends State<PdfReaderScreen> {
  late final _LibraryPdfHost _host = _LibraryPdfHost(widget.book, onChanged: () => setState(() {}));

  @override
  void initState() {
    super.initState();
    AppServices.I.library.markOpened(widget.book.id);
  }

  @override
  Widget build(BuildContext context) {
    final theme = readerThemeById(_host.themeId);
    final overlay = (theme.dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark).copyWith(
      systemNavigationBarColor: theme.bg,
      statusBarColor: Colors.transparent,
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlay,
      child: Scaffold(
        backgroundColor: theme.bg,
        body: PdfReaderView(host: _host),
      ),
    );
  }
}

class _LibraryPdfHost extends PdfReaderHost {
  _LibraryPdfHost(this.book, {required this.onChanged});
  final Book book;
  final VoidCallback onChanged;
  AppServices get app => AppServices.I;

  List<int>? _marks;

  @override
  String get title => book.title;

  @override
  late final PdfSource source = PdfFileSource(app.library.absPath(book));

  @override
  int get initialPage => app.library.progress(book.id)?.pdfPage ?? 1;

  @override
  String get themeId => app.settings.get<String>('readerTheme');

  @override
  set themeId(String id) {
    app.settings.set('readerTheme', id);
    onChanged();
  }

  @override
  PdfSpreadMode get spreadMode => PdfSpreadMode.parse(app.settings.get<String?>('pdfSpread'));

  @override
  set spreadMode(PdfSpreadMode mode) => app.settings.set('pdfSpread', mode.name);

  @override
  PdfFlow get flow => PdfFlow.parse(app.settings.get<String?>('pdfFlow'));

  @override
  set flow(PdfFlow f) => app.settings.set('pdfFlow', f.name);

  @override
  void savePosition(int page, int pageCount) => app.library.saveProgress(Locator(
        bookId: book.id,
        format: 'pdf',
        pdfPage: page,
        chapterIndex: page - 1,
        totalProgression: pageCount > 0 ? page / pageCount : 0,
      ));

  @override
  List<int> bookmarkedPages() => _marks ??= [
        for (final a in app.library.annotations(book.id, kind: 'bookmark'))
          if (a.locator.pdfPage != null) a.locator.pdfPage!,
      ];

  @override
  void toggleBookmark(int page) {
    final existing = app.library.annotations(book.id, kind: 'bookmark').where((a) => a.locator.pdfPage == page).toList();
    if (existing.isNotEmpty) {
      for (final a in existing) {
        app.library.deleteAnnotation(a.id);
      }
    } else {
      app.library.addAnnotation(
        book.id,
        'bookmark',
        Locator(bookId: book.id, format: 'pdf', pdfPage: page, chapterIndex: page - 1),
        text: 'Page $page',
      );
    }
    _marks = null;
  }

  /// Catches the failures PDFium reports badly: a missing file, an empty
  /// download, or something that is not a PDF at all (an HTML error page
  /// saved as .pdf is the usual one).
  @override
  Future<String?> preflight() async {
    final path = (source as PdfFileSource).path;
    final f = File(path);
    try {
      if (!await f.exists()) {
        return 'The file is no longer at $path. It may have been moved or deleted; import it again.';
      }
      final size = await f.length();
      log('File: $size bytes');
      if (size == 0) return 'The file is empty (0 bytes). The download or copy probably failed.';
      final raf = await f.open();
      try {
        final head = await raf.read(size < 1024 ? size : 1024);
        // PDFium accepts the header anywhere in the first 1 KB.
        final text = String.fromCharCodes(head);
        if (!text.contains('%PDF')) {
          final looksHtml = text.toLowerCase().contains('<html') || text.toLowerCase().contains('<!doctype');
          return looksHtml
              ? 'This is a web page saved with a .pdf name, not a PDF. Download the file again.'
              : 'This file does not start like a PDF, so it is probably damaged or in another format.';
        }
      } finally {
        await raf.close();
      }
    } on FileSystemException catch (e) {
      log('Preflight could not read the file', error: e);
      return 'Kikiyomu is not allowed to read this file (${e.osError?.message ?? e.message}). '
          'Check All files access in Android settings.';
    }
    return null;
  }

  @override
  void log(String message, {Object? error, StackTrace? stackTrace}) {
    if (error != null) {
      DebugLog.error('pdf', error, stackTrace, context: message);
    } else {
      DebugLog.info('pdf', message);
    }
  }

  @override
  List<Widget> extraActions(BuildContext context) => [
        IconButton(tooltip: 'Debug log', icon: const Icon(Icons.bug_report_outlined), onPressed: () => openDebugLog(context)),
      ];

  @override
  VoidCallback? reflowFallback(BuildContext context) => () => Navigator.of(context)
      .pushReplacement(MaterialPageRoute(builder: (_) => NativeReaderScreen(book: book)));

  @override
  VoidCallback? get copyDiagnostics => () => DebugLog.copyToClipboard();
}
