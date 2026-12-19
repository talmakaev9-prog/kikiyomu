import 'dart:io';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../audio/player_screen.dart';
import '../core/models.dart';
import '../core/native.dart';
import '../import/importer.dart';
import '../reader/reader_screen.dart';
import 'add_story_sheet.dart';
import 'book_page.dart';
import 'tutorial.dart';
import 'widgets.dart';

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  AppServices get app => AppServices.I;
  String _filter = 'all';
  String? _lang;
  String _query = '';
  bool _searching = false;
  // Remembered between launches.
  late bool _grid = app.settings.get<bool>('libraryGrid');
  late String _sort = app.settings.get<String>('librarySort');
  bool _busy = false;

  // The book query runs only when the library changes or a filter does, not
  // on every rebuild (search typing, progress bar, etc.).
  List<Book> _books = const [];
  List<Book> _cont = const [];
  List<String> _langs = const [];
  String? _queryKey;
  bool _stale = true;

  void _markStale() => _stale = true;

  @override
  void initState() {
    super.initState();
    app.library.changes.addListener(_markStale);
  }

  @override
  void dispose() {
    app.library.changes.removeListener(_markStale);
    super.dispose();
  }

  void _refreshQuery() {
    final key = '$_filter|$_query|$_lang|$_sort';
    if (!_stale && key == _queryKey) return;
    _books = app.library.books(filter: _filter, query: _query, lang: _lang, sort: _sort);
    _cont = _filter == 'all' && _query.isEmpty && _lang == null ? app.library.continueReading() : const <Book>[];
    _langs = app.library.languages();
    _queryKey = key;
    _stale = false;
  }

  Future<void> _importFiles() async {
    final paths = await Native.pickFiles(mimeTypes: kImportMimeTypes);
    if (paths.isEmpty) return;
    setState(() => _busy = true);
    var added = 0;
    final errors = <String>[];
    for (final path in paths) {
      final r = await app.importer.importFile(path);
      if (r.book != null && !r.duplicate) added++;
      if (r.error != null) errors.add(r.error!);
    }
    setState(() => _busy = false);
    if (!mounted) return;
    if (errors.isNotEmpty) {
      await showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(added > 0 ? 'Added $added, some files were not added' : 'Not added'),
          content: SingleChildScrollView(child: Text(errors.join('\n\n'))),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
        ),
      );
    } else {
      toast(context, added == 0 ? 'Already in your library' : 'Added $added');
    }
  }

  Future<void> _importAudioFolder() async {
    final r = await Native.pickFolder();
    if (r?.path == null) return;
    setState(() => _busy = true);
    final res = await app.importer.importMp3Folder(r!.path!);
    setState(() => _busy = false);
    if (mounted) toast(context, res.error ?? (res.duplicate ? 'Already in your library' : 'Audiobook added'));
  }

  Future<void> _scan() async {
    setState(() => _busy = true);
    final n = await app.importer.scanLibrary();
    setState(() => _busy = false);
    if (mounted) toast(context, n == 0 ? 'No new files in the library folder' : 'Found $n new books');
  }

  void _addMenu() {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.file_open_outlined),
            title: const Text('Import books or audiobooks'),
            subtitle: Text(Platform.isLinux ? 'EPUB, PDF, TXT, Markdown, HTML, M4B, MP3' : 'EPUB, MOBI, AZW3, FB2, CBZ, PDF, TXT, Markdown, HTML, M4B, MP3'),
            onTap: () {
              Navigator.pop(ctx);
              _importFiles();
            },
          ),
          // iOS cannot keep a folder outside the app open, and MP3 folders stay where they are.
          if (Platform.isAndroid && !kPlayBuild) ListTile(
            leading: const Icon(Icons.library_music_outlined),
            title: const Text('Import a folder of MP3s as one audiobook'),
            onTap: () {
              Navigator.pop(ctx);
              _importAudioFolder();
            },
          ),
          ListTile(
            leading: const Icon(Icons.link),
            title: const Text('Add a story from a link'),
            subtitle: const Text('AO3, Syosetu and other text-only sites'),
            onTap: () {
              Navigator.pop(ctx);
              showAddStorySheet(context);
            },
          ),
        ]),
      ),
    );
  }

  void _open(Book b) {
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => BookPage(bookId: b.id)));
  }

  /// Straight back in: the reader at the saved spot, or the player.
  Future<void> _resume(Book b) async {
    final ab = app.audio.audiobookForBook(b.id);
    if (b.isAudio) {
      if (ab == null) {
        _open(b); // nothing to play: show the book page
        return;
      }
      await app.player.openAudiobook(ab);
      if (mounted) openPlayer(context);
    } else if (mounted) {
      Navigator.of(context).push(MaterialPageRoute(builder: (_) => ReaderScreen(book: b)));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app.library.changes,
      builder: (context, _) {
        _refreshQuery();
        final books = _books;
        final cont = _cont;
        final langs = _langs;
        return Scaffold(
          appBar: AppBar(
            title: _searching
                ? TextField(
                    autofocus: true,
                    decoration: const InputDecoration(hintText: 'Title, author or series', border: InputBorder.none),
                    onChanged: (v) => setState(() => _query = v),
                  )
                : const Text('Library'),
            actions: [
              IconButton(
                tooltip: _searching ? 'Close search' : 'Search',
                icon: Icon(_searching ? Icons.close : Icons.search),
                onPressed: () => setState(() {
                  _searching = !_searching;
                  if (!_searching) _query = '';
                }),
              ),
              IconButton(
                tooltip: _grid ? 'List view' : 'Grid view',
                icon: Icon(_grid ? Icons.view_list : Icons.grid_view),
                onPressed: () {
                  setState(() => _grid = !_grid);
                  app.settings.set('libraryGrid', _grid);
                },
              ),
              PopupMenuButton<String>(
                tooltip: 'More',
                onSelected: (v) {
                  if (v == 'scan') {
                    _scan();
                  } else {
                    setState(() => _sort = v);
                    app.settings.set('librarySort', v);
                  }
                },
                itemBuilder: (_) => [
                  CheckedPopupMenuItem(value: 'recent', checked: _sort == 'recent', child: const Text('Sort: recent')),
                  CheckedPopupMenuItem(value: 'title', checked: _sort == 'title', child: const Text('Sort: title')),
                  CheckedPopupMenuItem(value: 'author', checked: _sort == 'author', child: const Text('Sort: author / series')),
                  CheckedPopupMenuItem(value: 'added', checked: _sort == 'added', child: const Text('Sort: date added')),
                  const PopupMenuDivider(),
                  const PopupMenuItem(value: 'scan', child: Text('Scan library folder')),
                ],
              ),
            ],
            bottom: _busy ? const PreferredSize(preferredSize: Size.fromHeight(2), child: LinearProgressIndicator(minHeight: 2)) : null,
          ),
          // Labelled on phones too: a bare + does not tell a new user what it adds.
          floatingActionButton: FloatingActionButton.extended(onPressed: _addMenu, icon: const Icon(Icons.add), label: const Text('Add books')),
          body: LayoutBuilder(builder: (context, box) {
            // Grid geometry from the real content width: phones ~140dp
            // tiles, tablets ~180dp, with fixed tile heights so the grid never
            // measures children while scrolling.
            final wide = box.maxWidth >= 600;
            final hPad = box.maxWidth >= 900 ? 32.0 : (wide ? 24.0 : 16.0);
            const gap = 14.0;
            final target = wide ? 176.0 : 132.0;
            final content = box.maxWidth - hPad * 2;
            final cols = ((content + gap) / (target + gap)).floor().clamp(2, 10);
            final tileW = (content - gap * (cols - 1)) / cols;
            final textH = MediaQuery.textScalerOf(context).scale(20) + MediaQuery.textScalerOf(context).scale(17);
            final tileH = tileW * 1.5 + 6 + textH + 4;
            return CustomScrollView(cacheExtent: 800, slivers: [
            if (cont.isNotEmpty) ...[
              const SliverToBoxAdapter(child: SectionHeader('Continue')),
              SliverToBoxAdapter(
                child: SizedBox(
                  height: 132,
                  child: ListView.separated(
                    padding: EdgeInsets.symmetric(horizontal: hPad),
                    scrollDirection: Axis.horizontal,
                    itemCount: cont.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 12),
                    itemBuilder: (c, i) => _ContinueCard(book: cont[i], onOpen: () => _open(cont[i]), onResume: () => _resume(cont[i])),
                  ),
                ),
              ),
            ],
            SliverToBoxAdapter(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: EdgeInsets.fromLTRB(hPad, 12, hPad, 8),
                child: Row(children: [
                  for (final f in const [('all', 'All'), ('reading', 'Reading'), ('finished', 'Finished'), ('audio', 'Audio'), ('web', 'Web')])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: FilterChip(
                        label: Text(f.$2),
                        selected: _filter == f.$1,
                        onSelected: (_) => setState(() => _filter = f.$1),
                      ),
                    ),
                  if (langs.length > 1)
                    for (final l in langs)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: FilterChip(
                          label: Text(langName(l)),
                          selected: _lang == l,
                          onSelected: (v) => setState(() => _lang = v ? l : null),
                        ),
                      ),
                ]),
              ),
            ),
            if (books.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: EmptyState(
                  icon: Icons.auto_stories_outlined,
                  title: _query.isNotEmpty || _filter != 'all' ? 'Nothing matches' : 'Your library is empty',
                  message: _query.isNotEmpty
                      ? 'Try another word, or close the search to see all your books.'
                      : switch (_filter) {
                          'reading' => 'Books you have started appear here. Open a book and tap Read.',
                          'finished' => 'Books you finish appear here. You can also mark one as finished from the ⋮ menu on its page.',
                          'audio' => 'Add an M4B or MP3 file, or open one of your books and tap Generate audiobook.',
                          'web' => 'Stories saved from a link appear here. Tap Add books, then Add a story from a link.',
                          _ => 'Add an ebook or audiobook from your phone, or a story from a web link.',
                        },
                  action: _query.isEmpty && _filter == 'all'
                      ? Column(mainAxisSize: MainAxisSize.min, children: [
                          FilledButton.icon(onPressed: _addMenu, icon: const Icon(Icons.add), label: const Text('Add books')),
                          TextButton(onPressed: () => openTutorial(context), child: const Text('Show me how it works')),
                        ])
                      : null,
                ),
              )
            else if (_grid)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 96),
                sliver: SliverGrid.builder(
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    mainAxisExtent: tileH,
                    crossAxisSpacing: gap,
                    mainAxisSpacing: gap,
                  ),
                  itemCount: books.length,
                  itemBuilder: (c, i) {
                    final b = books[i];
                    return InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => _open(b),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        BookCover(book: b, heroTag: 'cover-${b.id}'),
                        const SizedBox(height: 6),
                        Text(b.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(c).textTheme.labelLarge),
                        Text(b.author, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(c).textTheme.bodySmall),
                      ]),
                    );
                  },
                ),
              )
            else
              SliverPadding(
                padding: EdgeInsets.only(left: hPad - 16, right: hPad - 16, bottom: 96),
                sliver: SliverFixedExtentList(
                itemExtent: 72,
                delegate: SliverChildBuilderDelegate(childCount: books.length, (c, i) {
                  final b = books[i];
                  return ListTile(
                    leading: SizedBox(width: 40, child: BookCover(book: b, showBadges: false, heroTag: 'cover-${b.id}')),
                    title: Text(b.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(
                      [b.author, if (b.series != null) b.series!, if (b.progress > 0) '${(b.progress * 100).round()}%'].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (b.hasNewChapters) const Icon(Icons.fiber_new, size: 20),
                      if (b.isAudio || b.hasAudio) const Icon(Icons.headphones, size: 18),
                    ]),
                    onTap: () => _open(b),
                  );
                }),
              ),
              ),
          ]);
          }),
        );
      },
    );
  }
}

