import 'dart:io';

import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';

import '../app_state.dart';
import '../ui/theme.dart';
import 'player_screen.dart';
import 'player_service.dart';

/// Thin bar above the tab bar on every screen; swipe up or tap to expand.
class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key, this.insetBottom = false});

  /// Add the system bar's height below the bar (rail layouts, where no
  /// NavigationBar under it takes care of that).
  final bool insetBottom;

  void _open(BuildContext context) {
    Navigator.of(context).push(PageRouteBuilder(
      pageBuilder: (_, __, ___) => const PlayerScreen(),
      transitionsBuilder: (_, anim, __, child) => SlideTransition(
        position: Tween(begin: const Offset(0, 1), end: Offset.zero).animate(CurvedAnimation(parent: anim, curve: Curves.easeOutCubic)),
        child: child,
      ),
      transitionDuration: MediaQuery.of(context).disableAnimations ? Duration.zero : const Duration(milliseconds: 280),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final ps = AppServices.I.player;
    return ValueListenableBuilder<NowPlaying?>(
      valueListenable: ps.nowPlaying,
      builder: (context, np, _) => AnimatedSwitcher(
        duration: motion(context, 260),
        switchInCurve: kEase,
        switchOutCurve: kEase.flipped,
        transitionBuilder: (child, a) => SizeTransition(
          sizeFactor: a,
          axisAlignment: 1,
          child: FadeTransition(opacity: a, child: child),
        ),
        child: np == null ? const SizedBox(key: ValueKey('none'), width: double.infinity) : _bar(context, np),
      ),
    );
  }

  Widget _bar(BuildContext context, NowPlaying np) {
    final ps = AppServices.I.player;
    final t = Theme.of(context);
    final scheme = t.colorScheme;
    final oled = isOled(t);
    return Padding(
      key: const ValueKey('mini'),
      padding: EdgeInsets.fromLTRB(8, 4, 8, 6 + (insetBottom ? MediaQuery.viewPaddingOf(context).bottom : 0)),
      child: GestureDetector(
          onVerticalDragEnd: (d) {
            if ((d.primaryVelocity ?? 0) < -200) _open(context);
          },
          child: Material(
            color: scheme.surfaceContainerHigh,
            elevation: oled ? 0 : 4,
            shadowColor: Colors.black.withValues(alpha: 0.4),
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: oled ? BorderSide(color: scheme.outlineVariant) : BorderSide.none,
            ),
            child: InkWell(
              onTap: () => _open(context),
              child: SizedBox(
                height: 64,
                child: Column(children: [
                  StreamBuilder<Duration>(
                    stream: ps.player.positionStream,
                    builder: (c, _) {
                      final total = np.audiobook.durationMs;
                      final v = total > 0 ? ps.absolutePositionMs / total : 0.0;
                      return LinearProgressIndicator(value: v.clamp(0.0, 1.0).toDouble(), minHeight: 2);
                    },
                  ),
                  Expanded(
                    child: Row(children: [
                      const SizedBox(width: 12),
                      Hero(
                        tag: 'mini-${np.bookId}',
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox(
                            width: 36,
                            height: 54,
                            child: np.coverPath != null
                                ? Image.file(File(np.coverPath!), fit: BoxFit.cover, cacheWidth: 120)
                                : Container(color: scheme.primaryContainer, child: const Icon(Icons.headphones, size: 18)),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(np.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.titleSmall),
                            ValueListenableBuilder<int>(
                              valueListenable: ps.chapterIndex,
                              builder: (c, i, _) => Text(
                                i < np.chapters.length ? np.chapters[i].title : np.author,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ),
                          ],
                        ),
                      ),
                      StreamBuilder<PlayerState>(
                        stream: ps.player.playerStateStream,
                        builder: (c, s) {
                          final playing = s.data?.playing ?? false;
                          return IconButton(
                            tooltip: playing ? 'Pause' : 'Play',
                            icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                            onPressed: ps.togglePlay,
                          );
                        },
                      ),
                      IconButton(tooltip: 'Close player', icon: const Icon(Icons.close), onPressed: ps.stop),
                    ]),
                  ),
                ]),
              ),
            ),
          ),
        ),
      );
  }
}
