import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:web/web.dart' as web;

import '../epub/epub.dart';
import 'web_files.dart';

/// One book kept in this browser.
class WebBook {
  WebBook({
    required this.id,
    required this.title,
    required this.author,
    required this.format,
    required this.fileName,
    required this.size,
    required this.addedAt,
    this.openedAt,
    this.page = 1,
    this.pageCount = 0,
    this.progress = 0,
    this.cfi,
    List<int>? bookmarks,
    this.hasCover = false,
  }) : bookmarks = bookmarks ?? [];

  final String id;
  String title;
  String author;
  final String format; // pdf, epub, mobi, azw3, fb2, fbz, cbz
  final String fileName;
  final int size;
  final int addedAt;
  int? openedAt;
  int page;
  int pageCount;
  double progress;
  String? cfi;
  final List<int> bookmarks;
  bool hasCover;

  bool get isPdf => format == 'pdf';

  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'author': author,
        'format': format,
        'fileName': fileName,
        'size': size,
        'addedAt': addedAt,
        'openedAt': openedAt,
        'page': page,
        'pageCount': pageCount,
        'progress': progress,
        'cfi': cfi,
        'bookmarks': bookmarks,
        'hasCover': hasCover,
      };

  static WebBook fromJson(Map<String, dynamic> j) => WebBook(
        id: j['id'] as String,
        title: j['title'] as String? ?? 'Untitled',
        author: j['author'] as String? ?? '',
        format: j['format'] as String? ?? 'pdf',
        fileName: j['fileName'] as String? ?? '',
        size: (j['size'] as num?)?.toInt() ?? 0,
        addedAt: (j['addedAt'] as num?)?.toInt() ?? 0,
        openedAt: (j['openedAt'] as num?)?.toInt(),
        page: (j['page'] as num?)?.toInt() ?? 1,
        pageCount: (j['pageCount'] as num?)?.toInt() ?? 0,
        progress: (j['progress'] as num?)?.toDouble() ?? 0,
        cfi: j['cfi'] as String?,
        bookmarks: [for (final b in (j['bookmarks'] as List? ?? const [])) (b as num).toInt()],
        hasCover: j['hasCover'] as bool? ?? false,
      );
}

class ImportResult {
  ImportResult(this.added, this.skipped, this.errors);
  final int added;
  final int skipped;
  final List<String> errors;
}

/// Browser storage for the web reader.
///
/// File bytes and covers go to IndexedDB (no practical size limit, survives
/// reloads, never leaves the device). The small catalogue and settings live in
/// localStorage as JSON so the library paints synchronously on start.
class WebStore extends ChangeNotifier {
  WebStore._(this._db) {
    _loadCatalogue();
  }

  final web.IDBDatabase _db;
  final List<WebBook> books = [];
  final Map<String, Uint8List> _covers = {};
  Map<String, dynamic> _settings = {};
  Timer? _saveTimer;

  static const _filesStore = 'files';
  static const _coversStore = 'covers';
  static const _catalogueKey = 'bh.books.v1';
  static const _settingsKey = 'bh.settings.v1';

  static Future<WebStore> open() async {
    final req = web.window.indexedDB.open('bookheaven', 1);
    req.onupgradeneeded = ((web.Event _) {
      final db = req.result as web.IDBDatabase;
      for (final name in const [_filesStore, _coversStore]) {
        if (!db.objectStoreNames.contains(name)) db.createObjectStore(name);
      }
    }).toJS;
    final db = await _await<web.IDBDatabase>(req);
    return WebStore._(db);
  }

  static Future<T> _await<T extends JSAny?>(web.IDBRequest req) {
    final c = Completer<T>();
    req.onsuccess = ((web.Event _) => c.complete(req.result as T)).toJS;
    req.onerror = ((web.Event _) => c.completeError(StateError('Browser storage error: ${req.error?.message ?? 'unknown'}'))).toJS;
    return c.future;
  }

  Future<void> _put(String store, String key, Uint8List bytes) async {
    final tx = _db.transaction(store.toJS, 'readwrite');
    await _await<JSAny?>(tx.objectStore(store).put(bytes.toJS, key.toJS));
  }

  Future<Uint8List?> _get(String store, String key) async {
    final tx = _db.transaction(store.toJS, 'readonly');
    final v = await _await<JSAny?>(tx.objectStore(store).get(key.toJS));
    if (v == null || v.isUndefinedOrNull) return null;
    return (v as JSUint8Array).toDart;
  }

  Future<void> _delete(String store, String key) async {
    final tx = _db.transaction(store.toJS, 'readwrite');
    await _await<JSAny?>(tx.objectStore(store).delete(key.toJS));
  }

  // ------------------------------------------------------------ catalogue

  void _loadCatalogue() {
    try {
      final raw = web.window.localStorage.getItem(_catalogueKey);
      if (raw != null) {
        books
          ..clear()
          ..addAll([for (final j in jsonDecode(raw) as List) WebBook.fromJson(Map<String, dynamic>.from(j as Map))]);
      }
      final s = web.window.localStorage.getItem(_settingsKey);
      if (s != null) _settings = Map<String, dynamic>.from(jsonDecode(s) as Map);
    } catch (e) {
      debugPrint('BookHeaven: catalogue unreadable, starting empty: $e');
    }
  }

  void _saveCatalogue() {
    web.window.localStorage.setItem(_catalogueKey, jsonEncode([for (final b in books) b.toJson()]));
  }

