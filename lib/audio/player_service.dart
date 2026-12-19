import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../app_state.dart';
import '../core/cover_thumbs.dart';
import '../core/models.dart';

/// What is loaded in the player.
class NowPlaying {
  NowPlaying({required this.audiobook, required this.bookId, required this.title, required this.author, this.coverPath, required this.multiFile});
  final Audiobook audiobook;
  final int? bookId;
  final String title;
  final String author;
  final String? coverPath;
  final bool multiFile;
  List<AudioChapter> get chapters => audiobook.chapters;
}

/// One player and one progress table for imported and generated audiobooks.
/// audio_service gives lock-screen, notification and headset controls.
class PlayerService {
  PlayerService._(this.app, this._handler);

  final AppServices app;
  final _BhAudioHandler _handler;
  AudioPlayer get player => _handler.player;
  final AudioPlayer _preview = AudioPlayer();

  final ValueNotifier<NowPlaying?> nowPlaying = ValueNotifier(null);
  final ValueNotifier<int> chapterIndex = ValueNotifier(0);
  /// True while a timed sleep timer is set (see [sleepRemaining]).
  final ValueNotifier<bool> sleepOn = ValueNotifier(false);
  final ValueNotifier<bool> sleepEndOfChapter = ValueNotifier(false);

  Timer? _saveTimer;
  Timer? _sleepTimer;
  // The sleep countdown only runs while audio plays: _sleepEnd while playing,
  // _sleepLeft while paused.
  DateTime? _sleepEnd;
  Duration? _sleepLeft;
  DateTime? _pausedAt;
  StreamSubscription? _posSub;

  static Future<PlayerService> init(AppServices app) async {
    final player = AudioPlayer();
    // audio_service has no Windows or Linux side: the desktop app plays without system media controls.
    final handler = !(Platform.isAndroid || Platform.isIOS) ? _BhAudioHandler(player) : await AudioService.init(
      builder: () => _BhAudioHandler(player),
      config: AudioServiceConfig(
        androidNotificationChannelId: 'com.sutekihost.bookheaven.audio',
        androidNotificationChannelName: 'Playback',
        androidNotificationOngoing: true,
        androidStopForegroundOnPause: true,
        androidNotificationIcon: 'drawable/ic_stat_book',
        // Android Auto: covers as a grid, the two lists as rows, search on.
        androidBrowsableRootExtras: const {
          'android.media.browse.CONTENT_STYLE_SUPPORTED': true,
          'android.media.browse.CONTENT_STYLE_PLAYABLE_HINT': 2,
          'android.media.browse.CONTENT_STYLE_BROWSABLE_HINT': 1,
          'android.media.browse.SEARCH_SUPPORTED': true,
        },
        fastForwardInterval: Duration(seconds: app.settings.get<int>('skipForwardSec')),
        rewindInterval: Duration(seconds: app.settings.get<int>('skipBackSec')),
      ),
    );
    final s = PlayerService._(app, handler);
    handler.service = s;
    s._listen();
    return s;
  }

