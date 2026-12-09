import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:web/web.dart' as web;

import '../ui/cover_frame.dart';
import '../ui/fade_stack.dart';
import '../ui/theme.dart';
import 'web_audiobook.dart';
import 'web_files.dart';
import 'web_reader_screens.dart';
import 'web_store.dart';

/// BookHeaven in the browser: a reading-only build. Books are opened from
/// disk, kept in this browser's IndexedDB, and never uploaded anywhere.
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
  bool _busy = false;
  StreamSubscription<List<PickedFile>>? _drops;

  @override
  void initState() {
    super.initState();
    _drops = droppedFiles().listen(_import);
    // /app/?demo=audiobook (the landing page's "Try it" link) opens the
    // audiobook sample straight away.
    if (Uri.base.queryParameters['demo'] == 'audiobook') {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _tab = 1);
      });
    }
  }

  @override
  void dispose() {
    _drops?.cancel();
    super.dispose();
  }

  Future<void> _pick() async => _import(await pickBookFiles());

  Future<void> _import(List<PickedFile> files) async {
    if (files.isEmpty) return;
    setState(() => _busy = true);
    final r = await store.import(files);
    if (!mounted) return;
    setState(() => _busy = false);
    final parts = [
      if (r.added > 0) 'Added ${r.added}',
      if (r.skipped > 0) '${r.skipped} already in your library',
      ...r.errors,
    ];
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(parts.isEmpty ? 'Nothing added' : parts.join('\n')),
      duration: Duration(seconds: r.errors.isEmpty ? 3 : 8),
    ));
  }

  @override
  Widget build(BuildContext context) {
    // Same shell as the Android app: Library, the audiobook maker (the app's
    // Queue tab), Settings.
    final pages = [
      _WebLibrary(store: store, busy: _busy, onAdd: _pick),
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

class _WebLibrary extends StatefulWidget {
  const _WebLibrary({required this.store, required this.busy, required this.onAdd});
  final WebStore store;
  final bool busy;
  final VoidCallback onAdd;

  @override
  State<_WebLibrary> createState() => _WebLibraryState();
}

/// The Android library's layout: search, filter chips, sort, a Continue row
/// and the cover grid.
class _WebLibraryState extends State<_WebLibrary> {
  WebStore get store => widget.store;
  String _filter = 'all';
  String _sort = 'recent';
  String _query = '';
  bool _searching = false;

  static bool _finished(WebBook b) => b.progress >= 0.99;

  List<WebBook> _books() {
    final q = _query.trim().toLowerCase();
    final list = store.sorted().where((b) {
      if (q.isNotEmpty && !'${b.title} ${b.author}'.toLowerCase().contains(q)) return false;
      return switch (_filter) {
        'reading' => b.progress > 0 && !_finished(b),
        'finished' => _finished(b),
        'pdf' => b.isPdf,
        'ebook' => !b.isPdf,
        _ => true,
      };
    }).toList();
    switch (_sort) {
      case 'title':
        list.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
      case 'author':
        list.sort((a, b) => a.author.toLowerCase().compareTo(b.author.toLowerCase()));
      case 'added':
        list.sort((a, b) => b.addedAt.compareTo(a.addedAt));
    }
    return list;
  }

  void _open(WebBook b) => Navigator.of(context).push(readerRoute(store, b));

  Future<void> _confirmRemove(BuildContext context, WebBook b) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove from this browser?'),
        content: Text('"${b.title}" and its reading position will be deleted from this browser. '
            'The original file on your computer is not touched.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error, foregroundColor: Theme.of(ctx).colorScheme.onError),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (ok == true) await store.remove(b);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final all = store.sorted();
        final books = _books();
        final cont = _filter == 'all' && _query.isEmpty
            ? all.where((b) => b.openedAt != null && b.progress > 0 && !_finished(b)).take(10).toList()
            : const <WebBook>[];
        final wide = MediaQuery.sizeOf(context).width >= 600;
        return Scaffold(
          appBar: AppBar(
            title: _searching
                ? TextField(
                    autofocus: true,
                    decoration: const InputDecoration(hintText: 'Title or author', border: InputBorder.none),
                    onChanged: (v) => setState(() => _query = v),
                  )
                : const Text('Library'),
            actions: [
              if (all.isNotEmpty)
                IconButton(
                  tooltip: _searching ? 'Close search' : 'Search',
                  icon: Icon(_searching ? Icons.close : Icons.search),
                  onPressed: () => setState(() {
                    _searching = !_searching;
                    if (!_searching) _query = '';
                  }),
                ),
              if (all.isNotEmpty)
                PopupMenuButton<String>(
                  tooltip: 'Sort',
                  icon: const Icon(Icons.sort),
                  onSelected: (v) => setState(() => _sort = v),
                  itemBuilder: (_) => [
                    for (final (v, l) in const [('recent', 'Recent'), ('title', 'Title'), ('author', 'Author'), ('added', 'Date added')])
                      CheckedPopupMenuItem(value: v, checked: _sort == v, child: Text('Sort: $l')),
                  ],
                ),
            ],
            bottom: widget.busy ? const PreferredSize(preferredSize: Size.fromHeight(2), child: LinearProgressIndicator(minHeight: 2)) : null,
          ),
          floatingActionButton: all.isEmpty
              ? null
              : wide
                  ? FloatingActionButton.extended(onPressed: widget.onAdd, icon: const Icon(Icons.add), label: const Text('Open books'))
                  : FloatingActionButton(tooltip: 'Open books', onPressed: widget.onAdd, child: const Icon(Icons.add)),
          body: all.isEmpty
              ? _EmptyLibrary(onAdd: widget.onAdd)
              : LayoutBuilder(builder: (context, box) {
                  final hPad = box.maxWidth >= 900 ? 32.0 : (wide ? 24.0 : 16.0);
                  const gap = 16.0;
                  final target = wide ? 176.0 : 132.0;
                  final content = box.maxWidth - hPad * 2;
                  final cols = ((content + gap) / (target + gap)).floor().clamp(2, 10);
                  final tileW = (content - gap * (cols - 1)) / cols;
                  final scale = MediaQuery.textScalerOf(context);
                  final tileH = tileW * 1.5 + 8 + scale.scale(20) + scale.scale(17) + 4;
                  return CustomScrollView(cacheExtent: 800, slivers: [
                    if (cont.isNotEmpty) ...[
                      SliverToBoxAdapter(child: _Header('Continue', hPad)),
                      SliverToBoxAdapter(
                        child: SizedBox(
                          height: 132,
                          child: ListView.separated(
                            padding: EdgeInsets.symmetric(horizontal: hPad),
                            scrollDirection: Axis.horizontal,
                            itemCount: cont.length,
                            separatorBuilder: (_, __) => const SizedBox(width: 12),
                            itemBuilder: (c, i) => _ContinueCard(key: ValueKey(cont[i].id), store: store, book: cont[i], onOpen: () => _open(cont[i])),
                          ),
                        ),
                      ),
                    ],
                    SliverToBoxAdapter(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        padding: EdgeInsets.fromLTRB(hPad, 12, hPad, 8),
                        child: Row(children: [
                          for (final (v, l) in const [('all', 'All'), ('reading', 'Reading'), ('finished', 'Finished'), ('ebook', 'Ebooks'), ('pdf', 'PDF')])
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: FilterChip(label: Text(l), selected: _filter == v, onSelected: (_) => setState(() => _filter = v)),
                            ),
                        ]),
                      ),
                    ),
                    if (books.isEmpty)
                      const SliverFillRemaining(
                        hasScrollBody: false,
                        child: Center(child: Padding(padding: EdgeInsets.all(32), child: Text('Nothing matches. Try another filter or search.'))),
                      )
                    else
                      SliverPadding(
                        padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 112),
                        sliver: SliverGrid.builder(
                          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: cols,
                            mainAxisExtent: tileH,
                            crossAxisSpacing: gap,
                            mainAxisSpacing: gap,
                          ),
                          itemCount: books.length,
                          itemBuilder: (c, i) => _BookTile(
                            key: ValueKey(books[i].id),
                            store: store,
                            book: books[i],
                            onOpen: () => _open(books[i]),
                            onRemove: () => _confirmRemove(context, books[i]),
                          ),
                        ),
                      ),
                  ]);
                }),
        );
      },
    );
  }
}

