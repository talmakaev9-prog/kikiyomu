import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// App-wide debug log.
///
/// Catches every error Flutter reports (build errors, async errors, isolate
/// errors), everything sent to debugPrint (reader WebView console included),
/// and freezes of the UI thread or the Android main thread. Lines are kept in
/// memory and appended to a file in app-private storage, so the log of a
/// session that froze or was force-closed can still be copied after restart
/// (Settings → Debug log, or the bug button).
class DebugLog {
  DebugLog._();

  static const _maxLines = 3000;
  static const _maxFileBytes = 768 * 1024;

  static final List<String> _lines = [];
  static final ValueNotifier<int> changes = ValueNotifier(0);
  static final ValueNotifier<int> errorCount = ValueNotifier(0);
  // Written synchronously, so the last lines before a freeze or a killed process are on disk.
  static RandomAccessFile? _sink;
  static String? _path;
  static String _previous = '';
  static bool _started = false;
  static DebugPrintCallback? _origDebugPrint;

  /// Log of the previous app session (useful after a freeze / force close).
  static String get previousSession => _previous;

  static List<String> get lines => List.unmodifiable(_lines);

  /// Call first thing in main(), after WidgetsFlutterBinding.ensureInitialized().
  static Future<void> init() async {
    if (_started) return;
    _started = true;

    _origDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) _add('log', message);
      _origDebugPrint?.call(message, wrapWidth: wrapWidth);
    };

    final prevOnError = FlutterError.onError;
    FlutterError.onError = (details) {
      error('flutter', details.exception, details.stack, context: details.context?.toString());
      prevOnError?.call(details);
    };
    WidgetsBinding.instance.platformDispatcher.onError = (e, st) {
      error('async', e, st);
      return true;
    };
    final errPort = RawReceivePort((dynamic pair) {
      final list = pair as List;
      error('isolate', list.first, StackTrace.fromString('${list.last}'));
    });
    Isolate.current.addErrorListener(errPort.sendPort);

    // Release builds show a blank grey/white box when a screen throws while
    // building. Show the error instead, with a Copy button.
    ErrorWidget.builder = (details) => _ErrorBox(details: details);

    try {
      final dir = await getApplicationSupportDirectory();
      _path = p.join(dir.path, 'debug_log.txt');
      final f = File(_path!);
      final prev = File(p.join(dir.path, 'debug_log.prev.txt'));
      if (await f.exists()) {
        if (await prev.exists()) await prev.delete();
        await f.rename(prev.path);
      }
      if (await prev.exists()) {
        _previous = await prev.readAsString();
        if (_previous.length > 200000) _previous = _previous.substring(_previous.length - 200000);
      }
      _sink = File(_path!).openSync(mode: FileMode.append);
      _sink!.writeStringSync(_lines.map((l) => '$l\n').join());
    } catch (e) {
      _add('debug', 'Could not open log file: $e');
    }

    info('app', 'Started. ${Platform.operatingSystem} ${Platform.operatingSystemVersion}, Dart ${Platform.version.split(' ').first}');
    _startWatchdogs();
  }

  static void info(String tag, String message) => _add(tag, message);

  static void error(String tag, Object? e, StackTrace? st, {String? context}) {
    errorCount.value++;
    final b = StringBuffer('ERROR ');
    if (context != null && context.isNotEmpty) b.write('($context) ');
    b.write(e);
    if (st != null) {
      final frames = st.toString().split('\n').where((l) => l.trim().isNotEmpty).take(25).join('\n    ');
      if (frames.isNotEmpty) b.write('\n    $frames');
    }
    _add(tag, b.toString());
  }

  static void _add(String tag, String message) {
    final t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final ts = '${two(t.hour)}:${two(t.minute)}:${two(t.second)}.${t.millisecond.toString().padLeft(3, '0')}';
    final line = '$ts [$tag] $message';
    _lines.add(line);
    if (_lines.length > _maxLines) _lines.removeRange(0, _lines.length - _maxLines);
    try {
      _sink?.writeStringSync('$line\n');
    } catch (_) {}
    // Notify after the current frame, so logging during a build is safe.
    scheduleMicrotask(() => changes.value++);
    _maybeRotate();
  }

  static int _writesSinceCheck = 0;
  static void _maybeRotate() {
    if (++_writesSinceCheck < 200 || _path == null) return;
    _writesSinceCheck = 0;
    try {
      final f = File(_path!);
      if (f.existsSync() && f.lengthSync() > _maxFileBytes) {
        _sink?.closeSync();
        f.writeAsStringSync('${_lines.join('\n')}\n');
        _sink = f.openSync(mode: FileMode.append);
      }
    } catch (_) {}
  }

  /// Flush to disk now (e.g. when the app goes to the background).
  static Future<void> flush() async {
    try {
      _sink?.flushSync();
    } catch (_) {}
  }

  static void clear() {
    _lines.clear();
    errorCount.value = 0;
    changes.value++;
  }

  /// Everything, ready to paste into a bug report.
  static String exportText({bool includePrevious = true}) {
    final b = StringBuffer()
      ..writeln('Kikiyomu debug log')
      ..writeln('Exported ${DateTime.now().toIso8601String()}')
      ..writeln('${Platform.operatingSystem} ${Platform.operatingSystemVersion}')
      ..writeln('Errors this session: ${errorCount.value}')
      ..writeln()
      ..writeln('===== This session =====')
      ..writeln(_lines.join('\n'));
    if (includePrevious && _previous.trim().isNotEmpty) {
      b
        ..writeln()
        ..writeln('===== Previous session =====')
        ..writeln(_previous.trim());
    }
    return b.toString();
  }

  static Future<void> copyToClipboard({bool includePrevious = true}) =>
      Clipboard.setData(ClipboardData(text: exportText(includePrevious: includePrevious)));

  // --------------------------------------------------------------- watchdogs

  /// Platform-thread ping, set by the app once the native bridge is ready.
  static Future<void> Function()? platformPing;

  static void _startWatchdogs() {
    // 1. Dart UI isolate blocked: a 500 ms timer that fires late.
    var last = DateTime.now();
    Timer.periodic(const Duration(milliseconds: 500), (_) {
      final now = DateTime.now();
      final gap = now.difference(last).inMilliseconds - 500;
      last = now;
      if (gap > 1500) _add('freeze', 'UI isolate was blocked for ${gap} ms');
    });

    // 2. Android main thread blocked: method-channel round trip.
    var pinging = false;
    Timer.periodic(const Duration(seconds: 5), (_) async {
      final ping = platformPing;
      if (ping == null || pinging) return;
      pinging = true;
      final sw = Stopwatch()..start();
      try {
        await ping().timeout(const Duration(seconds: 30));
        if (sw.elapsedMilliseconds > 2000) {
          _add('freeze', 'Android main thread answered after ${sw.elapsedMilliseconds} ms');
        }
      } on TimeoutException {
        _add('freeze', 'Android main thread did not answer for 30 s');
      } catch (_) {
      } finally {
        pinging = false;
      }
    });

    // 3. Very slow frames.
    SchedulerBinding.instance.addTimingsCallback((timings) {
      for (final t in timings) {
        final build = t.buildDuration.inMilliseconds;
        final raster = t.rasterDuration.inMilliseconds;
        if (build > 700 || raster > 700) _add('frame', 'Slow frame: build ${build} ms, raster ${raster} ms');
      }
    });
  }
}