/// A book in progress: cover, title, how far, and a Resume button that skips
/// the book page.
class _ContinueCard extends StatelessWidget {
  const _ContinueCard({required this.book, required this.onOpen, required this.onResume});
  final Book book;
  final VoidCallback onOpen;
  final VoidCallback onResume;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final s = t.colorScheme;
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
              BookCover(book: book, width: 64, showBadges: false, heroTag: 'cover-c-${book.id}'),
              const SizedBox(width: 16),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
                  Text(book.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: t.textTheme.titleSmall?.copyWith(fontFamily: 'serif')),
                  const SizedBox(height: 2),
                  Text(book.author, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.textTheme.bodySmall?.copyWith(color: s.onSurfaceVariant)),
                  const Spacer(),
                  Row(children: [
                    Expanded(child: LinearProgressIndicator(value: book.progress.clamp(0.0, 1.0).toDouble(), minHeight: 4)),
                    const SizedBox(width: 8),
                    Text('$pct%', style: t.textTheme.labelSmall),
                  ]),
                ]),
              ),
              IconButton.filledTonal(
                tooltip: book.isAudio ? 'Resume listening' : 'Resume reading',
                icon: Icon(book.isAudio ? Icons.headphones : Icons.play_arrow_rounded),
                onPressed: onResume,
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