  void _listen() {
    player.playerStateStream.listen((st) {
      if (st.playing) {
        if (_sleepEnd == null) _armSleep();
      } else {
        _holdSleep();
        _pausedAt ??= DateTime.now();
        savePosition();
      }
      if (st.processingState == ProcessingState.completed) {
        savePosition();
        final b = nowPlaying.value?.bookId;
        if (b != null) app.library.setFinished(b, true);
      }
    });
    _posSub = player.positionStream.listen((_) => _updateChapter());
    player.currentIndexStream.listen((_) => _updateChapter());
    // A new file's length arrives after its index: refresh the bar outside the app.
    player.durationStream.listen((_) {
      final np = nowPlaying.value;
      if (np != null) _handler.updateChapterItem(np, chapterIndex.value);
    });
    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (player.playing) savePosition();
    });
  }

  void dispose() {
    _saveTimer?.cancel();
    _posSub?.cancel();
  }

  bool get isMultiFile => nowPlaying.value?.multiFile ?? false;

  /// Absolute position across the book (ms).
  int get absolutePositionMs {
    final np = nowPlaying.value;
    if (np == null) return 0;
    final pos = player.position.inMilliseconds;
    if (!np.multiFile) return pos;
    final idx = player.currentIndex ?? 0;
    var before = 0;
    for (var i = 0; i < idx && i < np.chapters.length; i++) {
      before += np.chapters[i].durationMs;
    }
    return before + pos;
  }

  /// The current chapter as (start, length) in book milliseconds, or the
  /// whole book without chapters. The in-app scrubber, the notification and
  /// Android Auto all show and seek within this span: a 20-hour bar is useless.
  (int, int) get chapterSpan {
    final np = nowPlaying.value;
    if (np == null) return (0, 0);
    final idx = chapterIndex.value;
    var start = 0, length = np.audiobook.durationMs;
    if (np.chapters.isNotEmpty && idx < np.chapters.length) {
      if (np.multiFile) {
        start = absolutePositionMs - player.position.inMilliseconds;
        length = player.duration?.inMilliseconds ?? np.chapters[idx].durationMs;
      } else {
        start = np.chapters[idx].startMs;
        length = np.chapters[idx].durationMs;
      }
    }
    if (length <= 0) length = player.duration?.inMilliseconds ?? 0;
    return (start, length);
  }

  int _chapterAt(int ms) {
    final np = nowPlaying.value;
    if (np == null || np.chapters.isEmpty) return 0;
    if (np.multiFile) return player.currentIndex ?? 0;
    var idx = 0;
    for (var i = 0; i < np.chapters.length; i++) {
      if (np.chapters[i].startMs <= ms) idx = i;
    }
    return idx;
  }

  void _updateChapter() {
    final np = nowPlaying.value;
    if (np == null) return;
    final idx = _chapterAt(player.position.inMilliseconds);
    if (idx != chapterIndex.value) {
      final prev = chapterIndex.value;
      chapterIndex.value = idx;
      savePosition();
      _handler.updateChapterItem(np, idx);
      if (sleepEndOfChapter.value && idx > prev) {
        sleepEndOfChapter.value = false;
        player.pause();
      }
    }
  }

  void savePosition() {
    final np = nowPlaying.value;
    if (np == null) return;
    final idx = isMultiFile ? (player.currentIndex ?? 0) : chapterIndex.value;
    app.audio.saveProgress(np.audiobook.id, idx, player.position.inMilliseconds);
  }

  Future<void> openAudiobook(Audiobook ab, {int? startAtMs, bool autoplay = true}) async {
    final book = ab.bookId == null ? null : app.library.bookById(ab.bookId!);
    final cover = ab.cover != null ? app.paths.abs(ab.cover!) : (book == null ? null : app.library.coverPath(book));
    final multi = multiFileFor(ab);
    final np = NowPlaying(
      audiobook: ab,
      bookId: ab.bookId,
      title: ab.title.isEmpty ? (book?.title ?? 'Audiobook') : ab.title,
      author: book?.author ?? '',
      coverPath: cover != null && File(cover).existsSync() ? cover : null,
      multiFile: multi,
    );
    final same = nowPlaying.value?.audiobook.id == ab.id && ab.id > 0 && player.audioSource != null;
    nowPlaying.value = np;
    if (book != null) app.library.markOpened(book.id);
    if (startAtMs != null) _pausedAt = null;
    final saved = app.audio.progress(ab.id);
    if (!same) {
      if (multi) {
        final sources = [
          for (final c in ab.chapters) AudioSource.file(app.paths.abs(c.file!), tag: c.title),
        ];
        var index = saved?.$1 ?? 0;
        var pos = saved?.$2 ?? 0;
        if (startAtMs != null) {
          (index, pos) = _splitAbsolute(ab, startAtMs);
        }
        await player.setAudioSources(sources, initialIndex: index.clamp(0, sources.length - 1).toInt(), initialPosition: Duration(milliseconds: pos));
      } else {
        final pos = startAtMs ?? saved?.$2 ?? 0;
        await player.setFilePath(app.paths.abs(ab.path), initialPosition: Duration(milliseconds: pos));
      }
    } else if (startAtMs != null) {
      await seekAbsolute(startAtMs);
    }
    await player.setSpeed(speedFor(np.bookId));
    chapterIndex.value = _chapterAt(player.position.inMilliseconds);
    _handler.setChapters(np);
    _handler.updateChapterItem(np, chapterIndex.value);
    if (autoplay) await play();
  }

  /// One file per chapter (MP3 folders, generation parts) rather than one
  /// file with chapter marks. Saved progress is per file for these.
  static bool multiFileFor(Audiobook ab) =>
      ab.chapters.isNotEmpty && ab.chapters.every((c) => c.file != null) && ab.chapters.length > 1 ||
      (ab.chapters.length == 1 && ab.chapters.first.file != null && !ab.path.toLowerCase().endsWith('.m4b'));

  /// Plays the chapters already encoded while a generation job is running.
  Future<void> openParts(Book book) async {
    final parts = app.tts.encodedParts(book.id);
    if (parts.isEmpty) return;
    final ab = Audiobook(
      id: -book.id,
      bookId: book.id,
      path: app.paths.rel(app.paths.partsDir(book.id)),
      title: book.title,
      durationMs: parts.fold(0, (a, c) => a + c.durationMs),
      chapters: parts,
      generated: true,
      cover: book.cover,
    );
    await openAudiobook(ab);
  }

  (int, int) _splitAbsolute(Audiobook ab, int ms) {
    var acc = 0;
    for (var i = 0; i < ab.chapters.length; i++) {
      final d = ab.chapters[i].durationMs;
      if (ms < acc + d || i == ab.chapters.length - 1) return (i, math.max(0, ms - acc));
      acc += d;
    }
    return (0, 0);
  }

  Future<void> seekAbsolute(int ms) async {
    final np = nowPlaying.value;
    if (np == null) return;
    _pausedAt = null; // a chosen spot is not rewound by smart resume
    if (np.multiFile) {
      final (i, pos) = _splitAbsolute(np.audiobook, ms);
      await player.seek(Duration(milliseconds: pos), index: i);
    } else {
      await player.seek(Duration(milliseconds: ms));
    }
  }

  Future<void> play() async {
    // Smart resume: rewind 2–10 s, scaled by how long the pause was.
    final pausedAt = _pausedAt;
    _pausedAt = null;
    if (pausedAt != null) {
      final minutes = DateTime.now().difference(pausedAt).inSeconds / 60.0;
      if (minutes > 0.1) {
        final back = (2 + math.log(1 + minutes) / math.ln2 * 1.3).clamp(2.0, 10.0);
        final target = player.position - Duration(milliseconds: (back * 1000).round());
        await player.seek(target.isNegative ? Duration.zero : target);
      }
    }
    unawaited(player.play());
  }

  Future<void> pause() async {
    await player.pause();
    savePosition();
  }

  Future<void> togglePlay() => player.playing ? pause() : play();

  Future<void> skip(int seconds) async {
    final np = nowPlaying.value;
    if (np == null) return;
    final target = absolutePositionMs + seconds * 1000;
    await seekAbsolute(target.clamp(0, math.max(0, np.audiobook.durationMs > 0 ? np.audiobook.durationMs : target)).toInt());
  }

  Future<void> goToChapter(int i) async {
    final np = nowPlaying.value;
    if (np == null || i < 0 || i >= np.chapters.length) return;
    _pausedAt = null;
    if (np.multiFile) {
      await player.seek(Duration.zero, index: i);
    } else {
      await player.seek(Duration(milliseconds: np.chapters[i].startMs));
    }
  }

  /// Each book keeps its own speed. A book never given one starts at the
  /// speed last picked for any book ('playbackSpeed').
  double speedFor(int? bookId) {
    final per = app.settings.get<Map<String, dynamic>>('bookSpeed');
    return (per['$bookId'] as num?)?.toDouble() ?? app.settings.get<double>('playbackSpeed');
  }

  Future<void> setSpeed(double v) async {
    final id = nowPlaying.value?.bookId;
    if (id != null) {
      app.settings.set('bookSpeed', {...app.settings.get<Map<String, dynamic>>('bookSpeed'), '$id': v});
    }
    app.settings.set('playbackSpeed', v);
    await player.setSpeed(v);
  }

  /// Time left on the sleep timer, or null when none is set.
  Duration? get sleepRemaining {
    final end = _sleepEnd;
    final left = end == null ? _sleepLeft : end.difference(DateTime.now());
    if (left == null) return null;
    return left.isNegative ? Duration.zero : left;
  }

  void setSleepTimer(Duration? d, {bool endOfChapter = false}) {
    _sleepTimer?.cancel();
    _sleepEnd = null;
    _sleepLeft = d;
    sleepEndOfChapter.value = endOfChapter;
    sleepOn.value = d != null;
    if (player.playing) _armSleep();
  }

  void _armSleep() {
    final left = _sleepLeft;
    if (left == null) return;
    _sleepEnd = DateTime.now().add(left);
    _sleepTimer = Timer(left, () {
      _sleepEnd = null;
      _sleepLeft = null;
      sleepOn.value = false;
      pause();
    });
  }

  // Paused: keep what is left instead of letting the clock run down.
  void _holdSleep() {
    final end = _sleepEnd;
    if (end == null) return;
    _sleepTimer?.cancel();
    _sleepEnd = null;
    final left = end.difference(DateTime.now());
    _sleepLeft = left.isNegative ? Duration.zero : left;
  }

  Future<void> stop() async {
    savePosition();
    await player.stop();
    nowPlaying.value = null;
  }

  // ---- Android Auto and other media browsers ----

  static const _carId = 'book:';

  /// Books that have audio. [recent]: started and not finished, most recent
  /// first; otherwise everything by title. [query] narrows by title/author.
  List<MediaItem> browseItems({required bool recent, String query = '', int limit = 200}) {
    final out = <MediaItem>[];
    for (final b in app.library.books(filter: 'audio', query: query, sort: recent ? 'recent' : 'title')) {
      final ab = app.audio.audiobookForBook(b.id);
      if (ab == null) continue;
      final saved = app.audio.progress(ab.id);
      if (recent && (b.finished || saved == null)) continue;
      out.add(_carItem(b, ab, saved));
      if (out.length >= limit) break;
    }
    return out;
  }

  MediaItem? browseItem(String mediaId) {
    final b = _bookFor(mediaId);
    final ab = b == null ? null : app.audio.audiobookForBook(b.id);
    return ab == null ? null : _carItem(b!, ab, app.audio.progress(ab.id));
  }

  Book? _bookFor(String mediaId) {
    final id = mediaId.startsWith(_carId) ? int.tryParse(mediaId.substring(_carId.length)) : null;
    return id == null ? null : app.library.bookById(id);
  }

  MediaItem _carItem(Book b, Audiobook ab, (int, int)? saved) {
    final abs = saved == null ? 0 : (multiFileFor(ab) ? _absFromSaved(ab, saved) : saved.$2);
    final done = b.finished ? 1.0 : (ab.durationMs > 0 ? (abs / ab.durationMs).clamp(0.0, 1.0) : 0.0);
    final cover = app.library.coverPath(b);
    return MediaItem(
      id: '$_carId${b.id}',
      title: b.title,
      artist: b.author,
      duration: ab.durationMs > 0 ? Duration(milliseconds: ab.durationMs) : null,
      artUri: cover == null ? null : _carArt(cover),
      extras: {
        // Android Auto draws a progress bar / "finished" tick on each book.
        'android.media.extra.PLAYBACK_STATUS': b.finished ? 2 : (saved == null ? 0 : 1),
        'androidx.media.MediaItem.Extras.COMPLETION_PERCENTAGE': done.toDouble(),
      },
    );
  }

  int _absFromSaved(Audiobook ab, (int, int) saved) {
    var ms = saved.$2;
    for (var i = 0; i < saved.$1 && i < ab.chapters.length; i++) {
      ms += ab.chapters[i].durationMs;
    }
    return ms;
  }

  /// Android Auto runs in another process and cannot open our files, so
  /// covers go through CoverProvider (Kotlin), which serves cover images only.
  /// The 320 px thumbnail when there is one; a car screen needs no more.
  static Uri _carArt(String cover) {
    final f = CoverThumbs.lookup(cover) ?? cover;
    return Uri(scheme: 'content', host: 'com.sutekihost.bookheaven.covers', path: '/c', queryParameters: {'p': f});
  }

  Future<void> playBook(String mediaId) async {
    final b = _bookFor(mediaId);
    final ab = b == null ? null : app.audio.audiobookForBook(b.id);
    if (ab != null) await openAudiobook(ab);
  }

  /// "Hey Google, play <book> on Kikiyomu". An empty query means "play
  /// something": the last book listened to.
  Future<void> playSearch(String query) async {
    var q = query.trim();
    var hits = browseItems(recent: q.isEmpty, query: q, limit: 1);
    // "dune by frank herbert": try the title part alone.
    if (hits.isEmpty && q.toLowerCase().contains(' by ')) {
      q = q.substring(0, q.toLowerCase().indexOf(' by '));
      hits = browseItems(recent: false, query: q, limit: 1);
    }
    if (hits.isEmpty && query.trim().isEmpty) hits = browseItems(recent: false, limit: 1);
    if (hits.isNotEmpty) await playBook(hits.first.id);
  }

  Future<void> playPreview(String path) async {
    if (player.playing) await pause();
    await _preview.setFilePath(path);
    await _preview.play();
  }
}

