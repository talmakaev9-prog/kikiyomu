import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'audio/audio_library.dart';
import 'audio/player_service.dart';
import 'background/background.dart';
import 'backup/backup_service.dart';
import 'core/cover_thumbs.dart';
import 'core/db.dart';
import 'core/debug_log.dart';
import 'core/paths.dart';
import 'core/settings.dart';
import 'dict/dictionary_service.dart';
import 'import/importer.dart';
import 'library/library_service.dart';
import 'reader/local_server.dart';
import 'tts/model_manager.dart';
import 'tts/providers/registry.dart';
import 'tts/scheduler.dart';
import 'tts/server_builds.dart';
import 'tts/voices.dart';
import 'web/downloader.dart';

/// Everything the app needs once a library folder is open.
class AppServices with WidgetsBindingObserver {
  AppServices._(this.paths, this.settings, this.db);

  /// An open library without the player, local server or background jobs.
  @visibleForTesting
  AppServices.forTest(this.paths, this.settings, this.db);

  static AppServices? _instance;
  static AppServices get I => _instance!;
  static bool get ready => _instance != null;

  final LibraryPaths paths;
  final AppSettings settings;
  Db db;

  late final LibraryService library = LibraryService(this);
  late final Importer importer = Importer(this);
  late final AudioLibrary audio = AudioLibrary(this);
  late final DictionaryService dict = DictionaryService(this);
  late final VoiceProfiles voices = VoiceProfiles(this);
  late final ModelManager models = ModelManager(this);
  late final StoryDownloader downloader = StoryDownloader(this);
  late final TtsScheduler tts = TtsScheduler(this);
  late final ServerBuilds serverBuilds = ServerBuilds(this);
  late final ProviderRegistry providers = ProviderRegistry(this);
  late final BackupService backup = BackupService(this);
  late LocalServer server;

  /// Set once the library has been moved to another folder: this running app
  /// still points at the old folder, so it must not write there any more.
  bool libraryMoved = false;
  late PlayerService player;

  static Future<AppServices> boot(String root) async {
    final paths = LibraryPaths(root);
    await paths.ensure();
    CoverThumbs.init(paths);
    final settings = await AppSettings.load(root);
    var db = await Db.open();

    // The live DB belongs to one library folder. If it was used with another
    // folder (or is new), take the folder's mirror if it has one.
    final owner = db.kvGet('library_root');
    if (owner != root) {
      final mirror = File(paths.dbMirror);
      if (owner == null && db.scalar('SELECT COUNT(*) FROM books') != 0) {
        // Existing data with no owner recorded: keep it.
      } else if (await mirror.exists()) {
        db = await Db.replaceWith(db, mirror.path);
      } else if (owner != null) {
        db = await Db.resetFresh(db);
      }
      db.kvSet('library_root', root);
    }
    db.mirrorPath = paths.dbMirror;
    await File(paths.schemaVersion).writeAsString('$kSchemaVersion');

    final app = AppServices._(paths, settings, db);
    _instance = app;
    WidgetsBinding.instance.addObserver(app);

    app.server = await LocalServer.start(app);
    app.player = await PlayerService.init(app);
    app.voices.ensureDefaults();
    app.voices.ensureLanguageDefaults();
    app.voices.ensureStarterProfiles();
    unawaited(app.tts.start());
    app.serverBuilds.start();
    unawaited(app.downloader.start());
    unawaited(Background.configure(settings));
    final active = db.scalar("SELECT COUNT(*) FROM tts_jobs WHERE status IN ('queued','running','waiting','paused_timeout')");
    DebugLog.info('app', 'Library opened: $root. Audiobook jobs waiting or running: $active');
    return app;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      DebugLog.info('app', 'Lifecycle: ${state.name}');
      unawaited(DebugLog.flush());
      if (libraryMoved) return;
      unawaited(db.mirrorNow());
      unawaited(settings.save());
      player.savePosition();
    }
    if (state == AppLifecycleState.resumed && !libraryMoved) {
      tts.onAppResumed();
      serverBuilds.onAppResumed();
      downloader.checkDueUpdates();
    }
  }

  /// Library folder was changed in Settings: mirror, then point at the new one.
  Future<void> switchLibrary(String newRoot) async {
    await db.mirrorNow();
    await LibraryPointer.write(newRoot);
  }

  void log(Object o) => DebugLog.info('app', '$o');
}
