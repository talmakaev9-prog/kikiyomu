import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import 'story_source.dart';

const kUserAgent = 'Mozilla/5.0 (Linux; Android 14) Kikiyomu/0.1 (personal offline reader; one story at a time)';

/// HTTP client that is a good guest: a clear User-Agent, a minimum delay
/// between requests per host, Retry-After honoured on 429/503 with growing
/// back-off, and raw pages cached so a dropped connection resumes.
class PoliteHttp {
  PoliteHttp({required this.cacheDir, this.cookiesFor, this.onWaiting});

  final String cacheDir;

  /// Returns a Cookie header value for a host (session cookies from sign-in).
  final Future<String?> Function(String host)? cookiesFor;

  /// Called with a message while waiting for a site (rate limit).
  void Function(String? message)? onWaiting;

  final Dio _dio = Dio(BaseOptions(
    headers: {
      'User-Agent': kUserAgent,
      'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,application/json;q=0.8,*/*;q=0.5',
      'Accept-Language': 'en,ja;q=0.8,zh;q=0.6,ru;q=0.5',
    },
    responseType: ResponseType.bytes,
    validateStatus: (_) => true,
    followRedirects: true,
    maxRedirects: 6,
    connectTimeout: const Duration(seconds: 20),
    receiveTimeout: const Duration(seconds: 60),
  ));

  final Map<String, DateTime> _last = {};
  final Map<String, int> _strikes = {};
  bool cancelled = false;

  String _cachePath(Uri url) => p.join(cacheDir, '${sha1.convert(utf8.encode(url.toString()))}.html');

  Future<void> _politeWait(String host, Duration minDelay) async {
    final last = _last[host];
    if (last != null) {
      final wait = minDelay - DateTime.now().difference(last);
      if (wait > Duration.zero) await Future.delayed(wait);
    }
  }

  /// GET text. [useCache] returns a cached copy when present (used while
  /// downloading chapters, not for update checks).
  Future<String> getText(
    Uri url, {
    required Duration minDelay,
    bool useCache = false,
    Map<String, String> headers = const {},
    int maxAttempts = 5,
  }) async {
    final cache = File(_cachePath(url));
    if (useCache && await cache.exists()) return cache.readAsString();
    final host = url.host;
    for (var attempt = 1;; attempt++) {
      if (cancelled) throw StoryError('Cancelled');
      await _politeWait(host, minDelay);
      final h = <String, String>{...headers};
      final c = await cookiesFor?.call(host);
      if (c != null && c.isNotEmpty) h['Cookie'] = [if (h['Cookie'] != null) h['Cookie']!, c].join('; ');
      Response<List<int>> res;
      try {
        res = await _dio.getUri<List<int>>(url, options: Options(headers: h));
      } on DioException catch (e) {
        _last[host] = DateTime.now();
        if (attempt >= maxAttempts) throw StoryError('Network error: ${e.message}');
        await Future.delayed(Duration(seconds: 5 * attempt));
        continue;
      }
      _last[host] = DateTime.now();
      final code = res.statusCode ?? 0;
      final body = _decode(res);
      if (code == 429 || code == 503) {
        if (_looksLikeChallenge(body)) {
          throw StoryError('This site wants a browser check. Open it in the in-app browser once, then try again.',
              needsBrowser: true, browserUrl: url);
        }
        final strikes = (_strikes[host] ?? 0) + 1;
        _strikes[host] = strikes;
        var wait = _retryAfter(res) ?? Duration(seconds: 30);
        wait *= strikes; // back off further on repeats
        if (wait > const Duration(minutes: 15)) wait = const Duration(minutes: 15);
        if (attempt >= maxAttempts) throw StoryError('The site is rate-limiting requests. Try again later.');
        onWaiting?.call('Waiting for ${url.host} (${wait.inSeconds}s)');
        await Future.delayed(wait);
        onWaiting?.call(null);
        continue;
      }
      if (code == 403 && _looksLikeChallenge(body)) {
        throw StoryError('This site wants a browser check. Open it in the in-app browser once, then try again.',
            needsBrowser: true, browserUrl: url);
      }
      if (code >= 500) {
        if (attempt >= maxAttempts) throw StoryError('Server error $code from ${url.host}');
        await Future.delayed(Duration(seconds: 10 * attempt));
        continue;
      }
      if (code == 404) throw StoryError('Not found (404): $url');
      if (code >= 400) throw StoryError('HTTP $code from ${url.host}');
      _strikes[host] = 0;
      if (useCache) {
        await cache.parent.create(recursive: true);
        await cache.writeAsString(body);
      }
      return body;
    }
  }

  Future<List<int>> getBytes(Uri url, {required Duration minDelay}) async {
    await _politeWait(url.host, minDelay);
    final h = <String, String>{};
    final c = await cookiesFor?.call(url.host);
    if (c != null) h['Cookie'] = c;
    final res = await _dio.getUri<List<int>>(url, options: Options(headers: h));
    _last[url.host] = DateTime.now();
    if ((res.statusCode ?? 0) >= 400) throw StoryError('HTTP ${res.statusCode} from ${url.host}');
    return res.data ?? const [];
  }

  Duration? _retryAfter(Response res) {
    final v = res.headers.value('retry-after');
    if (v == null) return null;
    final s = int.tryParse(v.trim());
    if (s != null) return Duration(seconds: s);
    try {
      final d = HttpDate.parse(v);
      final diff = d.difference(DateTime.now());
      return diff.isNegative ? Duration.zero : diff;
    } catch (_) {
      return null;
    }
  }

  static bool _looksLikeChallenge(String body) =>
      body.contains('cf-chl') || body.contains('challenge-platform') || body.contains('Just a moment...') ||
      body.contains('cf_chl_opt');

  static String _decode(Response<List<int>> res) {
    final bytes = res.data ?? const <int>[];
    final ct = res.headers.value('content-type') ?? '';
    final m = RegExp(r'charset=([\w-]+)', caseSensitive: false).firstMatch(ct);
    final cs = m?.group(1)?.toLowerCase();
    if (cs == 'iso-8859-1' || cs == 'latin1' || cs == 'windows-1252') return latin1.decode(bytes);
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<void> clearCacheFor(Iterable<Uri> urls) async {
    for (final u in urls) {
      final f = File(_cachePath(u));
      if (await f.exists()) await f.delete();
    }
  }
}
