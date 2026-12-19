import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/models.dart';
import '../core/native.dart';
import '../tts/kokoro_remote.dart';
import '../tts/scheduler.dart';
import '../tts/engine.dart';
import '../tts/kokoro_catalog.dart';
import '../tts/languages.dart';
import '../tts/server_builds.dart';
import 'voice_picker.dart';
import 'engine_badge.dart';
import 'widgets.dart';

Future<void> showGenerateSheet(BuildContext context, Book book) => showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => GenerateSheet(book: book),
    );

/// Where to build (this phone or Kikiyomu Server), voice, preview, and an
/// estimate of time and size before starting.
class GenerateSheet extends StatefulWidget {
  const GenerateSheet({super.key, required this.book});
  final Book book;

  @override
  State<GenerateSheet> createState() => _GenerateSheetState();
}

class _GenerateSheetState extends State<GenerateSheet> {
  AppServices get app => AppServices.I;
  int? _profileId;
  GenerationEstimate? _estimate;
  String? _error;
  bool _previewing = false;
  bool _starting = false;
  String? _previewText;

  /// 'phone' or 'server'.
  String _place = 'phone';
  ServerHealth? _health;
  List<Voice>? _serverVoices;
  String? _serverVoice;
  double _serverSpeed = 1.0;

  bool get _serverOk => _health != null && _health!.unavailableReason == null;

  String get _lang {
    final l = widget.book.language.split('-').first.toLowerCase();
    return l.isEmpty ? 'en' : l;
  }

  @override
  void initState() {
    super.initState();
    _profileId = app.voices.forLang(_lang, bookProfileId: widget.book.voiceProfileId)?.id;
    app.tts.estimate(widget.book).then((e) {
      if (mounted) setState(() => _estimate = e);
    }).catchError((e) {
      if (mounted) setState(() => _error = '$e');
    });
    _checkServer();
  }

  Future<void> _checkServer() async {
    if (!kKokoroLanguages.contains(_lang)) {
      // Called from initState: no setState needed yet.
      _health = ServerHealth(ok: false, error: 'Server builds use Kokoro, which does not read ${langName(_lang)}.');
      return;
    }
    final h = await app.serverBuilds.health();
    if (!mounted) return;
    setState(() => _health = h);
    if (h.unavailableReason != null) return;
    try {
      final voices = await app.serverBuilds.voicesFor(_lang);
      if (!mounted) return;
      final cloud = app.voices.forLang(_lang, bookProfileId: widget.book.voiceProfileId);
      String? pick;
      if (cloud != null && cloud.engine == 'kokoro-remote') {
        pick = cloud.voice;
        _serverSpeed = cloud.speed;
      }
      final ids = {for (final v in voices) v.id};
      pick ??= ids.contains(kServerDefaultVoices[_lang]) ? kServerDefaultVoices[_lang] : (voices.isEmpty ? null : voices.first.id);
      final chosen = pick;
      setState(() {
        _serverVoices = [
          if (chosen != null && !ids.contains(chosen))
            Voice(id: chosen, name: kokoroPreset(chosen)?.name ?? kokoroVoiceLabel(chosen), lang: _lang),
          ...voices,
        ];
        _serverVoice = chosen;
        // Japanese and Chinese default to the server (as the engine settings
        // already send them there); English stays on the phone.
        if (chosen != null && app.settings.engineFor(_lang) == 'kokoro-remote') _place = 'server';
      });
    } catch (e) {
      if (mounted) setState(() => _health = ServerHealth(ok: false, error: 'Could not load server voices: $e'));
    }
  }

  VoiceProfile? get _serverProfile => _serverVoice == null
      ? null
      : VoiceProfile(id: -1, name: kokoroPreset(_serverVoice!)?.name ?? kokoroVoiceLabel(_serverVoice!), engine: 'kokoro-remote', voice: _serverVoice!, lang: _lang, speed: _serverSpeed);

  Future<void> _preview() async {
    final pr = _place == 'server' ? _serverProfile : app.voices.byId(_profileId);
    if (pr == null) return;
    setState(() => _previewing = true);
    try {
      _previewText ??= await app.tts.previewText(widget.book);
      await app.tts.speakPreview(_previewText!, _lang, profile: pr);
    } catch (e) {
      if (mounted) toast(context, 'Preview failed: $e');
    } finally {
      if (mounted) setState(() => _previewing = false);
    }
  }

