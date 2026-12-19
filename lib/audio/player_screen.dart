import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

import '../app_state.dart';
import '../core/models.dart';
import '../reader/reader_screen.dart';
import '../ui/cover_frame.dart';
import '../ui/theme.dart';
import 'audio_library.dart';
import 'player_service.dart';

String fmtMs(int ms) {
  final s = ms ~/ 1000;
  final h = s ~/ 3600, m = (s % 3600) ~/ 60, sec = s % 60;
  String two(int x) => x.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(sec)}' : '${two(m)}:${two(sec)}';
}

/// Opens the full player over the current screen. It slides up from the mini
/// player and can be dragged back down; the screen below stays visible while
/// dragging, so the route is not opaque.
void openPlayer(BuildContext context) {
  Navigator.of(context).push(PageRouteBuilder<void>(
    opaque: false,
    pageBuilder: (_, __, ___) => const PlayerScreen(),
    transitionsBuilder: (_, anim, __, child) => SlideTransition(
      position: Tween(begin: const Offset(0, 1), end: Offset.zero).animate(CurvedAnimation(parent: anim, curve: kEase, reverseCurve: kEase.flipped)),
      child: child,
    ),
    transitionDuration: motion(context, 280),
    reverseTransitionDuration: motion(context, 240),
  ));
}

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({super.key});

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> with SingleTickerProviderStateMixin {
  AppServices get app => AppServices.I;
  PlayerService get ps => app.player;
  ColorScheme? _scheme;
  String? _schemeFor;
  bool _readAlong = false;
  double? _drag;

  // How far the whole screen is pulled down, in pixels (swipe down to close).
  late final AnimationController _pull = AnimationController.unbounded(vsync: this);
  // Ticks so the sleep chip's "N min" counts down.
  final _tick = ValueNotifier(0);
  late final Timer _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 10), (_) => _tick.value++);
  }

  @override
  void dispose() {
    _ticker.cancel();
    _tick.dispose();
    _pull.dispose();
    super.dispose();
  }

  void _pullBy(DragUpdateDetails d) => _pull.value = math.max(0, _pull.value + d.delta.dy);

  void _pullEnd(DragEndDetails d) {
    final h = MediaQuery.sizeOf(context).height;
    if (_pull.value > h * 0.22 || (d.primaryVelocity ?? 0) > 700) {
      // The route's own exit slide carries on from where the finger left it.
      Navigator.maybePop(context);
    } else {
      _pull.animateTo(0, duration: motion(context, 200), curve: kEase);
    }
  }

  // Timing files can be megabytes: parsed off the UI thread, then shown.
  int? _timingFor;
  Future<void> _loadTiming(Audiobook ab) async {
    if (_timingFor == ab.id) return;
    _timingFor = ab.id;
    await app.audio.loadTiming(ab);
    if (mounted) setState(() {});
  }

  Future<void> _loadScheme(String? cover) async {
    if (cover == null || cover == _schemeFor) return;
    _schemeFor = cover;
    try {
      final s = await ColorScheme.fromImageProvider(
        provider: FileImage(File(cover)),
        brightness: Theme.of(context).brightness,
      );
      if (mounted) setState(() => _scheme = s);
    } catch (_) {}
  }

  void _chapters(NowPlaying np) {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SizedBox(
        height: MediaQuery.of(ctx).size.height * 0.7,
        child: ListView.builder(
          itemCount: np.chapters.length,
          itemBuilder: (c, i) {
            final ch = np.chapters[i];
            final current = i == ps.chapterIndex.value;
            return ListTile(
              selected: current,
              leading: Text('${i + 1}'),
              title: Text(ch.title),
              trailing: ch.durationMs > 0 ? Text(fmtMs(ch.durationMs)) : null,
              onTap: () {
                Navigator.pop(ctx);
                ps.goToChapter(i);
              },
            );
          },
        ),
      ),
    );
  }

  void _speed() {
    const speeds = [0.5, 0.75, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0];
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.center,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text('Saved for this book. New books start at the speed you pick last.',
                  textAlign: TextAlign.center, style: Theme.of(ctx).textTheme.bodySmall),
            ),
            for (final s in speeds)
              ChoiceChip(
                label: Text('${s}×'),
                selected: (ps.player.speed - s).abs() < 0.01,
                onSelected: (_) {
                  ps.setSpeed(s);
                  Navigator.pop(ctx);
                },
              ),
            const SizedBox(width: double.infinity, height: 16),
          ],
        ),
      ),
    );
  }

  void _sleep() {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final m in [5, 10, 15, 30, 45, 60, 90])
            ListTile(
              title: Text('$m minutes'),
              onTap: () {
                ps.setSleepTimer(Duration(minutes: m));
                Navigator.pop(ctx);
              },
            ),
          ListTile(
            title: const Text('End of chapter'),
            onTap: () {
              ps.setSleepTimer(null, endOfChapter: true);
              Navigator.pop(ctx);
            },
          ),
          ListTile(
            title: const Text('Off'),
            onTap: () {
              ps.setSleepTimer(null);
              Navigator.pop(ctx);
            },
          ),
        ]),
      ),
    );
  }

  void _bookmark(NowPlaying np) {
    final bookId = np.bookId;
    if (bookId == null) return;
    HapticFeedback.mediumImpact();
    final ms = ps.absolutePositionMs;
    final ch = ps.chapterIndex.value;
    app.library.addAnnotation(
      bookId,
      'audio',
      Locator(
        bookId: bookId,
        format: 'audio',
        chapterIndex: ch,
        chapterTitle: ch < np.chapters.length ? np.chapters[ch].title : null,
        audioMs: ms,
        totalProgression: np.audiobook.durationMs > 0 ? ms / np.audiobook.durationMs : 0,
      ),
      text: fmtMs(ms),
    );
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Bookmark at ${fmtMs(ms)}')));
  }

  void _bookmarks(NowPlaying np) {
    final bookId = np.bookId;
    if (bookId == null) return;
    final list = app.library.annotations(bookId, kind: 'audio');
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => list.isEmpty
          ? const SizedBox(height: 160, child: Center(child: Text('No audio bookmarks yet.')))
          : ListView(children: [
              for (final a in list)
                ListTile(
                  leading: const Icon(Icons.bookmark),
                  title: Text(a.locator.chapterTitle ?? 'Bookmark'),
                  subtitle: Text(a.note?.isNotEmpty == true ? a.note! : (a.text ?? '')),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () {
                      app.library.deleteAnnotation(a.id);
                      Navigator.pop(ctx);
                    },
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    ps.seekAbsolute(a.locator.audioMs ?? 0);
                  },
                ),
            ]),
    );
  }

  Future<void> _openReader(NowPlaying np) async {
    final b = np.bookId == null ? null : app.library.bookById(np.bookId!);
    if (b == null || b.isAudio) return;
    if (!mounted) return;
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => ReaderScreen(book: b)));
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<NowPlaying?>(
      valueListenable: ps.nowPlaying,
      builder: (context, np, _) {
        if (np == null) {
          return Scaffold(appBar: AppBar(), body: const Center(child: Text('Nothing is playing.')));
        }
        _loadScheme(np.coverPath);
        final appTheme = Theme.of(context);
        final oled = isOled(appTheme);
        final cover = _scheme;
        final scheme = cover == null ? appTheme.colorScheme : (oled ? oledScheme(cover) : cover);
        final book = np.bookId == null ? null : app.library.bookById(np.bookId!);
        final canRead = book != null && !book.isAudio;
        final timing = app.audio.cachedTiming(np.audiobook);
        if (timing == null && np.audiobook.generated) _loadTiming(np.audiobook);
        final hasTiming = timing?.isNotEmpty ?? false;
        // Fades from the app's colours to the cover's once they are worked out.
        final screen = AnimatedTheme(
          duration: motion(context, 280),
          curve: kEase,
          data: cover == null ? appTheme : themeFrom(scheme, oled: oled),
          child: Scaffold(
            backgroundColor: oled ? Colors.black : Color.alphaBlend(scheme.primary.withValues(alpha: 0.10), scheme.surface),
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              leading: IconButton(icon: const Icon(Icons.keyboard_arrow_down), tooltip: 'Close', onPressed: () => Navigator.pop(context)),
              centerTitle: true,
              // Grab handle: says "drag me down".
              title: Container(
                width: 32,
                height: 4,
                decoration: BoxDecoration(color: scheme.onSurfaceVariant.withValues(alpha: 0.4), borderRadius: BorderRadius.circular(2)),
              ),
              actions: [
                if (hasTiming)
                  IconButton(
                    tooltip: 'Read-along text',
                    isSelected: _readAlong,
                    icon: const Icon(Icons.subject),
                    onPressed: () => setState(() => _readAlong = !_readAlong),
                  ),
                if (canRead) IconButton(tooltip: 'Read at this spot', icon: const Icon(Icons.menu_book), onPressed: () => _openReader(np)),
                IconButton(tooltip: 'Bookmarks', icon: const Icon(Icons.bookmarks_outlined), onPressed: () => _bookmarks(np)),
              ],
            ),
            body: SafeArea(
              child: LayoutBuilder(builder: (context, box) {
                final Widget art = _readAlong && hasTiming
                          ? _ReadAlong(audiobook: np.audiobook)
                          : Center(
                              child: Hero(
                                tag: 'cover-${np.bookId}',
                                child: AspectRatio(
                                  aspectRatio: 2 / 3,
                                  child: CoverFrame(
                                    shadow: true,
                                    radius: 16,
                                    child: np.coverPath != null
                                        ? Image.file(File(np.coverPath!), fit: BoxFit.cover)
                                        : Container(color: scheme.primaryContainer, child: const Icon(Icons.headphones, size: 96)),
                                  ),
                                ),
                              ),
                            );
                final controls = Column(mainAxisSize: MainAxisSize.min, children: [
                    const SizedBox(height: 16),
                    Text(np.title, style: Theme.of(context).textTheme.titleLarge, textAlign: TextAlign.center, maxLines: 2),
                    ValueListenableBuilder<int>(
                      valueListenable: ps.chapterIndex,
                      builder: (c, idx, _) => TextButton(
                        onPressed: () => _chapters(np),
                        child: Text(
                          idx < np.chapters.length ? np.chapters[idx].title : np.author,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    _scrubber(np),
                    _transport(np),
                    const SizedBox(height: 8),
                    // Wrap, not Row: "End of chapter" plus large text overflowed narrow phones.
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        StreamBuilder<double>(
                          stream: ps.player.speedStream,
                          builder: (c, s) => ActionChip(
                            avatar: const Icon(Icons.speed, size: 18),
                            label: Text('${(s.data ?? 1.0).toStringAsFixed(2).replaceAll(RegExp(r'0+$'), '').replaceAll(RegExp(r'\.$'), '')}×'),
                            onPressed: _speed,
                          ),
                        ),
                        // The minutes left are re-read every few seconds; the
                        // label used to stay at the starting value.
                        ValueListenableBuilder<int>(
                          valueListenable: _tick,
                          builder: (c, _, __) => ValueListenableBuilder<bool>(
                          valueListenable: ps.sleepOn,
                          builder: (c, on, _) => ValueListenableBuilder<bool>(
                            valueListenable: ps.sleepEndOfChapter,
                            builder: (c, eoc, _) => ActionChip(
                              avatar: const Icon(Icons.bedtime_outlined, size: 18),
                              label: Text(eoc
                                  ? 'End of chapter'
                                  : !on
                                      ? 'Sleep'
                                      // Counts only while playing (pausing holds it).
                                      : '${((ps.sleepRemaining?.inSeconds ?? 0) / 60).ceil()} min'),
                              onPressed: _sleep,
                            ),
                          ),
                        ),
                        ),
                        if (np.chapters.length > 1)
                          ActionChip(
                            avatar: const Icon(Icons.format_list_numbered, size: 18),
                            label: const Text('Chapters'),
                            onPressed: () => _chapters(np),
                          ),
                        ActionChip(
                          avatar: const Icon(Icons.bookmark_add_outlined, size: 18),
                          label: const Text('Mark'),
                          onPressed: () => _bookmark(np),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                ]);
                // Landscape (tablets, and phones on their side): cover or read-along
                // beside the controls, which scroll if the window is short.
                if (box.maxWidth > box.maxHeight) {
                  return Row(children: [
                    Expanded(child: Padding(padding: const EdgeInsets.fromLTRB(24, 8, 8, 16), child: art)),
                    SizedBox(
                      width: box.maxWidth >= 840 ? 460 : box.maxWidth * 0.55,
                      child: Center(
                        child: SingleChildScrollView(padding: const EdgeInsets.symmetric(horizontal: 24), child: controls),
                      ),
                    ),
                  ]);
                }
                return Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 640),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Column(children: [Expanded(child: art), controls]),
                    ),
                  ),
                );
              }),
            ),
          ),
        );
        // Drags on the read-along list scroll it (the inner scrollable wins the
        // gesture); anywhere else a downward drag pulls the player away.
        return GestureDetector(
          onVerticalDragUpdate: _pullBy,
          onVerticalDragEnd: _pullEnd,
          onVerticalDragCancel: () => _pull.animateTo(0, duration: motion(context, 200), curve: kEase),
          child: AnimatedBuilder(
            animation: _pull,
            builder: (_, child) => Transform.translate(offset: Offset(0, _pull.value), child: child),
            child: screen,
          ),
        );
      },
    );
  }

  Widget _scrubber(NowPlaying np) {
    return StreamBuilder<Duration>(
      stream: ps.player.positionStream,
      builder: (c, snap) {
        // Scrub within the current chapter, which is easier on long books.
        final abs = ps.absolutePositionMs;
        var (start, length) = ps.chapterSpan;
        if (length <= 0) length = 1;
        final within = (abs - start).clamp(0, length).toDouble();
        final v = _drag ?? within;
        return Column(children: [
          Slider(
            value: v.clamp(0.0, length.toDouble()).toDouble(),
            max: length.toDouble() <= 0 ? 1 : length.toDouble(),
            onChanged: (x) => setState(() => _drag = x),
            onChangeEnd: (x) {
              setState(() => _drag = null);
              ps.seekAbsolute(start + x.round());
            },
            semanticFormatterCallback: (x) => fmtMs(x.round()),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(children: [
              Text(fmtMs(v.round())),
              const Spacer(),
              Text('-${fmtMs((length - v).round())}'),
            ]),
          ),
        ]);
      },
    );
  }

  Widget _transport(NowPlaying np) {
    final back = app.settings.get<int>('skipBackSec');
    final fwd = app.settings.get<int>('skipForwardSec');
    return StreamBuilder<PlayerState>(
      stream: ps.player.playerStateStream,
      builder: (c, snap) {
        final playing = snap.data?.playing ?? false;
        final loading = snap.data?.processingState == ProcessingState.loading || snap.data?.processingState == ProcessingState.buffering;
        return Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            IconButton(
              iconSize: 32,
              tooltip: 'Previous chapter',
              icon: const Icon(Icons.skip_previous),
              onPressed: () => ps.goToChapter(ps.chapterIndex.value - 1),
            ),
            IconButton(
              iconSize: 36,
              tooltip: 'Back $back seconds',
              icon: Icon(switch (back) { 5 => Icons.replay_5, 10 => Icons.replay_10, 30 => Icons.replay_30, _ => Icons.replay }),
              onPressed: () => ps.skip(-back),
            ),
            SizedBox(
              width: 80,
              height: 80,
              child: FilledButton(
                style: FilledButton.styleFrom(shape: const CircleBorder(), padding: EdgeInsets.zero),
                onPressed: ps.togglePlay,
                child: AnimatedSwitcher(
                  duration: motion(context, 180),
                  transitionBuilder: (child, a) => ScaleTransition(scale: Tween(begin: 0.7, end: 1.0).animate(a), child: FadeTransition(opacity: a, child: child)),
                  child: loading
                      ? const SizedBox(key: ValueKey('load'), width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 3))
                      : Icon(playing ? Icons.pause : Icons.play_arrow,
                          key: ValueKey(playing), size: 44, semanticLabel: playing ? 'Pause' : 'Play'),
                ),
              ),
            ),
            IconButton(
              iconSize: 36,
              tooltip: 'Forward $fwd seconds',
              // The old icon always said 30, whatever the setting.
              icon: Icon(switch (fwd) { 5 => Icons.forward_5, 10 => Icons.forward_10, 30 => Icons.forward_30, _ => Icons.fast_forward }),
              onPressed: () => ps.skip(fwd),
            ),
            IconButton(
              iconSize: 32,
              tooltip: 'Next chapter',
              icon: const Icon(Icons.skip_next),
              onPressed: () => ps.goToChapter(ps.chapterIndex.value + 1),
            ),
          ],
        );
      },
    );
  }
}

