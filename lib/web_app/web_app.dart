import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:web/web.dart' as web;

import '../ui/cover_frame.dart';
import '../ui/fade_stack.dart';
import '../ui/theme.dart';
import 'web_audiobook.dart';
import 'web_reader_screens.dart';
import 'web_store.dart';

/// BookHeaven in the browser: a sample of the app with one public-domain book
/// (web/books/) to read and turn into an audiobook. No uploading.
class WebReaderApp extends StatelessWidget {
  const WebReaderApp({super.key, required this.store});
  final WebStore store;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final (light, dark, mode) = themesFor(store.setting('appTheme', 'dark'));
        return MaterialApp(
          title: 'BookHeaven',
          debugShowCheckedModeBanner: false,
          theme: light,
          darkTheme: dark,
          themeMode: mode,
          home: WebShell(store: store),
        );
      },
    );
  }
}

class WebShell extends StatefulWidget {
  const WebShell({super.key, required this.store});
  final WebStore store;

  @override
  State<WebShell> createState() => _WebShellState();
}

class _WebShellState extends State<WebShell> {
  WebStore get store => widget.store;
  int _tab = 0;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    // The browser app has one book, shipped with it; there is no uploading.
    store.ensureSample().whenComplete(() {
      if (mounted) setState(() => _loading = false);
    });
    // /app/?demo=audiobook (the landing page's "Try it" link) opens the
    // audiobook sample straight away.
    if (Uri.base.queryParameters['demo'] == 'audiobook') {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _tab = 1);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // Same shell as the Android app: Library, the audiobook maker (the app's
    // Queue tab), Settings.
    final pages = [
      _WebLibrary(store: store, loading: _loading, onAudiobook: () => setState(() => _tab = 1)),
      // Built only while its tab is shown: leaving the tab disposes the job,
      // which stops generation and playback instead of leaving audio running
      // with no controls on screen.
      _tab == 1 ? AudiobookScreen(source: AudiobookSource.sample()) : const SizedBox.shrink(),
      _WebSettings(store: store),
    ];
    const dests = [
      (Icons.local_library_outlined, Icons.local_library, 'Library'),
      (Icons.graphic_eq_outlined, Icons.graphic_eq, 'Audiobook'),
      (Icons.settings_outlined, Icons.settings, 'Settings'),
    ];
    return LayoutBuilder(builder: (context, box) {
      final size = WindowClass.of(box.maxWidth);
      final body = FadeIndexedStack(index: _tab, children: pages);
      if (size == WindowClass.compact) {
        return Scaffold(
          body: body,
          bottomNavigationBar: NavigationBar(
            selectedIndex: _tab,
            onDestinationSelected: (i) => setState(() => _tab = i),
            destinations: [for (final d in dests) NavigationDestination(icon: Icon(d.$1), selectedIcon: Icon(d.$2), label: d.$3)],
          ),
        );
      }
      final extended = size == WindowClass.expanded;
      return Scaffold(
        body: Row(children: [
          NavigationRail(
            selectedIndex: _tab,
            onDestinationSelected: (i) => setState(() => _tab = i),
            extended: extended,
            labelType: extended ? NavigationRailLabelType.none : NavigationRailLabelType.all,
            leading: Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.asset('assets/web/logo.png', width: 32, height: 32, errorBuilder: (_, __, ___) => const Icon(Icons.auto_stories)),
                ),
                if (extended) ...[
                  const SizedBox(width: 12),
                  Text('BookHeaven', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                ],
              ]),
            ),
            destinations: [
              for (final d in dests) NavigationRailDestination(icon: Icon(d.$1), selectedIcon: Icon(d.$2), label: Text(d.$3)),
            ],
          ),
          VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
          Expanded(child: body),
        ]),
      );
    });
  }
}

// ---------------------------------------------------------------- library

class _WebLibrary extends StatelessWidget {
  const _WebLibrary({required this.store, required this.loading, required this.onAudiobook});
  final WebStore store;
  final bool loading;
  final VoidCallback onAudiobook;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final book = store.sample;
        final Widget body;
        if (book != null) {
          body = _SampleBook(
            store: store,
            book: book,
            onRead: () => Navigator.of(context).push(readerRoute(store, book)),
            onAudiobook: onAudiobook,
          );
        } else if (loading) {
          body = const Center(child: CircularProgressIndicator());
        } else {
          body = Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text('The sample book could not be loaded. Check your connection and reload the page.',
                  textAlign: TextAlign.center, style: t.textTheme.bodyLarge),
            ),
          );
        }
        return Scaffold(appBar: AppBar(title: const Text('Library')), body: body);
      },
    );
  }
}

