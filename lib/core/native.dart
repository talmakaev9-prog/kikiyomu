import 'dart:async';

import 'package:flutter/services.dart';

/// Google Play build (`--dart-define=PLAY=true`): no "All files access", the
/// library lives in the app's own storage. The same flag makes
/// android/app/build.gradle.kts drop the permissions from the manifest.
const kPlayBuild = bool.fromEnvironment('PLAY');

/// Dart side of android/.../NativeBridge.kt. Everything platform-specific goes
/// through here so an iOS implementation can be added behind the same calls.
class Native {
  Native._();
  static const _ch = MethodChannel('bookheaven/native');

  static final _shareCtrl = StreamController<SharePayload>.broadcast();
  static final _timeoutCtrl = StreamController<void>.broadcast();

  /// Links or files shared to the app while it is running.
  static Stream<SharePayload> get shares => _shareCtrl.stream;

  /// Android stopped the generation service (6-hour foreground limit).
  static Stream<void> get generationTimeouts => _timeoutCtrl.stream;

  static void init() {
    _ch.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'share':
          final p = SharePayload.fromMap(call.arguments);
          // Cold start: nobody listens until the library is open. Leave it
          // pending on the platform side for initialShare().
          if (p == null || !_shareCtrl.hasListener) return null;
          _shareCtrl.add(p);
          await _ch.invokeMethod('clearShare');
          return null;
        case 'generationTimeout':
          _timeoutCtrl.add(null);
          return null;
      }
      return null;
    });
  }

  static Future<SharePayload?> initialShare() async {
    final m = await _ch.invokeMethod('getInitialShare');
    return SharePayload.fromMap(m);
  }

  /// Opens the system document picker; files are copied into the app cache and
  /// their local paths returned.
  static Future<List<String>> pickFiles({List<String> mimeTypes = const ['*/*'], bool multiple = true}) async {
    final r = await _ch.invokeMethod('pickFiles', {'mimeTypes': mimeTypes, 'multiple': multiple});
    if (r == null) return const [];
    return (r as List).cast<String>();
  }

  /// Returns (path, uri). path is null for folders that are not on local storage.
  static Future<({String? path, String uri})?> pickFolder() async {
    final r = await _ch.invokeMethod('pickFolder');
    if (r == null) return null;
    final m = Map<String, dynamic>.from(r as Map);
    return (path: m['path'] as String?, uri: m['uri'] as String);
  }

  /// "Save as" dialog; copies [sourcePath] to the chosen location.
  static Future<bool> saveFile(String sourcePath, String name, {String mimeType = 'application/octet-stream'}) async {
    final r = await _ch.invokeMethod('saveFile', {'sourcePath': sourcePath, 'name': name, 'mimeType': mimeType});
    return r == true;
  }

  static Future<bool> hasAllFilesAccess() async => (await _ch.invokeMethod('hasAllFilesAccess')) == true;
  static Future<bool> requestAllFilesAccess() async => (await _ch.invokeMethod('requestAllFilesAccess')) == true;
  static Future<bool> requestNotificationPermission() async =>
      (await _ch.invokeMethod('requestNotificationPermission')) == true;
  static Future<bool> isIgnoringBatteryOptimizations() async =>
      (await _ch.invokeMethod('isIgnoringBatteryOptimizations')) == true;
  static Future<bool> requestIgnoreBatteryOptimizations() async =>
      (await _ch.invokeMethod('requestIgnoreBatteryOptimizations')) == true;

  static Future<void> secureSet(String key, String? value) =>
      _ch.invokeMethod('secureSet', {'key': key, 'value': value});
  static Future<String?> secureGet(String key) async => await _ch.invokeMethod('secureGet', {'key': key}) as String?;

  /// PCM s16le -> ADTS AAC file. Returns (frames, durationMs).
  static Future<({int frames, int durationMs})> encodeAac({
    required String pcmPath,
    required String outPath,
    int sampleRate = 24000,
    int channels = 1,
    int bitrate = 64000,
  }) async {
    final r = await _ch.invokeMethod('encodeAac', {
      'pcmPath': pcmPath,
      'outPath': outPath,
      'sampleRate': sampleRate,
      'channels': channels,
      'bitrate': bitrate,
    });
    final m = Map<String, dynamic>.from(r as Map);
    return (frames: (m['frames'] as num).toInt(), durationMs: (m['durationMs'] as num).toInt());
  }

  /// Decodes a compressed audio file (MP3, Opus, AAC, FLAC…) with Android's
  /// MediaCodec into 16-bit PCM at [outPath] (interleaved when stereo).
  static Future<({int sampleRate, int channels})> decodeAudio(String inPath, String outPath) async {
    final m = await _ch.invokeMapMethod<String, dynamic>('decodeAudio', {'inPath': inPath, 'outPath': outPath});
    return (sampleRate: (m?['sampleRate'] as num?)?.toInt() ?? 24000, channels: (m?['channels'] as num?)?.toInt() ?? 1);
  }

  static Future<void> startGenerationService(String title, String text) =>
      _ch.invokeMethod('startGenerationService', {'title': title, 'text': text});
  static Future<void> updateGenerationService(String title, String text, int progress, int max) =>
      _ch.invokeMethod('updateGenerationService', {'title': title, 'text': text, 'progress': progress, 'max': max});
  static Future<void> stopGenerationService() => _ch.invokeMethod('stopGenerationService');
  static Future<void> notify(String title, String text) => _ch.invokeMethod('notify', {'title': title, 'text': text});

  static Future<DeviceStatus> deviceStatus() async {
    try {
      final m = Map<String, dynamic>.from(await _ch.invokeMethod('deviceStatus') as Map);
      return DeviceStatus(
        thermal: (m['thermal'] as num).toInt(),
        battery: (m['battery'] as num).toInt(),
        charging: m['charging'] == true,
      );
    } catch (_) {
      return const DeviceStatus(thermal: 0, battery: 100, charging: true);
    }
  }

  static Future<bool> processText(String text) async => (await _ch.invokeMethod('processText', {'text': text})) == true;
  static Future<bool> openUrl(String url) async => (await _ch.invokeMethod('openUrl', {'url': url})) == true;
  /// 0..1, or negative for the system brightness.
  static Future<void> setBrightness(double v) => _ch.invokeMethod('setBrightness', {'value': v});

  /// Cheap round trip to the Android main thread (used to detect freezes).
  static Future<void> ping() => _ch.invokeMethod('hasAllFilesAccess');

  static Future<String> storageRoot() async => (await _ch.invokeMethod('storageRoot')) as String;
}

class DeviceStatus {
  const DeviceStatus({required this.thermal, required this.battery, required this.charging});

  /// PowerManager.THERMAL_STATUS_*: 0 none … 3 severe, 4 critical.
  final int thermal;
  final int battery;
  final bool charging;
}

class SharePayload {
  SharePayload({this.text, this.paths = const []});
  final String? text;
  final List<String> paths;

  static SharePayload? fromMap(dynamic m) {
    if (m == null) return null;
    final map = Map<String, dynamic>.from(m as Map);
    final paths = (map['paths'] as List?)?.cast<String>() ?? const <String>[];
    return SharePayload(text: map['text'] as String?, paths: paths);
  }

  /// First http(s) URL in the shared text.
  Uri? get url {
    final t = text;
    if (t == null) return null;
    final m = RegExp(r'https?://[^\s<>"]+').firstMatch(t);
    return m == null ? null : Uri.tryParse(m.group(0)!);
  }
}
