import 'dart:io';
import 'dart:isolate';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../audio/audiobook_pack.dart';
import '../audio/player_screen.dart';
import '../core/debug_log.dart';
import '../core/models.dart';
import '../core/native.dart';
import '../epub/epub.dart';
import '../reader/reader_screen.dart';
import '../tts/scheduler.dart';
import 'generate_sheet.dart';
import 'theme.dart';
import 'widgets.dart';

/// The hub: read, listen or start a generation.
class BookPage extends StatefulWidget {
  const BookPage({super.key, required this.bookId});
  final int bookId;

  @override
  State<BookPage> createState() => _BookPageState();
}

class _BookPageState extends State<BookPage> {
  AppServices get app => AppServices.I;
  ColorScheme? _scheme;
  List<EpubTocItem> _toc = [];

  @override
  void initState() {
    super.initState();
    final b = app.library.bookById(widget.bookId);
    DebugLog.info('book', 'Book page: "${b?.title}" (${b?.format})');
    if (b != null) _loadToc(b);
  }

  Brightness? _schemeFor;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The cover's colours in the app's brightness (not the phone's), and again
    // if the theme changes while the page is open.
    final br = Theme.of(context).brightness;
    if (br == _schemeFor) return;
    _schemeFor = br;
    final b = app.library.bookById(widget.bookId);
    if (b != null) _loadScheme(b, br);
  }

  Future<void> _loadScheme(Book b, Brightness brightness) async {
    final cp = app.library.coverPath(b);
    if (cp == null || !File(cp).existsSync()) return;
    try {
      final s = await ColorScheme.fromImageProvider(provider: FileImage(File(cp)), brightness: brightness);
      // A newer load (theme changed meanwhile) wins.
      if (mounted && brightness == _schemeFor) setState(() => _scheme = s);
    } catch (_) {}
  }

  Future<void> _loadToc(Book b) async {
    if (b.format != 'epub') return;
    try {
      final toc = await _readToc(app.library.absPath(b));
      if (mounted) setState(() => _toc = toc);
    } catch (e) {
      DebugLog.info('book', 'No table of contents for "${b.title}": $e');
    }
  }

  void _read(Book b, {String? href}) =>
      Navigator.of(context).push(MaterialPageRoute(builder: (_) => ReaderScreen(book: b, initialHref: href)));

  Future<void> _listen(Book b) async {
    final ab = app.audio.audiobookForBook(b.id);
    if (ab == null) return;
    await app.player.openAudiobook(ab);
    if (mounted) openPlayer(context);
  }

  Future<void> _playParts(Book b) async {
    await app.player.openParts(b);
    if (mounted) openPlayer(context);
  }