  Future<void> _start() async {
    setState(() => _starting = true);
    if (_place == 'server') return _startOnServer();
    try {
      await app.tts.createJob(widget.book, profileId: _profileId);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context);
      final ignoring = await Native.isIgnoringBatteryOptimizations();
      messenger.showSnackBar(SnackBar(
        content: Text(ignoring
            ? 'Generation started. Chapter 1 is made first, so you can listen early.'
            : 'Generation started. For long books, allow Kikiyomu to ignore battery optimisation (Settings → Audio).'),
      ));
    } catch (e) {
      setState(() {
        _error = '$e';
        _starting = false;
      });
    }
  }

  Future<void> _startOnServer() async {
    try {
      await app.serverBuilds.startBuild(widget.book, voice: _serverVoice!, speed: _serverSpeed);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context);
      messenger.showSnackBar(const SnackBar(
        content: Text('Sent to the server. You can close Kikiyomu: the build keeps going there, '
            'and the audiobook is downloaded the next time the app runs.'),
      ));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _starting = false;
      });
    }
  }

  String _fmtMinutes(double m) {
    if (m < 1) return 'under a minute';
    if (m < 90) return '${m.round()} min';
    return '${(m / 60).toStringAsFixed(1)} h';
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final profiles = app.voices.list(lang: _lang);
    final pr = app.voices.byId(_profileId);
    final e = _estimate;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Text('Make an audiobook', style: t.textTheme.titleLarge),
        const SizedBox(height: 4),
        Text(widget.book.title, style: t.textTheme.bodyMedium),
        const SizedBox(height: 16),
        Text('Build on', style: t.textTheme.labelLarge),
        const SizedBox(height: 6),
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<String>(
            segments: [
              const ButtonSegment(value: 'phone', icon: Icon(Icons.phone_android), label: Text('This phone')),
              ButtonSegment(
                value: 'server',
                icon: const Icon(Icons.dns_outlined),
                label: const Text('Server'),
                enabled: _serverOk && (_serverVoices?.isNotEmpty ?? false),
              ),
            ],
            selected: {_place},
            onSelectionChanged: (v) => setState(() {
              _place = v.first;
              _error = null;
            }),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          _health == null
              ? 'Checking ${app.serverBuilds.ttsHost()}…'
              : _health!.unavailableReason != null
                  ? 'Server builds unavailable: ${_health!.unavailableReason}'
                  : _place == 'server'
                      ? 'The whole book is sent to ${app.serverBuilds.ttsHost()} once. The server makes the audio even with '
                          'the app closed and keeps it 48 hours; Kikiyomu downloads it when it next runs.'
                      : 'The phone makes the audio (using the engines in your voice profiles).',
          style: t.textTheme.bodySmall,
        ),
        const SizedBox(height: 16),
        if (_place == 'server')
          DropdownButtonFormField<String>(
            initialValue: _serverVoice,
            decoration: const InputDecoration(labelText: 'Server voice (Kokoro)', border: OutlineInputBorder()),
            key: ValueKey('server-voice-$_serverVoice'),
            isExpanded: true,
            items: [
              for (final v in _serverVoices ?? const <Voice>[])
                DropdownMenuItem(
                  value: v.id,
                  child: Text(
                    v.blend
                        ? '${v.name} · blend · ${v.tags.join(', ')}'
                        : '${v.name}${v.accent == null ? '' : ' · ${v.accent}'}${v.gender == 'f' ? ' ♀' : v.gender == 'm' ? ' ♂' : ''}'
                            '${v.tags.isEmpty ? '' : ' · ${v.tags.join(', ')}'}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (v) => setState(() => _serverVoice = v),
          ),
        if (_place == 'server')
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: () async {
                final v = await showVoicePicker(context, lang: _lang, engine: 'kokoro-remote', kokoroOnly: true);
                if (v == null || !mounted) return;
                setState(() {
                  if (!(_serverVoices ?? const <Voice>[]).any((x) => x.id == v.voice)) {
                    _serverVoices = [Voice(id: v.voice, name: v.name, lang: v.lang), ...?_serverVoices];
                  }
                  _serverVoice = v.voice;
                });
              },
              icon: const Icon(Icons.library_music_outlined),
              label: const Text('Browse voices and blends'),
            ),
          )
        else if (profiles.isEmpty)
          Text('No voice for ${langName(_lang)} yet: pick one from the voice library below.', style: TextStyle(color: t.colorScheme.error))
        else
          DropdownButtonFormField<int>(
            key: ValueKey('profile-$_profileId'),
            initialValue: profiles.any((x) => x.id == _profileId) ? _profileId : profiles.first.id,
            decoration: const InputDecoration(labelText: 'Voice profile', border: OutlineInputBorder()),
            items: [
              for (final p in profiles)
                DropdownMenuItem(
                  value: p.id,
                  child: Row(children: [
                    Expanded(child: Text(p.name, overflow: TextOverflow.ellipsis)),
                    const SizedBox(width: 8),
                    EngineBadge(engineId: p.engine),
                  ]),
                ),
            ],
            onChanged: (v) => setState(() => _profileId = v),
          ),
        const SizedBox(height: 12),
        Row(children: [
          if (pr != null && _place == 'phone') Flexible(child: EngineBadge(engineId: pr.engine, large: true)),
          if (_place == 'server') Flexible(child: EngineBadge(engineId: 'kokoro-remote', large: true)),
          const SizedBox(width: 8),
          const Spacer(),
          OutlinedButton.icon(
            onPressed: (_place == 'server' ? _serverVoice == null : pr == null) || _previewing ? null : _preview,
            icon: _previewing
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.play_arrow),
            label: const Text('Preview'),
          ),
        ]),
        if (_place == 'phone')
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: () async {
                final id = await pickVoiceAsProfile(context, lang: _lang);
                if (id != null && mounted) setState(() => _profileId = id);
              },
              icon: const Icon(Icons.library_music_outlined),
              label: const Text('Voice library: all providers'),
            ),
          ),
        if (pr != null && _place == 'phone') ...[
          const SizedBox(height: 6),
          Text(
            isCloudEngine(pr.engine)
                ? '${engineModelName(pr.engine)} (${engineWhere(pr.engine)}): the book text is sent there to be read aloud.'
                : '${engineModelName(pr.engine)} runs locally on your phone: nothing is sent anywhere.',
            style: t.textTheme.bodySmall,
          ),
        ],
        const SizedBox(height: 16),
        if (e == null && _error == null)
          const Row(children: [
            SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
            SizedBox(width: 12),
            Text('Estimating…'),
          ]),
        if (e != null)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${e.chapters} chapters · about ${_fmtMinutes(e.audioMinutes)} of audio'),
                Text(_place == 'server' && _health?.charsPerSecond != null
                    ? 'Roughly ${_fmtMinutes(e.chars / _health!.charsPerSecond! / 60)} on the server'
                        '${_health!.speedMeasured ? '' : ' (first guess; it learns its real speed)'}, plus any books ahead'
                    : 'Roughly ${_fmtMinutes(e.workMinutes)} to make (live ETA in the Queue)'),
                Text('About ${e.sizeMb.toStringAsFixed(0)} MB at ${app.settings.get<int>('bitrateKbps')} kbps'),
                if (e.languages.length > 1) Text('Languages: ${e.languages.map(langName).join(', ')}'),
                for (final l in e.languages.where((l) => _place == 'phone' && app.voices.forLang(l) == null))
                  Text('${langName(l)} passages have no voice profile: they use the phone\'s own voice, or are skipped.',
                      style: t.textTheme.bodySmall),
              ]),
            ),
          ),
        if (_error != null) Text(_error!, style: TextStyle(color: t.colorScheme.error)),
        const SizedBox(height: 16),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            onPressed: (_place == 'server' ? _serverVoice == null : profiles.isEmpty) || _starting ? null : _start,
            icon: Icon(_place == 'server' ? Icons.cloud_upload_outlined : Icons.graphic_eq),
            label: Text(_place == 'server' ? (_starting ? 'Uploading…' : 'Send to server') : 'Start'),
          ),
        ),
      ]),
    );
  }
}

/// Ask, then cancel an audiobook generation and discard its progress.
Future<void> confirmCancelGeneration(BuildContext context, int jobId) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Cancel audiobook generation?'),
      content: const Text('Generation stops and the parts made so far are discarded. '
          'To stop for now and continue later, use Pause instead.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep going')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Cancel generation')),
      ],
    ),
  );
  if (ok == true) await AppServices.I.tts.cancel(jobId);
}

/// Ask, then delete a book's audiobook (the book itself stays).
Future<void> confirmDeleteAudiobook(BuildContext context, Book book) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Delete audiobook?'),
      content: Text('The audiobook made for "${book.title}" and its listening position are deleted. '
          'The book stays in your library and you can generate the audiobook again later.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete audiobook')),
      ],
    ),
  );
  if (ok == true) {
    await AppServices.I.audio.deleteAudiobook(book.id);
    if (context.mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('Audiobook deleted')));
  }
}