class _BhAudioHandler extends BaseAudioHandler with SeekHandler {
  _BhAudioHandler(this.player) {
    player.playbackEventStream.listen(_broadcast, onError: (Object e, StackTrace st) => debugPrint('player: $e'));
    player.playingStream.listen((_) => _broadcast(player.playbackEvent));
  }

  final AudioPlayer player;
  PlayerService? service;

  /// The now-playing item is the current chapter: its title shows under the
  /// book's in the car and on the lock screen, and its length is the bar's.
  void updateChapterItem(NowPlaying np, int chapter) {
    final ch = chapter < np.chapters.length ? np.chapters[chapter].title : '';
    final length = service?.chapterSpan.$2 ?? 0;
    mediaItem.add(MediaItem(
      // Same id as the book in the browse lists, so Auto marks it as playing.
      id: np.bookId != null ? 'book:${np.bookId}' : '${np.audiobook.id}',
      title: np.title,
      album: ch.isEmpty ? np.title : ch,
      artist: np.author,
      displayTitle: np.title,
      displaySubtitle: ch.isEmpty ? np.author : ch,
      duration: length > 0 ? Duration(milliseconds: length) : player.duration,
      artUri: np.coverPath == null ? null : Uri.file(np.coverPath!),
    ));
  }

  /// Chapters as the queue: Android Auto lists them behind its queue button.
  void setChapters(NowPlaying np) {
    queueTitle.add('Chapters');
    queue.add([
      for (var i = 0; i < np.chapters.length; i++)
        MediaItem(
          id: 'ch:$i',
          title: np.chapters[i].title.isEmpty ? 'Chapter ${i + 1}' : np.chapters[i].title,
          artist: np.title,
          duration: np.chapters[i].durationMs > 0 ? Duration(milliseconds: np.chapters[i].durationMs) : null,
        ),
    ]);
  }

