import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'secret_store.dart';

const kDefaultServer = 'https://tts.sutekihost.com';

/// Where the library lives. Stored in app-private storage, because it must be
/// known before the library folder can be opened.
class LibraryPointer {
  static Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File(p.join(dir.path, 'pointer.json'));
  }

  static Future<String?> read() async {
    final f = await _file();
    if (!await f.exists()) return null;
    // iOS: the library is always Documents/Kikiyomu, and the app's container
    // path can change when the app is updated, so a stored path would go stale.
    if (Platform.isIOS) return p.join((await getApplicationDocumentsDirectory()).path, 'Kikiyomu');
    try {
      final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return m['libraryPath'] as String?;
    } catch (_) {
      return null;
    }
  }

  static Future<void> write(String path) async {
    final f = await _file();
    await f.writeAsString(jsonEncode({'libraryPath': path}));
  }
}

/// Settings stored in <Library>/.bookheaven/settings.json (so they travel with
/// the library). Secrets (server token, site cookies) are never stored here.
class AppSettings extends ChangeNotifier {
  AppSettings._(this._file, this._data);

  final File _file;
  final Map<String, dynamic> _data;
  Timer? _saveTimer;

  static const Map<String, dynamic> defaults = {
    'serverUrl': kDefaultServer,
    'remoteParallel': 1,
    'localWorkers': 1,
    'localThreads': 4,
    // Desktop only (Windows, Linux); the phone keeps localWorkers/localThreads and one book at a time.
    'localDevice': 'cpu', // cpu | gpu (CUDA)
    'localCores': 0, // cores Kokoro may use; 0 = not set yet
    'desktopWorkers': 1,
    'desktopThreads': 4,
    'booksAtOnce': 1, // audiobooks generated at the same time
    'engineEn': 'pocket-local', // or 'kokoro-remote'
    'engineJa': 'kokoro-remote',
    'engineZh': 'kokoro-remote',
    'offlineFallback': true,
    'kokoroLocalJa': false,
    'sentencePauseMs': 250,
    'paragraphPauseMs': 600,
    'chapterPauseMs': 1500,
    'bitrateKbps': 64,
    'chunkChars': 300,
    'readAlongWords': false,
    'normalizeEn': true,
    'normalizeJa': true,
    'normalizeZh': true,
    'batteryMinPercent': 20,
    'onlyWhileCharging': false,
    'thermalThrottle': true,
    'appTheme': 'system',
    'readerTheme': 'light',
    'pdfSpread': 'auto', // auto | single | double (two-page spread on wide screens)
    'pdfFlow': 'paged', // paged (one page per screen) | scroll (continuous column)
    'readerFont': 'serif',
    'readerFontSize': 100,
    'readerLineHeight': 1.5,
    'readerMargin': 6,
    'readerFlow': 'paginated',
    'readerJustify': true,
    'readerHyphenate': true,
    'readerVerticalJa': true,
    'pageTurnHaptics': false,
    'skipForwardSec': 30,
    'skipBackSec': 15,
    'playbackSpeed': 1.0,
    'bookSpeed': <String, dynamic>{}, // book id -> speed; books without one use playbackSpeed
    'ao3Adult': false,
    'syosetuAdult': false,
    'includeAuthorNotes': false,
    'speakAuthorNotes': false,
    'updateChecks': true,
    'updateIntervalHours': 24,
    'updateWifiOnly': true,
    'autoGenCondition': 'wifi_charging', // wifi_charging | server_only | always
    'onlineLookup': false,
    'backupIncludeStories': true,
    'deleteChunkCache': true,
    'serverKeepCopy': false, // keep server builds on the server until they expire (48 h)
    'userFonts': <String>[],
    'voiceForLang': <String, dynamic>{}, // lang -> voice profile id
    'localBenchmark': <String, dynamic>{},
    'readerEngine': 'native', // native (Flutter text) | web (foliate-js WebView)
    'readerDisplayMode': 'hybrid', // hybrid | texture | snapshot (see ReaderScreen)
    'debugButton': true, // floating bug button that opens the debug log
    'tutorialSeen': false,
    'libraryGrid': true,
    'librarySort': 'recent', // recent | title | author | added
  };

  static Future<AppSettings> load(String libraryRoot) async {
    final f = File(p.join(libraryRoot, '.bookheaven', 'settings.json'));
    Map<String, dynamic> data = {};
    if (await f.exists()) {
      try {
        data = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      } catch (_) {}
    }
    return AppSettings._(f, data);
  }

  T get<T>(String key) {
    final v = _data.containsKey(key) ? _data[key] : defaults[key];
    if (T == double && v is num) return v.toDouble() as T;
    if (T == int && v is num) return v.toInt() as T;
    return v as T;
  }

  void set(String key, Object? value) {
    _data[key] = value;
    notifyListeners();
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), save);
  }

  Map<String, dynamic> toJson() => {...defaults, ..._data};

  Future<void> save() async {
    _saveTimer?.cancel();
    await _file.parent.create(recursive: true);
    // Unique name: two saves can overlap (debounced save + app closing).
    final tmp = File('${_file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert(_data));
    await tmp.rename(_file.path);
  }

  Future<void> replaceAll(Map<String, dynamic> data) async {
    _data
      ..clear()
      ..addAll(data);
    notifyListeners();
    await save();
  }

  // Convenience getters used across the app.
  String get serverUrl => get<String>('serverUrl').replaceAll(RegExp(r'/+$'), '');
  int get sentencePauseMs => get<int>('sentencePauseMs');
  int get paragraphPauseMs => get<int>('paragraphPauseMs');
  int get chapterPauseMs => get<int>('chapterPauseMs');

  String engineFor(String lang) => switch (lang) {
        'en' => get<String>('engineEn'),
        'ja' => get<String>('engineJa'),
        'zh' => get<String>('engineZh'),
        _ => 'none',
      };
}

/// Secrets live in Android Keystore-backed storage (iOS: Keychain), see SecretStore.
class Secrets {
  static const _tokenKey = 'tts_token';
  static String? _cachedToken;
  static bool _loaded = false;

  static Future<String?> serverToken() async {
    if (_loaded) return _cachedToken;
    _cachedToken = await SecretStore.read(_tokenKey);
    _loaded = true;
    return _cachedToken;
  }

  static Future<void> setServerToken(String? token) async {
    final t = (token == null || token.trim().isEmpty) ? null : token.trim();
    await SecretStore.write(_tokenKey, t);
    _cachedToken = t;
    _loaded = true;
  }

  static Future<String?> siteCookies(String site) => SecretStore.read('cookies_$site');
  static Future<void> setSiteCookies(String site, String? cookies) => SecretStore.write('cookies_$site', cookies);

  /// API key of a TTS provider the user added.
  static Future<String?> providerKey(int providerRow) => SecretStore.read('tts_provider_$providerRow');
  static Future<void> setProviderKey(int providerRow, String? key) =>
      SecretStore.write('tts_provider_$providerRow', (key == null || key.trim().isEmpty) ? null : key.trim());
}
