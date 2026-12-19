import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';

import '../app_state.dart';
import '../core/models.dart';
import '../epub/epub.dart';

/// Plain text per chapter, for any supported ebook format.
Future<List<TextChapter>> extractChapters(AppServices app, Book book, {bool includeNotes = false}) async {
  final path = app.library.absPath(book);
  final ruby = book.language.startsWith('ja');
  switch (book.format) {
    case 'epub':
      return _epubInIsolate(path, ruby, includeNotes);
    case 'pdf':
      return _pdfChapters(path);
    default:
      if (Platform.isLinux) throw UnsupportedError('${book.format.toUpperCase()} books cannot be opened on Linux yet. Convert the book to EPUB.');
      return _viaWebView(app, path, ruby);
  }
}

Future<List<TextChapter>> _epubInIsolate(String path, bool ruby, bool notes) =>
    Isolate.run(() => EpubFile.open(File(path).readAsBytesSync()).textChapters(useRubyReadings: ruby, includeNotes: notes));

/// MOBI, AZW3, FB2: foliate-js parses them inside a headless WebView.
Future<List<TextChapter>> _viaWebView(AppServices app, String path, bool ruby) async {
  final done = Completer<List<TextChapter>>();
  final url = app.server.fileUrl(path);
  HeadlessInAppWebView? hw;
  hw = HeadlessInAppWebView(
    initialUrlRequest: URLRequest(url: WebUri(app.server.readerUrl())),
    initialSettings: InAppWebViewSettings(javaScriptEnabled: true),
    onLoadStop: (c, u) async {
      if (done.isCompleted) return;
      try {
        final r = await c.callAsyncJavaScript(
          functionBody: 'return await window.bhExtract(url, name, ruby);',
          arguments: {'url': url, 'name': p.basename(path), 'ruby': ruby},
        );
        if (r == null || r.error != null) {
          done.completeError(StateError('Text extraction failed: ${r?.error}'));
          return;
        }
        final j = jsonDecode(r.value as String) as Map<String, dynamic>;
        final out = <TextChapter>[];
        for (final c in (j['chapters'] as List)) {
          final m = Map<String, dynamic>.from(c as Map);
          out.add(TextChapter(
            index: (m['index'] as num).toInt(),
            title: m['title'] as String? ?? '',
            href: m['href'] as String? ?? '',
            paragraphs: [
              for (final pg in (m['paragraphs'] as List))
                TextPara((pg as Map)['text'] as String, isHeading: pg['isHeading'] == true),
            ],
          ));
        }
        done.complete(out);
      } catch (e) {
        if (!done.isCompleted) done.completeError(e);
      }
    },
  );
  await hw.run();
  try {
    return await done.future.timeout(const Duration(minutes: 5));
  } finally {
    await hw.dispose();
  }
}

/// PDF: chapters from the outline, else 20-page parts. Repeated page headers
/// and footers are removed.
Future<List<TextChapter>> _pdfChapters(String path) async {
  final doc = await PdfDocument.openFile(path);
  try {
    final pageTexts = <String>[];
    for (final page in doc.pages) {
      final t = await page.loadStructuredText(ensureLoaded: true);
      pageTexts.add(t.fullText);
    }
    // Header/footer detection: first/last lines that repeat on many pages.
    final counts = <String, int>{};
    String norm(String s) => s.replaceAll(RegExp(r'\d+'), '#').trim();
    for (final t in pageTexts) {
      final lines = t.split('\n').where((l) => l.trim().isNotEmpty).toList();
      if (lines.isEmpty) continue;
      for (final l in {lines.first, lines.last}) {
        counts[norm(l)] = (counts[norm(l)] ?? 0) + 1;
      }
    }
    final repeated = counts.entries.where((e) => e.value > pageTexts.length * 0.3 && pageTexts.length > 4).map((e) => e.key).toSet();
    final cleaned = <String>[];
    for (final t in pageTexts) {
      final lines = t.split('\n').where((l) => l.trim().isNotEmpty).toList();
      if (lines.isNotEmpty && repeated.contains(norm(lines.first))) lines.removeAt(0);
      if (lines.isNotEmpty && repeated.contains(norm(lines.last))) lines.removeLast();
      cleaned.add(lines.join('\n'));
    }

    List<TextPara> paras(String text) {
      // Join hyphenated line breaks and lines into paragraphs.
      final t = text.replaceAll(RegExp(r'-\n(?=[a-z])'), '').replaceAll(RegExp(r'(?<![.!?:。！？」])\n(?!\n)'), ' ');
      return t.split(RegExp(r'\n+')).map((s) => s.trim()).where((s) => s.isNotEmpty).map(TextPara.new).toList();
    }

    final outline = await doc.loadOutline();
    final marks = <(int, String)>[];
    for (final n in outline) {
      final pg = n.dest?.pageNumber;
      if (pg != null) marks.add((pg - 1, n.title));
    }
    marks.sort((a, b) => a.$1.compareTo(b.$1));
    final out = <TextChapter>[];
    if (marks.length >= 2) {
      for (var i = 0; i < marks.length; i++) {
        final start = marks[i].$1;
        final end = i + 1 < marks.length ? marks[i + 1].$1 : cleaned.length;
        if (end <= start) continue;
        out.add(TextChapter(index: out.length, title: marks[i].$2, href: 'page:${start + 1}', paragraphs: paras(cleaned.sublist(start, end).join('\n\n'))));
      }
    } else {
      for (var s = 0; s < cleaned.length; s += 20) {
        final e = (s + 20 < cleaned.length) ? s + 20 : cleaned.length;
        out.add(TextChapter(index: out.length, title: 'Pages ${s + 1}–$e', href: 'page:${s + 1}', paragraphs: paras(cleaned.sublist(s, e).join('\n\n'))));
      }
    }
    return out.where((c) => c.charCount > 0).toList();
  } finally {
    await doc.dispose();
  }
}