  void _broadcast(PlaybackEvent e) {
    final playing = player.playing;
    playbackState.add(playbackState.value.copyWith(
      controls: [MediaControl.rewind, if (playing) MediaControl.pause else MediaControl.play, MediaControl.fastForward],
      systemActions: const {MediaAction.seek, MediaAction.seekForward, MediaAction.seekBackward},
      androidCompactActionIndices: const [0, 1, 2],
      processingState: const {
        ProcessingState.idle: AudioProcessingState.idle,
        ProcessingState.loading: AudioProcessingState.loading,
        ProcessingState.buffering: AudioProcessingState.buffering,
        ProcessingState.ready: AudioProcessingState.ready,
        ProcessingState.completed: AudioProcessingState.completed,
      }[player.processingState]!,
      playing: playing,
      // Position within the chapter, matching the chapter-long duration.
      updatePosition: Duration(milliseconds: _inChapterMs()),
      bufferedPosition: player.bufferedPosition,
      speed: player.speed,
      queueIndex: service?.chapterIndex.value ?? e.currentIndex,
    ));
  }

  int _inChapterMs() {
    final s = service;
    if (s == null || s.nowPlaying.value == null) return player.position.inMilliseconds;
    return math.max(0, s.absolutePositionMs - s.chapterSpan.$1);
  }

