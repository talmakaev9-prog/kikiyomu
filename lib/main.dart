import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pdfrx/pdfrx.dart';

import 'app_state.dart';
import 'core/debug_log.dart';
import 'core/native.dart';
import 'core/settings.dart';
import 'ui/add_story_sheet.dart';
import 'ui/debug_log_screen.dart';
import 'ui/first_run.dart';
import 'ui/shell.dart';
import 'ui/theme.dart';
import 'ui/widgets.dart';

final navigatorKey = GlobalKey<NavigatorState>();
final messengerKey = GlobalKey<ScaffoldMessengerState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Library covers: room for a few hundred decoded thumbnails, so scrolling
  // back up a large library never re-decodes from disk.
  PaintingBinding.instance.imageCache
    ..maximumSize = 600
    ..maximumSizeBytes = 160 << 20;
  await DebugLog.init();
  Native.init();
  DebugLog.platformPing = Native.ping;
  // pdfrx: required because PDFs are opened through the document API (import,
  // audiobook text) before any PDF widget is built.
  try {
    await pdfrxFlutterInitialize();
  } catch (e, st) {
    DebugLog.error('pdf', 'PDFium init failed: $e', st);
  }
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  runApp(const KikiyomuApp());
}

/// The root widget, on the phone and on the desktop (../desktop).
class KikiyomuApp extends StatefulWidget {
  const KikiyomuApp({super.key, this.home = const AppShell(), this.adjustTheme});

  /// Shown once a library is open.
  final Widget home;
  final ThemeData Function(ThemeData)? adjustTheme;

  @override
  State<KikiyomuApp> createState() => _KikiyomuAppState();
}

class _KikiyomuAppState extends State<KikiyomuApp> {
  _Phase _phase = _Phase.loading;
  String? _error;
  StreamSubscription<SharePayload>? _shareSub;
  int? _lastShare;
  DateTime _lastShareAt = DateTime(0);

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _shareSub?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    if (AppServices.ready) {
      setState(() => _phase = _Phase.ready);
      return;
    }
    final root = await LibraryPointer.read();
    if (root == null || !await Directory(root).exists() || (!kPlayBuild && !await Native.hasAllFilesAccess())) {
      setState(() => _phase = _Phase.firstRun);
      return;
    }
    await _boot(root);
  }

  Future<void> _boot(String root) async {
    setState(() => _phase = _Phase.loading);
    try {
      await AppServices.boot(root);
      AppServices.I.settings.addListener(() {
        if (mounted) setState(() {});
      });
      setState(() => _phase = _Phase.ready);
      _listenShares();
    } catch (e, st) {
      DebugLog.error('boot', e, st);
      setState(() {
        _error = '$e';
        _phase = _Phase.error;
      });
    }
  }

  void _listenShares() {
    _shareSub = Native.shares.listen(_handleShare);
    Native.initialShare().then((s) {
      if (s != null) _handleShare(s);
    });
  }

  Future<void> _handleShare(SharePayload s) async {
    // Android can deliver one share twice; on the desktop a second drop of the same file is a new action.
    final desktop = Platform.isWindows || Platform.isLinux;
    final key = Object.hash(s.text, Object.hashAll(s.paths));
    final now = DateTime.now();
    if (!desktop && key == _lastShare && now.difference(_lastShareAt) < const Duration(seconds: 3)) return;
    _lastShare = key;
    _lastShareAt = now;
    final ctx = navigatorKey.currentContext;
    if (ctx == null) return;
    if (s.paths.isNotEmpty) {
      var added = 0;
      final errors = <String>[];
      for (final path in s.paths) {
        // A folder dropped on the desktop window is a folder audiobook (one MP3 per chapter).
        final importer = AppServices.I.importer;
        final r = desktop && FileSystemEntity.isDirectorySync(path) ? await importer.importMp3Folder(path) : await importer.importFile(path);
        if (r.book != null && !r.duplicate) added++;
        if (r.error != null) errors.add(r.error!);
      }
      messengerKey.currentState?.showSnackBar(SnackBar(
        content: Text(errors.isNotEmpty ? errors.join('\n') : (added > 0 ? 'Added $added to your library' : 'Already in your library')),
        duration: Duration(seconds: errors.isNotEmpty ? 8 : 3),
      ));
      return;
    }
    final url = s.url;
    if (url != null && ctx.mounted) await showAddStorySheet(ctx, initialUrl: url.toString());
  }

  @override
  Widget build(BuildContext context) {
    final setting = AppServices.ready ? AppServices.I.settings.get<String>('appTheme') : 'system';
    final (light, dark, mode) = themesFor(setting);
    Widget home;
    switch (_phase) {
      case _Phase.loading:
        home = const Scaffold(body: Center(child: CircularProgressIndicator()));
      case _Phase.firstRun:
        home = FirstRunScreen(onDone: _boot);
      case _Phase.error:
        home = Scaffold(
          body: EmptyState(
            icon: Icons.error_outline,
            title: 'Could not open the library',
            message: _error ?? '',
            action: Column(mainAxisSize: MainAxisSize.min, children: [
              FilledButton(onPressed: () => setState(() => _phase = _Phase.firstRun), child: const Text('Choose another folder')),
              TextButton(onPressed: () => DebugLog.copyToClipboard(), child: const Text('Copy debug log')),
            ]),
          ),
        );
      case _Phase.ready:
        home = widget.home;
    }
    final adjust = widget.adjustTheme ?? (ThemeData t) => t;
    return MaterialApp(
      title: 'Kikiyomu',
      navigatorKey: navigatorKey,
      scaffoldMessengerKey: messengerKey,
      debugShowCheckedModeBanner: false,
      theme: adjust(light),
      darkTheme: adjust(dark),
      themeMode: mode,
      home: home,
      builder: (context, child) {
        // Pitch Black: paint the Android navigation bar black too, so no
        // pixels stay lit below the app.
        final dark = Theme.of(context).brightness == Brightness.dark;
        final oled = setting == 'black' && dark;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark).copyWith(
            statusBarColor: Colors.transparent,
            systemNavigationBarColor: oled ? Colors.black : Colors.transparent,
            systemNavigationBarDividerColor: Colors.transparent,
          ),
          child: DebugButtonOverlay(navigatorKey: navigatorKey, child: child ?? const SizedBox.shrink()),
        );
      },
    );
  }
}

enum _Phase { loading, firstRun, ready, error }