class _Header extends StatelessWidget {
  const _Header(this.text, this.hPad);
  final String text;
  final double hPad;
  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.fromLTRB(hPad, 20, hPad, 8),
        child: Text(text, style: Theme.of(context).textTheme.titleSmall?.copyWith(color: Theme.of(context).colorScheme.primary)),
      );
}

/// Same card as the Android library's Continue row.
class _ContinueCard extends StatelessWidget {
  const _ContinueCard({super.key, required this.store, required this.book, required this.onOpen});
  final WebStore store;
  final WebBook book;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final pct = (book.progress.clamp(0.0, 1.0) * 100).round();
    return SizedBox(
      width: 300,
      child: Card(
        margin: const EdgeInsets.symmetric(vertical: 4),
        child: InkWell(
          onTap: onOpen,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 8, 12),
            child: Row(children: [
              SizedBox(width: 64, child: _Cover(store: store, book: book)),
              const SizedBox(width: 16),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(book.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: t.textTheme.titleSmall?.copyWith(fontFamily: 'serif')),
                  const SizedBox(height: 2),
                  Text(book.author, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.textTheme.bodySmall?.copyWith(color: t.colorScheme.onSurfaceVariant)),
                  const Spacer(),
                  Row(children: [
                    Expanded(child: LinearProgressIndicator(value: book.progress.clamp(0.0, 1.0).toDouble(), minHeight: 4)),
                    const SizedBox(width: 8),
                    Text('$pct%', style: t.textTheme.labelSmall),
                  ]),
                ]),
              ),
              IconButton.filledTonal(tooltip: 'Resume reading', icon: const Icon(Icons.play_arrow_rounded), onPressed: onOpen),
            ]),
          ),
        ),
      ),
    );
  }
}

