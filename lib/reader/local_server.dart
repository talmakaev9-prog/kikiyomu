import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';

/// Loopback HTTP server that feeds the reader WebView: foliate-js and the
/// reader page from app assets, book files streamed straight from disk (no
/// base64 strings, so 50 MB books do not exhaust WebView memory), and user fonts.
class LocalServer {
  LocalServer._(this._server, this.app);

  final HttpServer _server;
  final AppServices app;
  final Map<String, String> _files = {}; // token -> path
  final Map<String, String> _tokens = {}; // path -> token
  final _rand = Random.secure();
  final Map<String, Uint8List> _assetCache = {};

  int get port => _server.port;
  String get origin => 'http://127.0.0.1:$port';

  static Future<LocalServer> start(AppServices app) async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final ls = LocalServer._(s, app);
    s.listen(ls._handle, onError: (_) {});
    return ls;
  }

  /// Registers a file and returns a URL for it. The token keeps other apps on
  /// the device from guessing paths.
  String fileUrl(String absPath) {
    // One token per file: reopening a book reuses it, so the map stays the
    // size of the files opened instead of growing on every open.
    final token = _tokens[absPath] ??= List.generate(16, (_) => _rand.nextInt(36).toRadixString(36)).join();
    _files[token] = absPath;
    return '$origin/file/$token/${Uri.encodeComponent(p.basename(absPath))}';
  }

  String readerUrl() => '$origin/reader/reader.html';

  static const _types = {
    '.html': 'text/html; charset=utf-8',
    '.js': 'text/javascript; charset=utf-8',
    '.mjs': 'text/javascript; charset=utf-8',
    '.css': 'text/css; charset=utf-8',
    '.json': 'application/json',
    '.epub': 'application/epub+zip',
    '.mobi': 'application/x-mobipocket-ebook',
    '.azw3': 'application/vnd.amazon.ebook',
    '.azw': 'application/vnd.amazon.ebook',
    '.fb2': 'application/x-fictionbook+xml',
    '.fbz': 'application/x-zip-compressed-fb2',
    '.cbz': 'application/vnd.comicbook+zip',
    '.ttf': 'font/ttf',
    '.otf': 'font/otf',
    '.woff': 'font/woff',
    '.woff2': 'font/woff2',
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
  };

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    try {
      final seg = req.uri.pathSegments;
      res.headers.set('Access-Control-Allow-Origin', '*');
      res.headers.set('Cache-Control', 'no-store');
      if (seg.isEmpty) {
        res.statusCode = 404;
        await res.close();
        return;
      }
      switch (seg.first) {
        case 'reader':
          await _asset(res, 'assets/reader/${seg.skip(1).join('/')}');
        case 'foliate':
          await _asset(res, 'assets/foliate-js/${seg.skip(1).join('/')}');
        case 'file':
          final path = seg.length >= 2 ? _files[seg[1]] : null;
          if (path == null) {
            res.statusCode = 404;
            await res.close();
            return;
          }
          await _file(req, res, path);
        case 'fonts':
          final name = seg.skip(1).join('/');
          if (name.contains('..')) {
            res.statusCode = 400;
            await res.close();
            return;
          }
          await _file(req, res, p.join(app.paths.fonts, name));
        default:
          res.statusCode = 404;
          await res.close();
      }
    } catch (e) {
      try {
        res.statusCode = 500;
        await res.close();
      } catch (_) {}
    }
  }

  Future<void> _asset(HttpResponse res, String key) async {
    if (key.contains('..')) {
      res.statusCode = 400;
      await res.close();
      return;
    }
    Uint8List? bytes = _assetCache[key];
    if (bytes == null) {
      try {
        // The desktop app depends on this package, so its assets sit under packages/bookheaven/.
        final data = await rootBundle.load(key).catchError((_) => rootBundle.load('packages/bookheaven/$key'));
        bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
        _assetCache[key] = bytes;
      } catch (_) {
        res.statusCode = 404;
        await res.close();
        return;
      }
    }
    res.headers.contentType = ContentType.parse(_types[p.extension(key)] ?? 'application/octet-stream');
    res.contentLength = bytes.length;
    res.add(bytes);
    await res.close();
  }

  Future<void> _file(HttpRequest req, HttpResponse res, String path) async {
    final f = File(path);
    if (!await f.exists()) {
      res.statusCode = 404;
      await res.close();
      return;
    }
    final len = await f.length();
    res.headers.contentType = ContentType.parse(_types[p.extension(path).toLowerCase()] ?? 'application/octet-stream');
    res.headers.set('Accept-Ranges', 'bytes');
    final range = req.headers.value('range');
    if (range != null) {
      final m = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range.trim());
      if (m != null && (m.group(1)!.isNotEmpty || m.group(2)!.isNotEmpty)) {
        final a = int.tryParse(m.group(1)!);
        final b = int.tryParse(m.group(2)!);
        // "bytes=-N" is the last N bytes, not bytes 0..N.
        final start = m.group(1)!.isEmpty ? (b == null ? len : (b >= len ? 0 : len - b)) : (a ?? len);
        final end = (m.group(1)!.isEmpty || b == null) ? len - 1 : (b < len - 1 ? b : len - 1);
        if (start >= len || start > end) {
          res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          res.headers.set('Content-Range', 'bytes */$len');
          await res.close();
          return;
        }
        res.statusCode = HttpStatus.partialContent;
        res.headers.set('Content-Range', 'bytes $start-$end/$len');
        res.contentLength = end - start + 1;
        await res.addStream(f.openRead(start, end + 1));
        await res.close();
        return;
      }
    }
    res.contentLength = len;
    await res.addStream(f.openRead());
    await res.close();
  }
}
