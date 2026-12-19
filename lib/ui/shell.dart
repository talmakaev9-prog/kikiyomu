import 'package:flutter/material.dart';

import '../audio/mini_player.dart';
import 'library_screen.dart';
import 'queue_screen.dart';
import 'settings_screen.dart';
import 'fade_stack.dart';
import 'theme.dart';
import 'tutorial.dart';

/// Three tabs (Library, Queue, Settings). Saved words live in Settings.
///
/// * compact  (< 600dp): bottom navigation bar, mini-player above it.
/// * medium   (>= 600dp): navigation rail with labels.
/// * expanded (>= 900dp): extended rail (icon + label rows), so a tablet in
///   either orientation gets a stable side column and full-height content.
class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  int _index = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) showTutorialOnce(context);
    });
  }

  static const _destinations = [
    (Icons.local_library_outlined, Icons.local_library, 'Library'),
    (Icons.queue_music_outlined, Icons.queue_music, 'Queue'),
    (Icons.settings_outlined, Icons.settings, 'Settings'),
  ];

  // Built once: IndexedStack keeps each tab's scroll position and state.
  static const _pages = [LibraryScreen(), QueueScreen(), SettingsScreen()];

  void _select(int i) {
    if (i != _index) setState(() => _index = i);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      final size = WindowClass.of(box.maxWidth);
      final pages = FadeIndexedStack(index: _index, children: _pages);
      if (size == WindowClass.compact) {
        return Scaffold(
          body: pages,
          bottomNavigationBar: Column(mainAxisSize: MainAxisSize.min, children: [
            const MiniPlayer(),
            NavigationBar(
              selectedIndex: _index,
              onDestinationSelected: _select,
              destinations: [
                for (final d in _destinations) NavigationDestination(icon: Icon(d.$1), selectedIcon: Icon(d.$2), label: d.$3),
              ],
            ),
          ]),
        );
      }
      final extended = size == WindowClass.expanded;
      return Scaffold(
        body: SafeArea(
          right: false,
          bottom: false,
          child: Row(children: [
            NavigationRail(
              selectedIndex: _index,
              onDestinationSelected: _select,
              extended: extended,
              labelType: extended ? NavigationRailLabelType.none : NavigationRailLabelType.all,
              groupAlignment: -0.85,
              leading: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: extended
                    ? Text('Kikiyomu', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600))
                    : const Icon(Icons.auto_stories_outlined),
              ),
              destinations: [
                for (final d in _destinations)
                  NavigationRailDestination(icon: Icon(d.$1), selectedIcon: Icon(d.$2), label: Text(d.$3)),
              ],
            ),
            VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
            Expanded(child: Column(children: [Expanded(child: pages), const MiniPlayer(insetBottom: true)])),
          ]),
        ),
      );
    });
  }
}