/// Replaces Flutter's blank release-mode error box.
class _ErrorBox extends StatelessWidget {
  const _ErrorBox({required this.details});
  final FlutterErrorDetails details;

  @override
  Widget build(BuildContext context) {
    final stack = (details.stack?.toString() ?? '').split('\n').where((l) => l.trim().isNotEmpty).take(12).join('\n');
    return Directionality(
      textDirection: TextDirection.ltr,
      child: DefaultTextStyle(
        style: const TextStyle(color: Color(0xFF3B0A0A), fontSize: 13, decoration: TextDecoration.none),
        child: ClipRect(
          child: Container(
            color: const Color(0xFFFFEDED),
            padding: const EdgeInsets.fromLTRB(16, 40, 16, 16),
            child: SingleChildScrollView(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                const Text('This screen crashed', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                const SizedBox(height: 8),
                Text(details.exceptionAsString()),
                const SizedBox(height: 8),
                Text(stack, style: const TextStyle(fontSize: 11, fontFamily: 'monospace')),
                const SizedBox(height: 16),
                GestureDetector(
                  onTap: () => DebugLog.copyToClipboard(),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                    decoration: BoxDecoration(color: const Color(0xFF8C1D18), borderRadius: BorderRadius.circular(20)),
                    child: const Text('Copy error and debug log', style: TextStyle(color: Color(0xFFFFFFFF), fontSize: 14)),
                  ),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