/// The one book in the browser app: cover, progress, and the two things to
/// try. The Android app reads the user's own books.
class _SampleBook extends StatelessWidget {
  const _SampleBook({required this.store, required this.book, required this.onRead, required this.onAudiobook});
  final WebStore store;
  final WebBook book;
  final VoidCallback onRead;
  final VoidCallback onAudiobook;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final s = t.colorScheme;
    final pct = (book.progress.clamp(0.0, 1.0) * 100).round();
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final cover = SizedBox(width: wide ? 200 : 150, child: _Cover(store: store, book: book, shadow: true));
    final info = Column(
      crossAxisAlignment: wide ? CrossAxisAlignment.start : CrossAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(book.title, textAlign: wide ? TextAlign.start : TextAlign.center, style: t.textTheme.headlineSmall),
        const SizedBox(height: 4),
        Text(book.author, style: t.textTheme.titleMedium?.copyWith(color: s.onSurfaceVariant)),
        if (pct > 0) ...[
          const SizedBox(height: 16),
          SizedBox(
            width: 260,
            child: Row(children: [
              Expanded(child: LinearProgressIndicator(value: book.progress.clamp(0.0, 1.0).toDouble(), minHeight: 4)),
              const SizedBox(width: 8),
              Text('$pct%', style: t.textTheme.labelMedium),
            ]),
          ),
        ],
        const SizedBox(height: 24),
        Wrap(spacing: 12, runSpacing: 12, alignment: WrapAlignment.center, children: [
          FilledButton.icon(
            onPressed: onRead,
            icon: const Icon(Icons.menu_book),
            label: Text(pct > 0 && pct < 99 ? 'Continue reading' : 'Read'),
          ),
          FilledButton.icon(
            // Amber: making something (DESIGN.md).
            style: FilledButton.styleFrom(backgroundColor: s.tertiaryContainer, foregroundColor: s.onTertiaryContainer),
            onPressed: onAudiobook,
            icon: const Icon(Icons.graphic_eq),
            label: const Text('Make an audiobook'),
          ),
        ]),
        const SizedBox(height: 20),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Text(
            'This is a sample. The Android app reads your own EPUB, PDF and web novels and turns them into audiobooks.',
            textAlign: wide ? TextAlign.start : TextAlign.center,
            style: t.textTheme.bodyMedium?.copyWith(color: s.onSurfaceVariant, height: 1.5),
          ),
        ),
      ],
    );
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: wide
            ? Row(mainAxisSize: MainAxisSize.min, children: [cover, const SizedBox(width: 40), Flexible(child: info)])
            : Column(children: [cover, const SizedBox(height: 28), info]),
      ),
    );
  }
}

class _Cover extends StatefulWidget {
  const _Cover({required this.store, required this.book, this.shadow = false});
  final WebStore store;
  final WebBook book;
  final bool shadow;

  @override
  State<_Cover> createState() => _CoverState();
}

class _CoverState extends State<_Cover> {
  Future<Uint8List?>? _bytes;

  @override
  void initState() {
    super.initState();
    if (widget.book.hasCover) _bytes = widget.store.cover(widget.book.id);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final placeholder = Container(
      color: scheme.secondaryContainer,
      padding: const EdgeInsets.all(10),
      alignment: Alignment.center,
      child: Text(widget.book.title,
          textAlign: TextAlign.center, maxLines: 6, overflow: TextOverflow.ellipsis, style: TextStyle(color: scheme.onSecondaryContainer, fontWeight: FontWeight.w600)),
    );
    return AspectRatio(
      aspectRatio: 2 / 3,
      child: CoverFrame(
        shadow: widget.shadow,
        child: _bytes == null
              ? placeholder
              : FutureBuilder<Uint8List?>(
                  future: _bytes,
                  builder: (context, snap) => snap.data == null
                      ? (snap.connectionState == ConnectionState.done ? placeholder : ColoredBox(color: scheme.surfaceContainerHighest))
                      : Image.memory(snap.data!, fit: BoxFit.cover, gaplessPlayback: true, cacheWidth: 360),
                ),
      ),
    );
  }
}

// --------------------------------------------------------------- settings

class _WebSettings extends StatelessWidget {
  const _WebSettings({required this.store});
  final WebStore store;

  @override
  Widget build(BuildContext context) {
    const appThemes = [
      ('system', 'Match system'),
      ('light', 'Light'),
      ('sepia', 'Sepia'),
      ('dark', 'Dark'),
      ('black', 'Pitch Black (OLED)'),
    ];
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('Settings')),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(padding: const EdgeInsets.symmetric(vertical: 8), children: [
              ListTile(
                leading: const Icon(Icons.palette_outlined),
                title: const Text('App theme'),
                trailing: DropdownButton<String>(
                  value: store.setting('appTheme', 'dark'),
                  underline: const SizedBox.shrink(),
                  items: [for (final (v, l) in appThemes) DropdownMenuItem(value: v, child: Text(l))],
                  onChanged: (v) => store.setSetting('appTheme', v!),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.menu_book_outlined),
                title: const Text('Two-page spreads'),
                subtitle: const Text('On wide windows, show facing pages like an open book'),
                trailing: DropdownButton<String>(
                  value: store.setting('pdfSpread', 'auto'),
                  underline: const SizedBox.shrink(),
                  items: const [
                    DropdownMenuItem(value: 'auto', child: Text('Auto')),
                    DropdownMenuItem(value: 'single', child: Text('Never')),
                    DropdownMenuItem(value: 'double', child: Text('Always')),
                  ],
                  onChanged: (v) => store.setSetting('pdfSpread', v!),
                ),
              ),
              const Divider(),
              const ListTile(
                leading: Icon(Icons.lock_outline),
                title: Text('Nothing leaves this browser'),
                subtitle: Text('Your reading position and settings are kept in this browser only. '
                    'The voice model runs on this computer.'),
              ),
              ListTile(
                leading: const Icon(Icons.android),
                title: const Text('Get the Android app'),
                subtitle: const Text('Adds audiobooks, dictionaries, web novels and a folder-based library'),
                trailing: const Icon(Icons.open_in_new),
                onTap: () => web.window.open('/#download', '_blank'),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