class _BookTile extends StatelessWidget {
  const _BookTile({super.key, required this.store, required this.book, required this.onOpen, required this.onRemove});
  final WebStore store;
  final WebBook book;
  final VoidCallback onOpen;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final pct = (book.progress * 100).round();
    return Semantics(
      container: true,
      child: InkWell(
        onTap: onOpen,
        onLongPress: onRemove,
        borderRadius: BorderRadius.circular(8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Stack(children: [
            _Cover(store: store, book: book),
            Positioned(
              top: 4,
              right: 4,
              child: Material(
                color: t.colorScheme.surface.withValues(alpha: 0.85),
                shape: const CircleBorder(),
                child: PopupMenuButton<String>(
                  tooltip: 'Book options',
                  icon: const Icon(Icons.more_vert, size: 20),
                  onSelected: (_) => onRemove(),
                  itemBuilder: (_) => const [PopupMenuItem(value: 'remove', child: Text('Remove from this browser'))],
                ),
              ),
            ),
            if (pct > 0)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: LinearProgressIndicator(value: book.progress.clamp(0.0, 1.0).toDouble(), minHeight: 3),
              ),
          ]),
          const SizedBox(height: 8),
          Text(book.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.textTheme.labelLarge),
          Text(
            [if (book.author.isNotEmpty) book.author, book.format.toUpperCase(), if (pct > 0) '$pct%'].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: t.textTheme.bodySmall,
          ),
        ]),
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

class _EmptyLibrary extends StatelessWidget {
  const _EmptyLibrary({required this.onAdd});
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.auto_stories_outlined, size: 48, color: t.colorScheme.onSurfaceVariant),
            const SizedBox(height: 16),
            Text('Open a book to start', style: t.textTheme.headlineSmall, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Text(
              'PDF, EPUB, MOBI, AZW3, FB2 and CBZ. Pick files or drop them anywhere on this page. '
              'They stay in this browser and are never uploaded.',
              textAlign: TextAlign.center,
              style: t.textTheme.bodyMedium?.copyWith(color: t.colorScheme.onSurfaceVariant, height: 1.5),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(onPressed: onAdd, icon: const Icon(Icons.file_open_outlined), label: const Text('Open books')),
            const SizedBox(height: 32),
            Divider(color: t.colorScheme.outlineVariant),
            const SizedBox(height: 24),
            Text('No book to hand?', style: t.textTheme.titleMedium, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Text(
              'Hear BookHeaven turn the first page of Pride and Prejudice into an audiobook, in this browser.',
              textAlign: TextAlign.center,
              style: t.textTheme.bodyMedium?.copyWith(color: t.colorScheme.onSurfaceVariant, height: 1.5),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              // Amber: making something (DESIGN.md).
              style: FilledButton.styleFrom(backgroundColor: t.colorScheme.tertiaryContainer, foregroundColor: t.colorScheme.onTertiaryContainer),
              onPressed: () => Navigator.of(context).push(audiobookRoute(AudiobookSource.sample())),
              icon: const Icon(Icons.graphic_eq),
              label: const Text('Generate a sample audiobook'),
            ),
          ]),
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
                title: Text('Your files stay here'),
                subtitle: Text('Books are stored in this browser (IndexedDB) on this device only. '
                    'Clearing site data removes them. Nothing is sent to a server.'),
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
