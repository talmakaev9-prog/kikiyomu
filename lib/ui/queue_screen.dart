import 'package:flutter/material.dart';

import '../app_state.dart';
import '../audio/player_screen.dart';
import '../tts/scheduler.dart';
import '../web/downloader.dart';
import 'browser_screen.dart';
import 'generate_sheet.dart';
import 'widgets.dart';

/// One card per job: story downloads, update checks and audiobook generation.
class QueueScreen extends StatelessWidget {
  const QueueScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppServices.I;
    return Scaffold(
      appBar: AppBar(title: const Text('Queue')),
      body: ListenableBuilder(
        listenable: Listenable.merge([app.tts.changes, app.downloader.changes, app.tts.status, app.downloader.waitingMessage]),
        builder: (context, _) {
          final jobs = app.tts.jobs().where((j) => j.status != 'dismissed').toList();
          final positions = app.tts.queuePositions();
          // Working first, then the line in order, then paused, then finished.
          int rank(TtsJob j) => switch (j.status) {
                'running' || 'uploading' => 0,
                'queued' => 1,
                'waiting' || 'paused' || 'paused_timeout' => 2,
                'failed' => 3,
                _ => 4,
              };
          jobs.sort((a, b) {
            final r = rank(a).compareTo(rank(b));
            if (r != 0) return r;
            if (a.status == 'queued') return (positions[a.id] ?? 999).compareTo(positions[b.id] ?? 999);
            return b.id.compareTo(a.id);
          });
          final active = jobs.where((j) => rank(j) <= 2).length;
          final stopped = jobs.where((j) => rank(j) == 2).length;
          final downloads = app.downloader.jobs();
          if (jobs.isEmpty && downloads.isEmpty) {
            return const EmptyState(
              icon: Icons.queue_music_outlined,
              title: 'Nothing in the queue',
              message: 'Audiobook generation, story downloads and update checks show up here.',
            );
          }
          return Readable(child: ListView(padding: const EdgeInsets.only(bottom: 24), children: [
            if (jobs.isNotEmpty) const SectionHeader('Audiobooks'),
            if (jobs.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                child: Row(children: [
                  Expanded(
                    child: Text(
                      active == 0 ? 'Nothing generating' : '$active in the queue${stopped > 0 ? ' · $stopped paused or waiting' : ''}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                  if (stopped > 0)
                    TextButton.icon(onPressed: app.tts.resumeAll, icon: const Icon(Icons.play_arrow), label: const Text('Resume all')),
                ]),
              ),
            for (final j in jobs) _TtsCard(job: j, position: positions[j.id]),
            if (downloads.isNotEmpty) const SectionHeader('Stories'),
            for (final d in downloads) _DownloadCard(job: d),
          ]));
        },
      ),
    );
  }
}

class _TtsCard extends StatelessWidget {
  const _TtsCard({required this.job, this.position});
  final TtsJob job;
  final int? position;

