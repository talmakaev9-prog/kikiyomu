import 'package:flutter/material.dart';

import '../app_state.dart';
import '../tts/engine.dart';
import '../tts/kokoro_catalog.dart';
import '../tts/providers/http_provider.dart';
import 'engine_badge.dart';
import 'widgets.dart';

/// What the picker returns.
class PickedVoice {
  const PickedVoice({required this.engine, required this.voice, required this.lang, required this.name});
  final String engine; // provider id
  final String voice;
  final String lang; // the voice's language ('*' resolved to the filter's)
  final String name;
}

/// Browse every provider's voices, filter by language, gender and style,
/// preview, pick one. [kokoroOnly]: Kikiyomu and Kokoro servers only (for
/// server builds).
Future<PickedVoice?> showVoicePicker(BuildContext context, {String? lang, String? engine, bool kokoroOnly = false}) =>
    showModalBottomSheet<PickedVoice>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => SizedBox(
        height: MediaQuery.of(ctx).size.height * 0.88,
        child: VoicePicker(lang: lang, engine: engine, kokoroOnly: kokoroOnly),
      ),
    );

class VoicePicker extends StatefulWidget {
  const VoicePicker({super.key, this.lang, this.engine, this.kokoroOnly = false});
  final String? lang;
  final String? engine;
  final bool kokoroOnly;

  @override
  State<VoicePicker> createState() => _VoicePickerState();
}

class _VoicePickerState extends State<VoicePicker> {
  AppServices get app => AppServices.I;
  late String _engine = widget.engine ?? 'kokoro-remote';
  late String? _lang = widget.lang;
  String? _gender;
  final Set<String> _tags = {};
  String _query = '';
  final Map<String, Future<List<Voice>>> _loads = {};
  String? _previewing;

  List<String> get _providers {
    final all = app.providers.allIds();
    if (!widget.kokoroOnly) return all;
    return all.where((id) => id == 'kokoro-remote' || ProviderConfig.kindOf(id) == 'kokoro').toList();
  }

  Future<List<Voice>> _voices(String id) => _loads.putIfAbsent(id, () async {
        final e = await app.providers.get(id);
        if (e == null) throw StateError('${app.providers.nameOf(id)} is not available. Install or set it up first.');
        return e.listVoices();
      });

  bool _matches(Voice v) {
    if (_lang != null && v.lang != '*' && v.lang != _lang) return false;
    if (_gender != null && v.gender != _gender) return false;
    if (_tags.isNotEmpty && !_tags.every(v.tags.contains)) return false;
    if (_query.isNotEmpty) {
      final q = _query.toLowerCase();
      final hay = '${v.name} ${v.id} ${v.accent ?? ''} ${v.tags.join(' ')} ${v.description ?? ''}'.toLowerCase();
      if (!hay.contains(q)) return false;
    }
    return true;
  }

  String _langFor(Voice v) => v.lang == '*' ? (_lang ?? 'en') : v.lang;

  Future<void> _preview(Voice v) async {
    setState(() => _previewing = v.id);
    try {
      await app.tts.previewVoice(_engine, v.id, _langFor(v));
    } catch (e) {
      if (mounted) toast(context, 'Preview failed: $e');
    } finally {
      if (mounted) setState(() => _previewing = null);
    }
  }

