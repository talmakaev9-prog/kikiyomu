import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

import '../core/debug_log.dart';
import '../core/secret_store.dart';
import '../core/settings.dart';

/// The device token for the TTS server. A token typed in Settings is used as
/// it is; otherwise the app asks Kikiyomu Server for its own token the first
/// time it needs one (POST /api/v1/register) and keeps it in secure storage.
class ServerAuth {
  static const _autoKey = 'tts_token_auto';
  static Future<String?>? _registering;
  static DateTime? _failedAt;

  /// The token to send, registering first when there is none.
  static Future<String?> token(AppSettings settings) => tokenFor(settings.serverUrl);

  /// Same, for a server address (used by first-run setup, before settings exist).
  static Future<String?> tokenFor(String serverUrl) async {
    final t = await Secrets.serverToken();
    if (t != null) return t;
    // A plain Kokoro server (or no network): do not ask again for a while.
    final f = _failedAt;
    if (f != null && DateTime.now().difference(f) < const Duration(minutes: 5)) return null;
    return _registering ??= _register(serverUrl.replaceAll(RegExp(r'/+$'), '')).whenComplete(() => _registering = null);
  }

  static Future<String?> _register(String serverUrl) async {
    try {
      final dio = Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 20),
        validateStatus: (_) => true,
      ));
      final r = await dio.post<dynamic>(
        '$serverUrl/api/v1/register',
        data: {'name': 'Kikiyomu ${Platform.operatingSystem}', 'app': 'bookheaven'},
      );
      if (r.statusCode != 201 && r.statusCode != 200) {
        _failedAt = DateTime.now();
        DebugLog.info('server', 'Registration refused: HTTP ${r.statusCode}');
        return null;
      }
      var d = r.data;
      if (d is String) d = jsonDecode(d);
      final tok = (d as Map)['token'] as String?;
      if (tok == null || tok.isEmpty) {
        _failedAt = DateTime.now();
        return null;
      }
      await Secrets.setServerToken(tok);
      await SecretStore.write(_autoKey, '1');
      _failedAt = null;
      DebugLog.info('server', 'Registered with ${Uri.tryParse(serverUrl)?.host}');
      return tok;
    } catch (e) {
      _failedAt = DateTime.now();
      DebugLog.info('server', 'Registration failed: $e');
      return null;
    }
  }

  /// The server rejected the token (revoked, wrong, or the server's database
  /// was reset). Any token is dropped, typed ones too (a token the server
  /// refuses is useless), so the next request registers a new one.
  static Future<void> rejected() async {
    await Secrets.setServerToken(null);
    await SecretStore.write(_autoKey, null);
    _failedAt = null;
  }

  /// Drops the token only when Kikiyomu Server itself said it does not know
  /// it. A 401/403 from a captive portal, hotel/carrier proxy or CDN after a
  /// network change is not the server's verdict and must not cost the token.
  static Future<bool> refused(int? code, dynamic data) async {
    var body = '';
    try {
      body = data is List<int> ? utf8.decode(data, allowMalformed: true) : '$data';
    } catch (_) {}
    final t = await Secrets.serverToken();
    final ours = code == 401 && body.contains('Missing or unknown device token');
    DebugLog.info('server',
        'HTTP $code, token ${t == null ? 'none' : '${t.substring(0, t.length < 6 ? t.length : 6)}… (${await isAuto() ? 'auto' : 'typed'})'}, '
        '${ours ? 'server does not know it: dropped, will register again' : 'not the server\'s verdict: token kept'}; body: ${body.length > 160 ? body.substring(0, 160) : body}');
    if (!ours) return false;
    await rejected();
    return true;
  }

  /// The token in use was made by the app itself (limits apply).
  static Future<bool> isAuto() async => await SecretStore.read(_autoKey) == '1';

  /// Forget a pasted token and go back to the app's own token (registered
  /// again on the next request).
  static Future<void> useAutomatic() async {
    await Secrets.setServerToken(null);
    await SecretStore.write(_autoKey, null);
    _failedAt = null;
  }

  /// Marks the stored token as the app's own again (undoing a failed paste).
  static Future<void> markAuto() => SecretStore.write(_autoKey, '1');

  /// A token was typed in Settings: it is the user's, never dropped.
  static Future<void> manualTokenSet() => SecretStore.write(_autoKey, null);

  /// Another server address. The token is kept: the LAN address and the public
  /// one are the same server, and a really different server answers 401, which
  /// makes the app register there by itself.
  static Future<void> serverChanged() async {}
}