  /// Persist a progress change; writes are coalesced to one per second.
  void touch(WebBook b) {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 1), () {
      _saveCatalogue();
      notifyListeners(); // the library shows the new progress when you go back
    });
  }

  List<WebBook> sorted() => [...books]..sort((a, b) => (b.openedAt ?? b.addedAt).compareTo(a.openedAt ?? a.addedAt));

  // -------------------------------------------------------------- settings

  String setting(String key, String fallback) => _settings[key] as String? ?? fallback;

  void setSetting(String key, String value) {
    _settings[key] = value;
    web.window.localStorage.setItem(_settingsKey, jsonEncode(_settings));
    notifyListeners();
  }

  // ----------------------------------------------------------------- files

  Future<Uint8List?> bytes(String id) => _get(_filesStore, id);

  Future<Uint8List?> cover(String id) async {
    final hit = _covers[id];
    if (hit != null) return hit;
    final b = await _get(_coversStore, id);
    if (b != null) _covers[id] = b;
    return b;
  }

  Future<void> remove(WebBook b) async {
    books.removeWhere((x) => x.id == b.id);
    _covers.remove(b.id);
    _saveCatalogue();
    notifyListeners();
    await _delete(_filesStore, b.id);
    await _delete(_coversStore, b.id);
  }

  Future<ImportResult> import(List<(String, Uint8List)> files) async {
    var added = 0;
    var skipped = 0;
    final errors = <String>[];
    for (final (name, data) in files) {
      final format = detectFormat(name, data);
      if (format == null) {
        errors.add('$name: not a supported book (PDF, EPUB, MOBI, AZW3, FB2, CBZ).');
        continue;
      }
      if (books.any((b) => b.fileName == name && b.size == data.length)) {
        skipped++;
        continue;
      }
      final id = '${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}${Random().nextInt(1 << 30).toRadixString(36)}';
      final book = WebBook(
        id: id,
        title: _titleFromName(name),
        author: '',
        format: format,
        fileName: name,
        size: data.length,
        addedAt: DateTime.now().millisecondsSinceEpoch,
      );
      try {
        // Store a copy first: pdfrx may transfer (detach) the buffer it is
        // given to its worker.
        await _put(_filesStore, id, Uint8List.fromList(data));
        Uint8List? coverBytes;
        if (format == 'epub') {
          final epub = EpubFile.open(data);
          if (epub.meta.title.trim().isNotEmpty) book.title = epub.meta.title.trim();
          book.author = epub.meta.authors.join(', ');
          coverBytes = epub.meta.coverBytes;
        } else if (format == 'pdf') {
          coverBytes = await _renderPdfCover(Uint8List.fromList(data), name);
        }
        if (coverBytes != null) {
          await _put(_coversStore, id, coverBytes);
          _covers[id] = coverBytes;
          book.hasCover = true;
        }
        books.add(book);
        added++;
      } catch (e) {
        errors.add('$name: $e');
        unawaited(_delete(_filesStore, id).catchError((_) {}));
      }
    }
    _saveCatalogue();
    notifyListeners();
    if (added > 0) _requestPersistence();
    return ImportResult(added, skipped, errors);
  }

  // -------------------------------------------------------------- sample

  /// The browser app's one book, served from web/books/ (Project Gutenberg,
  /// public domain). Visitors cannot add their own.
  static const sampleFile = 'frankenstein.epub';

  WebBook? get sample => books.where((b) => b.fileName == sampleFile).firstOrNull;

  /// Adds the sample on first run; later runs keep its reading position.
  Future<void> ensureSample() async {
    final s = sample;
    if (s != null) {
      if (await bytes(s.id) != null) return;
      await remove(s); // site data was partly cleared: fetch it again
    }
    final data = await fetchBytes('books/$sampleFile');
    if (data != null) await import([(sampleFile, data)]);
  }

  /// Asks the browser not to evict our IndexedDB under storage pressure.
  void _requestPersistence() {
    try {
      web.window.navigator.storage.persist();
    } catch (_) {}
  }

  static Future<Uint8List?> _renderPdfCover(Uint8List data, String name) async {
    PdfDocument? doc;
    try {
      doc = await PdfDocument.openData(data, sourceName: 'cover:$name');
      if (doc.pages.isEmpty) return null;
      final page = doc.pages.first;
      const w = 320;
      final h = (w * page.height / page.width).round();
      final img = await page.render(width: w, height: h, fullWidth: w.toDouble(), fullHeight: h.toDouble());
      if (img == null) return null;
      final image = await img.createImage();
      img.dispose();
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return png?.buffer.asUint8List();
    } catch (e) {
      debugPrint('BookHeaven: no cover for $name: $e');
      return null;
    } finally {
      await doc?.dispose();
    }
  }

  static String _titleFromName(String name) {
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    return base.replaceAll(RegExp(r'[_]+'), ' ').trim();
  }

  /// Format from the file's first bytes, falling back to the extension.
  static String? detectFormat(String name, Uint8List b) {
    bool at(int off, String sig) {
      if (b.length < off + sig.length) return false;
      for (var i = 0; i < sig.length; i++) {
        if (b[off + i] != sig.codeUnitAt(i)) return false;
      }
      return true;
    }

    final ext = name.contains('.') ? name.substring(name.lastIndexOf('.') + 1).toLowerCase() : '';
    final head = String.fromCharCodes(b.sublist(0, min(1024, b.length)));
    if (head.contains('%PDF')) return 'pdf';
    if (at(0, 'PK')) {
      if (at(30, 'mimetypeapplication/epub+zip')) return 'epub';
      if (ext == 'fbz') return 'fbz';
      if (ext == 'cbz') return 'cbz';
      return ext == 'epub' ? 'epub' : 'cbz';
    }
    if (at(60, 'BOOKMOBI')) return ext == 'azw3' || ext == 'azw' ? 'azw3' : 'mobi';
    if (head.contains('<FictionBook')) return 'fb2';
    return null;
  }
}