  void _pick(Voice v) => Navigator.pop(
        context,
        PickedVoice(engine: _engine, voice: v.id, lang: _langFor(v), name: v.name),
      );

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 12, 0),
        child: Row(children: [
          Expanded(child: Text('Choose a voice', style: t.textTheme.titleLarge)),
          IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
        ]),
      ),
      // Providers
      SizedBox(
        height: 48,
        child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: 16), children: [
          for (final id in _providers)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: ChoiceChip(
                avatar: Icon(engineIcon(id), size: 16),
                label: Text(id == 'kokoro-remote' ? 'Kikiyomu' : app.providers.nameOf(id)),
                selected: _engine == id,
                onSelected: (_) => setState(() {
                  _engine = id;
                  _tags.clear();
                }),
              ),
            ),
        ]),
      ),
      Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 4), child: EngineBadge(engineId: _engine)),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
        child: TextField(
          decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Search voices, accents, styles', isDense: true),
          onChanged: (v) => setState(() => _query = v.trim()),
        ),
      ),
      Expanded(
        child: FutureBuilder<List<Voice>>(
          future: _voices(_engine),
          builder: (context, snap) {
            if (snap.hasError) {
              return Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text('${snap.error}', style: TextStyle(color: t.colorScheme.error)),
                  const SizedBox(height: 8),
                  OutlinedButton(onPressed: () => setState(() => _loads.remove(_engine)), child: const Text('Try again')),
                ]),
              );
            }
            if (!snap.hasData) return const Center(child: CircularProgressIndicator());
            final all = snap.data!;
            final langs = {for (final v in all) if (v.lang != '*') v.lang}.toList()..sort();
            final tags = {for (final v in all) ...v.tags}.toList()
              ..sort((a, b) {
                final ia = kStyleTags.indexOf(a), ib = kStyleTags.indexOf(b);
                return (ia < 0 ? 99 : ia).compareTo(ib < 0 ? 99 : ib);
              });
            final shown = all.where(_matches).toList();
            final blends = shown.where((v) => v.blend).toList();
            final plain = shown.where((v) => !v.blend).toList();
            return ListView(padding: const EdgeInsets.only(bottom: 24), children: [
              // Filters
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Wrap(spacing: 6, runSpacing: 0, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  DropdownButton<String?>(
                    value: langs.contains(_lang) || _lang == null ? _lang : null,
                    hint: const Text('All languages'),
                    underline: const SizedBox.shrink(),
                    items: [
                      const DropdownMenuItem<String?>(value: null, child: Text('All languages')),
                      for (final l in langs) DropdownMenuItem<String?>(value: l, child: Text(langName(l))),
                    ],
                    onChanged: (v) => setState(() => _lang = v),
                  ),
                  for (final g in const [('f', 'Female'), ('m', 'Male')])
                    FilterChip(
                      label: Text(g.$2),
                      selected: _gender == g.$1,
                      onSelected: (on) => setState(() => _gender = on ? g.$1 : null),
                    ),
                  for (final tag in tags.take(12))
                    FilterChip(
                      label: Text(tag),
                      selected: _tags.contains(tag),
                      onSelected: (on) => setState(() => on ? _tags.add(tag) : _tags.remove(tag)),
                    ),
                ]),
              ),
              if (shown.isEmpty)
                const Padding(padding: EdgeInsets.all(24), child: Text('No voices match these filters.')),
              if (blends.isNotEmpty) const SectionHeader('Curated blends'),
              for (final v in blends) _tile(v),
              if (plain.isNotEmpty) SectionHeader(blends.isNotEmpty ? 'Voices' : '${plain.length} voices'),
              for (final v in plain) _tile(v),
            ]);
          },
        ),
      ),
    ]);
  }

  Widget _tile(Voice v) {
    final t = Theme.of(context);
    final where = [
      if (v.lang != '*') langName(v.lang) else 'Any language',
      if (v.accent != null && v.accent!.isNotEmpty) v.accent!,
      if (v.gender == 'f') 'Female' else if (v.gender == 'm') 'Male' else if (v.gender == 'n') 'Neutral mix',
    ].join(' · ');
    return ListTile(
      leading: CircleAvatar(
        backgroundColor: v.blend ? t.colorScheme.tertiaryContainer : t.colorScheme.secondaryContainer,
        child: Icon(v.blend ? Icons.blender_outlined : (v.gender == 'm' ? Icons.face : Icons.face_3), size: 20),
      ),
      title: Text(v.name),
      subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(where),
        if (v.tags.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Wrap(spacing: 4, runSpacing: 2, children: [
              for (final tag in v.tags)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(color: t.colorScheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(6)),
                  child: Text(tag, style: t.textTheme.labelSmall),
                ),
            ]),
          ),
        if (v.description != null && v.description!.isNotEmpty)
          Text(v.description!, maxLines: 2, overflow: TextOverflow.ellipsis, style: t.textTheme.bodySmall),
      ]),
      isThreeLine: v.tags.isNotEmpty || v.description != null,
      trailing: IconButton(
        tooltip: 'Preview voice',
        icon: _previewing == v.id
            ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.play_circle_outline),
        onPressed: _previewing == null ? () => _preview(v) : null,
      ),
      onTap: () => _pick(v),
    );
  }
}

/// Picks a voice and saves it as a voice profile. Returns the profile id.
Future<int?> pickVoiceAsProfile(BuildContext context, {String? lang, String? engine}) async {
  final v = await showVoicePicker(context, lang: lang, engine: engine);
  if (v == null) return null;
  final app = AppServices.I;
  final kokoro = kokoroPreset(v.voice);
  final who = v.engine == 'kokoro-remote' ? 'Kikiyomu' : app.providers.nameOf(v.engine);
  return app.voices.save(name: '$who · ${kokoro?.name ?? v.name}', engine: v.engine, voice: v.voice, lang: v.lang);
}