  @override
  Widget build(BuildContext context) {
    final app = AppServices.I;
    final t = Theme.of(context);
    final frac = job.total == 0 ? 0.0 : job.done / job.total;
    final chapters = app.tts.chapterStates(job.id);
    final encoded = chapters.where((c) => c['status'] == 'encoded').length;
    final server = job.onServer;
    final running = job.status == 'running' || job.status == 'uploading';
    final book = app.library.bookById(job.bookId);
    final info = job.serverInfo;
    String statusText;
    if (server) {
      statusText = _serverStatus(job, info);
    } else {
      statusText = _phoneStatus(app, job);
    }
    final serverState = info['status'] as String?;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(
              server ? Icons.dns_outlined : (job.mode == 'append' ? Icons.playlist_add : Icons.graphic_eq),
              color: t.colorScheme.primary,
            ),
            const SizedBox(width: 8),
            Expanded(child: Text(job.title ?? 'Audiobook', style: t.textTheme.titleMedium, maxLines: 1, overflow: TextOverflow.ellipsis)),
            PopupMenuButton<String>(
              onSelected: (v) {
                switch (v) {
                  case 'delete':
                    app.tts.deleteJob(job.id);
                  case 'cancel':
                    confirmCancelGeneration(context, job.id);
                }
              },
              itemBuilder: (_) => [
                if (running || job.status == 'queued' || job.status == 'paused') const PopupMenuItem(value: 'cancel', child: Text('Cancel')),
                if (!running || server) const PopupMenuItem(value: 'delete', child: Text('Remove from queue')),
              ],
            ),
          ]),
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: job.status == 'done' ? 1 : (job.status == 'uploading' ? null : frac),
            borderRadius: BorderRadius.circular(4),
          ),
          const SizedBox(height: 6),
          Text(
            server
                ? 'On the server · ${job.done}/${job.total} parts · ${info['chaptersEncoded'] ?? 0}/${chapters.length} chapters · $encoded downloaded'
                : '${job.done}/${job.total} parts · $encoded/${chapters.length} chapters',
            style: t.textTheme.bodySmall,
          ),
          Text(statusText, style: t.textTheme.bodySmall?.copyWith(color: job.status == 'failed' ? t.colorScheme.error : null)),
          const SizedBox(height: 4),
          Wrap(spacing: 4, children: [
            if (!server && !running && const {'queued', 'waiting', 'paused', 'paused_timeout', 'failed'}.contains(job.status))
              FilledButton.tonalIcon(
                onPressed: () => app.tts.runNow(job.id),
                icon: const Icon(Icons.play_circle_outline),
                label: const Text('Run now'),
              ),
            if (!server && running && (app.tts.status.value ?? '').contains('Run now'))
              FilledButton.tonalIcon(
                onPressed: () => app.tts.runNow(job.id),
                icon: const Icon(Icons.bolt),
                label: const Text('Run now'),
              ),
            if ((running || job.status == 'queued') && job.status != 'uploading' && serverState != 'ready' && serverState != 'stitching')
              TextButton.icon(onPressed: () => app.tts.pause(job.id), icon: const Icon(Icons.pause), label: const Text('Pause')),
            if ((running || const {'queued', 'paused', 'paused_timeout', 'waiting'}.contains(job.status)) && job.status != 'uploading')
              TextButton.icon(
                onPressed: () => confirmCancelGeneration(context, job.id),
                icon: const Icon(Icons.stop),
                label: const Text('Cancel'),
              ),
            if (job.status == 'paused' || job.status == 'paused_timeout' || job.status == 'waiting')
              TextButton.icon(
                onPressed: () => app.tts.resume(job.id),
                icon: const Icon(Icons.play_arrow),
                label: Text(server ? 'Resume' : 'Resume (in line)'),
              ),
            if ((job.failed > 0 || job.status == 'failed') && !(server && job.serverSession == null))
              TextButton.icon(onPressed: () => app.tts.retryFailed(job.id), icon: const Icon(Icons.refresh), label: const Text('Retry failed')),
            if (server && const {'queued', 'running', 'paused', 'failed'}.contains(job.status))
              TextButton.icon(
                onPressed: () => app.serverBuilds.sync(),
                icon: const Icon(Icons.sync),
                label: const Text('Check now'),
              ),
            if (encoded > 0 && job.status != 'done' && book != null)
              TextButton.icon(
                onPressed: () async {
                  await app.player.openParts(book);
                  if (context.mounted) Navigator.of(context).push(MaterialPageRoute(builder: (_) => const PlayerScreen()));
                },
                icon: const Icon(Icons.headphones),
                label: const Text('Play finished chapters'),
              ),
            if (job.status == 'done' && book != null)
              TextButton.icon(
                onPressed: () async {
                  final ab = app.audio.audiobookForBook(book.id);
                  if (ab == null) return;
                  await app.player.openAudiobook(ab);
                  if (context.mounted) Navigator.of(context).push(MaterialPageRoute(builder: (_) => PlayerScreen(audiobook: ab)));
                },
                icon: const Icon(Icons.play_arrow),
                label: const Text('Listen'),
              ),
            if (job.status == 'done' && book != null && app.audio.audiobookForBook(book.id) != null)
              TextButton.icon(
                onPressed: () => confirmDeleteAudiobook(context, book),
                icon: const Icon(Icons.delete_outline),
                label: const Text('Delete audiobook'),
              ),
          ]),
        ]),
      ),
    );
  }

  static String _fmtEta(int s) {
    if (s < 90) return '${s}s';
    if (s < 5400) return '${(s / 60).round()} min';
    return '${(s / 3600).toStringAsFixed(1)} h';
  }

  String _serverStatus(TtsJob job, Map<String, dynamic> info) {
    final note = info['note'] as String?;
    final st = info['status'] as String?;
    final eta = (info['eta'] as num?)?.toInt();
    final pos = (info['position'] as num?)?.toInt();
    String base;
    switch (job.status) {
      case 'uploading':
        base = 'Uploading the book to the server…';
      case 'queued':
        base = pos == null
            ? 'Waiting on the server'
            : pos == 0
                ? 'Next on the server'
                : '$pos ${pos == 1 ? 'book' : 'books'} ahead on the server';
        if (eta != null) base += ' · about ${_fmtEta(eta)}';
      case 'running':
        base = switch (st) {
          'stitching' => 'The server is writing the audiobook',
          'ready' => 'Ready on the server · downloading',
          _ => 'Generating on the server${eta == null ? '' : ' · ${_fmtEta(eta)} left'}',
        };
      case 'paused':
        base = job.error ?? 'Paused on the server';
      case 'done':
        base = job.mode == 'append' ? 'New chapters added (built on the server)' : 'Done · ${fmtMs(job.audioMs)} of audio · built on the server';
      case 'failed':
        base = job.error ?? 'Failed on the server';
      case 'cancelled':
        base = 'Cancelled';
      default:
        base = job.status;
    }
    if (job.error != null && job.status != 'paused' && job.status != 'failed') base += '\n${job.error}';
    if (note != null && note.isNotEmpty) base += '\n$note';
    return base;
  }

  String _phoneStatus(AppServices app, TtsJob job) {
    String statusText;
    switch (job.status) {
      case 'running':
        statusText = app.tts.status.value ?? 'Working…';
      case 'queued':
        statusText = position == null ? 'Waiting to start' : (position == 1 ? 'Next in line' : '#$position in line');
      case 'paused':
        statusText = 'Paused';
      case 'paused_timeout':
        statusText = job.error ?? 'Paused';
      case 'waiting':
        statusText = job.error ?? 'Waiting';
      case 'done':
        statusText = job.mode == 'append' ? 'New chapters added' : 'Done · ${fmtMs(job.audioMs)} of audio';
      case 'failed':
        statusText = job.error ?? 'Failed';
      case 'cancelled':
        statusText = 'Cancelled';
      default:
        statusText = job.status;
    }
    return statusText;
  }
}