  Future<void> _edit(Book b) async {
    final title = TextEditingController(text: b.title);
    final author = TextEditingController(text: b.author);
    final series = TextEditingController(text: b.series ?? '');
    var lang = b.language;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('Edit details'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(controller: title, decoration: const InputDecoration(labelText: 'Title')),
              TextField(controller: author, decoration: const InputDecoration(labelText: 'Author')),
              TextField(controller: series, decoration: const InputDecoration(labelText: 'Series')),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: languageNames.containsKey(lang) ? lang : '',
                decoration: const InputDecoration(labelText: 'Language'),
                items: [for (final e in languageNames.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) => setD(() => lang = v ?? ''),
              ),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
          ],
        ),
      ),
    );
    if (ok == true) {
      app.library.updateMeta(b.id, title: title.text.trim(), author: author.text.trim(), series: series.text.trim(), language: lang);
    }
  }

  Future<void> _exportNotes(Book b) async {
    final md = app.library.annotationsMarkdown(b);
    final path = p.join(app.paths.cache, '${b.title.replaceAll(RegExp(r'[^\w\- ]'), '_')} - notes.md');
    await File(path).writeAsString(md);
    await Native.saveFile(path, p.basename(path), mimeType: 'text/markdown');
  }

  /// A ZIP anyone can unzip and play; Kikiyomu imports it with read-along.
  Future<void> _exportAudiobook(Book b) async {
    toast(context, 'Preparing the audiobook ZIP…');
    String? path;
    try {
      path = await AudiobookPack(app).export(b);
      final ok = await Native.saveFile(path, p.basename(path), mimeType: 'application/zip');
      if (mounted && ok) toast(context, 'Audiobook exported');
    } catch (e) {
      if (mounted) toast(context, 'Export failed: $e');
    } finally {
      if (path != null) {
        try {
          await File(path).delete();
        } catch (_) {}
      }
    }
  }

  Future<void> _delete(Book b) async {
    final ok = await confirm(context, 'Remove "${b.title}"?',
        'The book file, its generated audiobook, progress and bookmarks are deleted from the library folder.',
        ok: 'Delete', destructive: true);
    if (!ok) return;
    if (app.player.nowPlaying.value?.bookId == b.id) await app.player.stop();
    await app.library.deleteBook(b);
    if (mounted) Navigator.pop(context);
  }

  Future<void> _pronunciations(Book b) async {
    final current = app.tts.pronunciations(b.id);
    final ctrl = TextEditingController(text: current.entries.map((e) => '${e.key} = ${e.value}').join('\n'));
    final r = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Pronunciations'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('One per line: written = spoken. Applied before speech, e.g. "Kirito = キリト" or "Hermione = Her-my-oh-nee".'),
          const SizedBox(height: 12),
          TextField(controller: ctrl, maxLines: 8, minLines: 4, decoration: const InputDecoration(border: OutlineInputBorder())),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Save')),
        ],
      ),
    );
    if (r == null) return;
    final map = <String, String>{};
    for (final line in r.split('\n')) {
      final i = line.indexOf('=');
      if (i > 0) map[line.substring(0, i).trim()] = line.substring(i + 1).trim();
    }
    app.tts.setPronunciations(b.id, map);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([app.library.changes, app.tts.changes, app.downloader.changes]),
      builder: (context, _) {
        final b = app.library.bookById(widget.bookId);
        if (b == null) return const Scaffold(body: Center(child: Text('Book removed')));
        final appTheme = Theme.of(context);
        final oled = isOled(appTheme);
        final cover = _scheme;
        final scheme = cover == null ? appTheme.colorScheme : (oled ? oledScheme(cover) : cover);
        final bg = oled ? Colors.black : Color.alphaBlend(scheme.primary.withValues(alpha: 0.06), scheme.surface);
        final ab = app.audio.audiobookForBook(b.id);
        final job = app.tts.activeJobForBook(b.id);
        final parts = job != null ? app.tts.encodedParts(b.id) : const <AudioChapter>[];
        final src = app.downloader.sourceForBook(b.id);
        final annotations = app.library.annotations(b.id);
        // No audiobooks from PDFs: their text (page layout, headers, columns)
        // does not read aloud well.
        final canGen = !b.isAudio && !b.isPdf && canGenerateLanguage(b.language);
        // Fades from the app's colours to the cover's once they are worked out.
        return AnimatedTheme(
          duration: motion(context, 280),
          curve: kEase,
          data: cover == null ? appTheme : themeFrom(scheme, oled: oled),
          child: Builder(builder: (context) {
            final t = Theme.of(context);
            return Scaffold(
              backgroundColor: bg,
              appBar: AppBar(
                backgroundColor: Colors.transparent,
                actions: [
                  PopupMenuButton<String>(
                    onSelected: (v) {
                      switch (v) {
                        case 'edit':
                          _edit(b);
                        case 'notes':
                          _exportNotes(b);
                        case 'pron':
                          _pronunciations(b);
                        case 'export_audio':
                          _exportAudiobook(b);
                        case 'delete_audio':
                          confirmDeleteAudiobook(context, b);
                        case 'finished':
                          app.library.setFinished(b.id, !b.finished);
                        case 'delete':
                          _delete(b);
                      }
                    },
                    itemBuilder: (_) => [
                      const PopupMenuItem(value: 'edit', child: Text('Edit details')),
                      if (annotations.isNotEmpty) const PopupMenuItem(value: 'notes', child: Text('Export notes as Markdown')),
                      if (!b.isAudio && !b.isPdf) const PopupMenuItem(value: 'pron', child: Text('Pronunciations for audio')),
                      if (AudiobookPack(app).audioFile(b) != null)
                        const PopupMenuItem(value: 'export_audio', child: Text('Export audiobook (.zip)')),
                      if (ab != null && !b.isAudio) const PopupMenuItem(value: 'delete_audio', child: Text('Delete audiobook')),
                      PopupMenuItem(value: 'finished', child: Text(b.finished ? 'Mark as unread' : 'Mark as finished')),
                      const PopupMenuItem(value: 'delete', child: Text('Delete')),
                    ],
                  ),
                ],
              ),
              body: LayoutBuilder(builder: (context, box) {
                final tabs = TabBar(tabs: [
                          const Tab(text: 'Chapters'),
                          Tab(text: 'Notes (${annotations.length})'),
                          const Tab(text: 'Details'),
                        ]);
                final header = AnimatedSize(
                  duration: motion(context, 240),
                  curve: kEase,
                  alignment: Alignment.topCenter,
                  child: Column(children: [
                          Center(child: BookCover(book: b, width: 180, showBadges: false, heroTag: 'cover-${b.id}', shadow: true)),
                          const SizedBox(height: 16),
                          Text(b.title, style: t.textTheme.headlineSmall, textAlign: TextAlign.center),
                          const SizedBox(height: 4),
                          Text(b.author, style: t.textTheme.titleMedium?.copyWith(color: scheme.onSurfaceVariant)),
                          if (b.series != null)
                            Text('${b.series}${b.seriesIndex != null ? ' #${b.seriesIndex!.toStringAsFixed(b.seriesIndex! % 1 == 0 ? 0 : 1)}' : ''}',
                                style: t.textTheme.bodyMedium),
                          const SizedBox(height: 8),
                          Wrap(spacing: 8, alignment: WrapAlignment.center, children: [
                            Chip(label: Text(b.format.toUpperCase())),
                            if (b.language.isNotEmpty) Chip(label: Text(langName(b.language))),
                            if (b.progress > 0) Chip(label: Text('${(b.progress * 100).round()}% read')),
                            if (b.wordCount != null) Chip(label: Text('${(b.wordCount! / 1000).toStringAsFixed(0)}k words')),
                          ]),
                          const SizedBox(height: 12),
                          Wrap(spacing: 12, runSpacing: 8, alignment: WrapAlignment.center, children: [
                            if (!b.isAudio)
                              FilledButton.icon(
                                onPressed: () => _read(b),
                                icon: const Icon(Icons.menu_book),
                                label: Text(b.progress > 0 && !b.finished ? 'Continue · ${(b.progress * 100).round()}%' : 'Read'),
                              ),
                            if (ab != null)
                              FilledButton.tonalIcon(onPressed: () => _listen(b), icon: const Icon(Icons.headphones), label: const Text('Listen')),
                            if (!b.isAudio && !b.isPdf && job == null)
                              OutlinedButton.icon(
                                // Amber: the one "make something" action on the page.
                                style: ab == null ? OutlinedButton.styleFrom(backgroundColor: scheme.tertiaryContainer, foregroundColor: scheme.onTertiaryContainer, side: BorderSide.none) : null,
                                onPressed: canGen
                                    ? () => showGenerateSheet(context, b)
                                    : () => showDialog(
                                          context: context,
                                          builder: (ctx) => AlertDialog(
                                            title: const Text('No audio for this language'),
                                            content: Text(
                                                'There is no voice for ${langName(b.language)} books yet. They can still be read and looked up. If the language is wrong, change it with ⋮ → Edit details.'),
                                            actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
                                          ),
                                        ),
                                icon: const Icon(Icons.record_voice_over_outlined),
                                label: Text(ab == null ? 'Generate audiobook' : 'Regenerate'),
                              ),
                          ]),
                          if (job != null) ...[
                            const SizedBox(height: 12),
                            Card(
                              child: ListTile(
                                leading: const Icon(Icons.graphic_eq),
                                title: Text('Generating · ${job.total == 0 ? 0 : (job.done * 100 ~/ job.total)}%'),
                                subtitle: ValueListenableBuilder<String?>(
                                  valueListenable: app.tts.status,
                                  builder: (c, s, _) => Text(job.status == 'running' ? (s ?? 'Working…') : (job.error ?? job.status)),
                                ),
                                trailing: parts.isNotEmpty
                                    ? TextButton(onPressed: () => _playParts(b), child: Text('Play ${parts.length} ready'))
                                    : null,
                              ),
                            ),
                            Wrap(spacing: 8, alignment: WrapAlignment.center, children: [
                              if (job.status != 'running')
                                FilledButton.icon(
                                  onPressed: () => app.tts.runNow(job.id),
                                  icon: const Icon(Icons.play_circle_outline),
                                  label: const Text('Run now'),
                                ),
                              if (job.status == 'paused' || job.status == 'paused_timeout' || job.status == 'waiting')
                                FilledButton.tonalIcon(
                                  onPressed: () => app.tts.resume(job.id),
                                  icon: const Icon(Icons.play_arrow),
                                  label: const Text('Resume'),
                                )
                              else
                                OutlinedButton.icon(
                                  onPressed: () => app.tts.pause(job.id),
                                  icon: const Icon(Icons.pause),
                                  label: const Text('Pause'),
                                ),
                              OutlinedButton.icon(
                                onPressed: () => confirmCancelGeneration(context, job.id),
                                icon: const Icon(Icons.stop),
                                label: const Text('Cancel'),
                              ),
                            ]),
                          ],
                ]));
                final views = TabBarView(children: [_chapters(b, ab), _notes(b, annotations), _details(b, src)]);
                // Tablets: cover, actions and progress stay in view on the left.
                if (box.maxWidth >= 900) {
                  return DefaultTabController(
                    length: 3,
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      SizedBox(
                        width: 400,
                        child: SingleChildScrollView(padding: const EdgeInsets.fromLTRB(32, 8, 32, 32), child: header),
                      ),
                      VerticalDivider(width: 1, color: scheme.outlineVariant),
                      Expanded(
                        child: Column(children: [
                          Align(alignment: Alignment.centerLeft, child: tabs),
                          Expanded(child: views),
                        ]),
                      ),
                    ]),
                  );
                }
                return DefaultTabController(
                  length: 3,
                  child: NestedScrollView(
                    headerSliverBuilder: (c, _) => [
                      SliverToBoxAdapter(
                        // The cover's colour washes down from behind the cover.
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: oled
                                ? null
                                : LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [scheme.primaryContainer.withValues(alpha: 0.55), bg],
                                  ),
                          ),
                          child: Padding(padding: const EdgeInsets.fromLTRB(24, 0, 24, 8), child: header),
                        ),
                      ),
                      SliverPersistentHeader(pinned: true, delegate: _TabsHeader(tabs, bg)),
                    ],
                    body: views,
                  ),
                );
              }),
            );
          }),
        );
      },
    );
  }

  Widget _chapters(Book b, Audiobook? ab) {
    if (b.isAudio && ab != null) {
      return ListView(children: [
        for (var i = 0; i < ab.chapters.length; i++)
          ListTile(
            leading: Text('${i + 1}'),
            title: Text(ab.chapters[i].title),
            trailing: ab.chapters[i].durationMs > 0 ? Text(fmtMs(ab.chapters[i].durationMs)) : null,
            onTap: () async {
              await app.player.openAudiobook(ab);
              await app.player.goToChapter(i);
            },
          ),
      ]);
    }
    if (_toc.isEmpty) {
      return const Center(child: Padding(padding: EdgeInsets.all(24), child: Text('Open the book to see its contents.')));
    }
    return ListView(children: [for (final t in _toc) ListTile(title: Text(t.label), onTap: () => _read(b, href: t.href))]);
  }

  Widget _notes(Book b, List<Annotation> list) {
    if (list.isEmpty) {
      return const Center(
        child: Padding(padding: EdgeInsets.all(24), child: Text('Bookmarks, highlights and notes appear here.')),
      );
    }
    return ListView(children: [
      for (final a in list)
        ListTile(
          leading: Icon(switch (a.kind) {
            'bookmark' => Icons.bookmark,
            'audio' => Icons.headphones,
            'note' => Icons.sticky_note_2_outlined,
            _ => Icons.format_color_fill,
          }),
          title: Text(a.text ?? a.locator.chapterTitle ?? a.kind, maxLines: 3, overflow: TextOverflow.ellipsis),
          subtitle: Text([
            if (a.locator.chapterTitle != null) a.locator.chapterTitle!,
            '${(a.locator.totalProgression * 100).round()}%',
            if (a.note != null && a.note!.isNotEmpty) a.note!,
          ].join(' · ')),
          trailing: IconButton(tooltip: 'Delete', icon: const Icon(Icons.delete_outline), onPressed: () => _deleteNote(a)),
          onTap: () => _openNote(b, a),
        ),
    ]);
  }

  /// Jump to where a note was made: the player for audio bookmarks, the reader
  /// otherwise (a CFI spot opens the web reader, which is the one that knows CFIs).
  Future<void> _openNote(Book b, Annotation a) async {
    final loc = a.locator;
    if (a.kind == 'audio' || loc.audioMs != null) {
      final ab = app.audio.audiobookForBook(b.id);
      if (ab == null) return;
      await app.player.openAudiobook(ab, startAtMs: loc.audioMs ?? 0);
      if (mounted) openPlayer(context);
      return;
    }
    if (b.isAudio) return;
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => ReaderScreen(book: b, initialCfi: loc.cfi, initialHref: loc.cfi == null ? loc.chapterHref : null)));
  }

  /// Deleting a highlight or note by mistake is easy here, so it can be undone.
  void _deleteNote(Annotation a) {
    app.library.deleteAnnotation(a.id);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: const Text('Deleted'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () => app.library.addAnnotation(a.bookId, a.kind, a.locator, color: a.color, note: a.note, text: a.text),
        ),
      ));
  }

  Widget _details(Book b, WebSource? src) {
    final t = Theme.of(context);
    return ListView(padding: const EdgeInsets.all(16), children: [
      if (b.description != null && b.description!.isNotEmpty) ...[
        Text(b.description!, style: t.textTheme.bodyMedium),
        const SizedBox(height: 16),
      ],
      if (src != null) ...[
        Text('Web story', style: t.textTheme.titleSmall),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.public),
          title: Text(src.url, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: Text([
            '${src.chapterCount} chapters',
            if (src.status != null) src.status!,
            if (src.lastRemoteUpdate != null) 'updated ${src.lastRemoteUpdate}',
            if (src.lastCheck != null) 'checked ${DateTime.fromMillisecondsSinceEpoch(src.lastCheck!).toLocal().toString().split('.').first}',
          ].join(' · ')),
          onTap: () => Native.openUrl(src.url),
        ),
        Row(children: [
          FilledButton.tonalIcon(
            onPressed: () {
              app.downloader.enqueueUpdate(src);
              toast(context, 'Checking for new chapters…');
            },
            icon: const Icon(Icons.refresh),
            label: const Text('Check now'),
          ),
        ]),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Follow for updates'),
          value: src.followed,
          onChanged: (v) => app.downloader.setFollow(src, followed: v),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Make audio for new chapters'),
          subtitle: const Text('Only new chapters are generated and appended'),
          value: src.autoAudio,
          onChanged: (v) => app.downloader.setFollow(src, autoAudio: v),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Keep author notes'),
          value: src.includeNotes,
          onChanged: (v) => app.downloader.setFollow(src, includeNotes: v),
        ),
        const Divider(height: 32),
      ],
      Text('File', style: t.textTheme.titleSmall),
      const SizedBox(height: 4),
      SelectableText(b.path, style: t.textTheme.bodySmall),
      Text(formatBytes(b.size), style: t.textTheme.bodySmall),
      const SizedBox(height: 12),
      Text('Voice profile', style: t.textTheme.titleSmall),
      Text(app.voices.byId(b.voiceProfileId)?.name ?? 'Default for ${langName(b.language)}', style: t.textTheme.bodyMedium),
    ]);
  }
}

class _TabsHeader extends SliverPersistentHeaderDelegate {
  _TabsHeader(this.tabs, this.color);
  final TabBar tabs;
  final Color color;
  @override
  double get minExtent => tabs.preferredSize.height;
  @override
  double get maxExtent => tabs.preferredSize.height;
  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) => Container(color: color, child: tabs);
  @override
  bool shouldRebuild(covariant _TabsHeader old) => old.tabs != tabs || old.color != color;
}

/// Top-level chapters of an EPUB, parsed off the UI thread: unzipping a whole book there stalls the page.
Future<List<EpubTocItem>> _readToc(String path) =>
    Isolate.run(() => EpubFile.open(File(path).readAsBytesSync()).toc.where((t) => t.depth == 0).toList());