  @override
  Future<void> play() async => service?.play() ?? player.play();
  @override
  Future<void> pause() async => service?.pause() ?? player.pause();
  // Bars outside the app (notification, lock screen, car) are per chapter.
  @override
  Future<void> seek(Duration position) async {
    final s = service;
    if (s == null || s.nowPlaying.value == null) return player.seek(position);
    await s.seekAbsolute(s.chapterSpan.$1 + position.inMilliseconds);
  }
  @override
  Future<void> stop() async {
    service?.savePosition();
    await player.pause();
    await super.stop();
  }

  @override
  Future<void> fastForward() async =>
      service?.skip(service!.app.settings.get<int>('skipForwardSec')) ?? player.seek(player.position + const Duration(seconds: 30));
  @override
  Future<void> rewind() async =>
      service?.skip(-service!.app.settings.get<int>('skipBackSec')) ?? player.seek(player.position - const Duration(seconds: 15));
  @override
  Future<void> skipToNext() async => service?.goToChapter(service!.chapterIndex.value + 1);
  @override
  Future<void> skipToPrevious() async => service?.goToChapter(service!.chapterIndex.value - 1);
  @override
  Future<void> skipToQueueItem(int index) async => service?.goToChapter(index);

  // ---- Android Auto browsing ----

  @override
  Future<List<MediaItem>> getChildren(String parentMediaId, [Map<String, dynamic>? options]) async {
    final s = service;
    if (s == null) return const [];
    return switch (parentMediaId) {
      AudioService.browsableRootId => const [
          MediaItem(id: 'continue', title: 'Continue listening', playable: false),
          MediaItem(id: 'all', title: 'All audiobooks', playable: false),
        ],
      // Shown by the system for "resume" suggestions: the last book only.
      AudioService.recentRootId => s.browseItems(recent: true, limit: 1),
      'continue' => s.browseItems(recent: true, limit: 50),
      'all' => s.browseItems(recent: false),
      _ => const <MediaItem>[],
    };
  }

  @override
  Future<MediaItem?> getMediaItem(String mediaId) async => service?.browseItem(mediaId);

  @override
  Future<List<MediaItem>> search(String query, [Map<String, dynamic>? extras]) async =>
      service?.browseItems(recent: false, query: query.trim(), limit: 50) ?? const [];

  @override
  Future<void> playFromMediaId(String mediaId, [Map<String, dynamic>? extras]) async => service?.playBook(mediaId);

  @override
  Future<void> playFromSearch(String query, [Map<String, dynamic>? extras]) async => service?.playSearch(query);
}