class _DownloadCard extends StatelessWidget {
  const _DownloadCard({required this.job});
  final DownloadJob job;

  @override
  Widget build(BuildContext context) {
    final app = AppServices.I;
    final t = Theme.of(context);
    final running = job.status == 'running';
    final waiting = running ? app.downloader.waitingMessage.value : null;
    final title = job.title ?? Uri.tryParse(job.url)?.host ?? job.url;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(job.kind == 'update' ? Icons.update : Icons.download, color: t.colorScheme.primary),
            const SizedBox(width: 8),
            Expanded(child: Text(title, style: t.textTheme.titleMedium, maxLines: 1, overflow: TextOverflow.ellipsis)),
            if (!running)
              IconButton(tooltip: 'Dismiss', icon: const Icon(Icons.close), onPressed: () => app.downloader.dismiss(job.id)),
          ]),
          if (running) ...[
            const SizedBox(height: 8),
            LinearProgressIndicator(value: job.total > 0 ? job.progress / job.total : null, borderRadius: BorderRadius.circular(4)),
          ],
          const SizedBox(height: 6),
          Text(
            waiting ??
                switch (job.status) {
                  'queued' => 'Queued',
                  'running' => job.message ?? 'Working…',
                  'done' => job.message ?? 'Done',
                  'failed' => job.error ?? 'Failed',
                  'needs_browser' => job.error ?? 'Needs the in-app browser',
                  'cancelled' => 'Cancelled',
                  _ => job.status,
                },
            style: t.textTheme.bodySmall?.copyWith(color: job.status == 'failed' || job.status == 'needs_browser' ? t.colorScheme.error : null),
          ),
          Wrap(spacing: 4, children: [
            if (running || job.status == 'queued')
              TextButton.icon(onPressed: () => app.downloader.cancel(job.id), icon: const Icon(Icons.stop), label: const Text('Cancel')),
            if (job.status == 'failed' || job.status == 'cancelled')
              TextButton.icon(onPressed: () => app.downloader.retry(job.id), icon: const Icon(Icons.refresh), label: const Text('Retry')),
            if (job.status == 'needs_browser')
              TextButton.icon(
                onPressed: () async {
                  final u = Uri.tryParse(job.message ?? job.url) ?? Uri.parse(job.url);
                  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => BrowserScreen(url: u)));
                  app.downloader.retry(job.id);
                },
                icon: const Icon(Icons.open_in_browser),
                label: const Text('Open browser'),
              ),
          ]),
        ]),
      ),
    );
  }
}
