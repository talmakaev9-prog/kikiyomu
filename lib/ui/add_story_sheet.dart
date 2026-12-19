import 'dart:io';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../web/downloader.dart';
import '../web/story_source.dart';
import 'browser_screen.dart';
import 'widgets.dart';

Future<void> showAddStorySheet(BuildContext context, {String? initialUrl}) => showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
        child: AddStorySheet(initialUrl: initialUrl),
      ),
    );

/// Shows the detected site, title, author, chapter and word count before
/// downloading, with Follow and "make audio for new chapters" switches.
class AddStorySheet extends StatefulWidget {
  const AddStorySheet({super.key, this.initialUrl});
  final String? initialUrl;

  @override
  State<AddStorySheet> createState() => _AddStorySheetState();
}

class _AddStorySheetState extends State<AddStorySheet> {
  AppServices get app => AppServices.I;
  late final _url = TextEditingController(text: widget.initialUrl ?? '');
  StoryPreview? _preview;
  String? _error;
  bool _needsBrowser = false;
  Uri? _browserUrl;
  bool _loading = false;
  bool _follow = true;
  bool _autoAudio = false;

  @override
  void initState() {
    super.initState();
    if (widget.initialUrl != null) WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  Uri? get _parsed {
    final t = _url.text.trim();
    final m = RegExp(r'https?://[^\s<>"]+').firstMatch(t);
    return m == null ? null : Uri.tryParse(m.group(0)!);
  }

  Future<void> _check() async {
    final u = _parsed;
    if (u == null) {
      setState(() => _error = 'Paste a link that starts with http:// or https://');
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _preview = null;
      _needsBrowser = false;
    });
    try {
      final pv = await app.downloader.preview(u);
      setState(() => _preview = pv);
    } on StoryError catch (e) {
      setState(() {
        _error = e.message;
        _needsBrowser = e.needsBrowser;
        _browserUrl = e.browserUrl ?? u;
      });
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _download() async {
    final pv = _preview!;
    if (pv.collection != null) {
      final ok = await confirm(context, 'Download ${pv.collection!.length} works?',
          'They are fetched one at a time, slowly, and each becomes its own book.', ok: 'Download all');
      if (!ok) return;
    }
    app.downloader.enqueue(_parsed!, follow: _follow, autoAudio: _autoAudio, title: pv.meta?.title);
    if (mounted) {
      Navigator.pop(context);
      toast(context, 'Added to the queue');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final m = _preview?.meta;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Add a story', style: t.textTheme.titleLarge),
        const SizedBox(height: 12),
        TextField(
          controller: _url,
          keyboardType: TextInputType.url,
          decoration: InputDecoration(
            labelText: 'Story link',
            hintText: 'https://archiveofourown.org/works/…',
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(icon: const Icon(Icons.search), tooltip: 'Check', onPressed: _loading ? null : _check),
          ),
          onSubmitted: (_) => _check(),
        ),
        const SizedBox(height: 12),
        if (_loading) const LinearProgressIndicator(),
        if (_error != null) ...[
          Text(_error!, style: TextStyle(color: t.colorScheme.error)),
          if (_needsBrowser && !Platform.isLinux)
            TextButton.icon(
              icon: const Icon(Icons.open_in_browser),
              label: const Text('Open in the in-app browser'),
              onPressed: () async {
                await Navigator.of(context).push(MaterialPageRoute(builder: (_) => BrowserScreen(url: _browserUrl!)));
                _check();
              },
            ),
        ],
        if (_preview != null && _preview!.collection != null) ...[
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.collections_bookmark_outlined),
            title: Text('${_preview!.source.label} series'),
            subtitle: Text('${_preview!.collection!.length} works'),
          ),
        ],
        if (m != null) ...[
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(_preview!.source.label, style: t.textTheme.labelMedium?.copyWith(color: t.colorScheme.primary)),
                const SizedBox(height: 4),
                Text(m.title, style: t.textTheme.titleMedium),
                Text(m.author, style: t.textTheme.bodyMedium),
                const SizedBox(height: 8),
                Wrap(spacing: 8, runSpacing: 4, children: [
                  if (m.chapterCount != null) Chip(label: Text('${m.chapterCount} chapters')),
                  if (_preview!.source.crawls && m.chapterCount == null) const Chip(label: Text('Follows "next" links')),
                  if (m.words != null) Chip(label: Text('${(m.words! / 1000).toStringAsFixed(0)}k ${m.language == 'ja' ? 'chars' : 'words'}')),
                  Chip(label: Text(m.complete ? 'Complete' : 'Ongoing')),
                  if (m.language.isNotEmpty) Chip(label: Text(langName(m.language))),
                  if (m.rating != null) Chip(label: Text(m.rating!)),
                ]),
                if (m.summary.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(m.summary, maxLines: 5, overflow: TextOverflow.ellipsis, style: t.textTheme.bodySmall),
                ],
                if (_preview!.existingBookId != null) ...[
                  const SizedBox(height: 8),
                  Text('Already in your library; downloading again refreshes it in place.', style: t.textTheme.bodySmall),
                ],
              ]),
            ),
          ),
        ],
        if (_preview != null) ...[
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Follow for new chapters'),
            value: _follow,
            onChanged: (v) => setState(() => _follow = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Make audio for new chapters'),
            subtitle: const Text('After the first audiobook is generated'),
            value: _autoAudio,
            onChanged: _follow ? (v) => setState(() => _autoAudio = v) : null,
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(onPressed: _download, icon: const Icon(Icons.download), label: const Text('Download')),
          ),
        ] else
          Text(
            'Downloads are started by you, one story at a time, with pauses between pages. '
            'Use a site recipe (Settings → Story sites) for sites the generic reader gets wrong.',
            style: t.textTheme.bodySmall,
          ),
      ]),
    );
  }
}