/// Read-along: highlights the sentence (and word, when the server sent word
/// timings) that is being spoken.
class _ReadAlong extends StatefulWidget {
  const _ReadAlong({required this.audiobook});
  final Audiobook audiobook;

  @override
  State<_ReadAlong> createState() => _ReadAlongState();
}

class _ReadAlongState extends State<_ReadAlong> {
  final _scroll = ScrollController();
  final Map<int, GlobalKey> _keys = {};
  int _lastIdx = -1;
  // The current chapter's entries, rebuilt only when the chapter changes (the
  // position ticks several times a second; a long book has 100k+ entries).
  int _sliceChapter = -1;
  List<(int, TimingEntry)> _slice = const [];

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = AppServices.I;
    final entries = app.audio.cachedTiming(widget.audiobook) ?? const <TimingEntry>[];
    return StreamBuilder<Duration>(
      stream: app.player.player.positionStream,
      builder: (c, _) {
        final ms = app.player.absolutePositionMs;
        final curIdx = app.audio.indexAt(widget.audiobook, ms);
        final chapter = curIdx < 0 ? 0 : entries[curIdx].chapter;
        if (chapter != _sliceChapter) {
          _sliceChapter = chapter;
          _slice = [for (var i = 0; i < entries.length; i++) if (entries[i].chapter == chapter) (i, entries[i])];
          _keys.clear();
        }
        final inChapter = _slice;
        if (curIdx != _lastIdx) {
          _lastIdx = curIdx;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final ctx = _keys[curIdx]?.currentContext;
            if (ctx != null && mounted) Scrollable.ensureVisible(ctx, alignment: 0.35, duration: motion(context, 250), curve: kEase);
          });
        }
        final theme = Theme.of(context);
        return ListView(
          controller: _scroll,
          padding: const EdgeInsets.symmetric(vertical: 24),
          children: [
            for (final (i, e) in inChapter)
              GestureDetector(
                key: _keys.putIfAbsent(i, () => GlobalKey()),
                onTap: () => app.player.seekAbsolute(e.startMs),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: i == curIdx && e.words.isNotEmpty
                      ? Text.rich(TextSpan(children: [
                          for (final w in e.words)
                            TextSpan(
                              text: '${w.$1} ',
                              style: TextStyle(
                                backgroundColor: (ms >= w.$2 + e.startMs - (e.words.first.$2) && ms < w.$3 + e.startMs - (e.words.first.$2))
                                    ? theme.colorScheme.primaryContainer
                                    : null,
                              ),
                            ),
                        ]), style: theme.textTheme.titleMedium)
                      : Text(
                          e.text,
                          style: (e.kind == 'title' ? theme.textTheme.titleLarge : theme.textTheme.titleMedium)?.copyWith(
                            color: i == curIdx ? theme.colorScheme.primary : theme.colorScheme.onSurface.withValues(alpha: 0.6),
                            fontWeight: i == curIdx ? FontWeight.w600 : null,
                          ),
                        ),
                ),
              ),
          ],
        );
      },
    );
  }
}
