import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/settings.dart';
import '../tts/engine.dart';
import '../tts/model_manager.dart';
import '../tts/providers/http_provider.dart';
import '../tts/providers/registry.dart';
import 'bookheaven_token.dart';
import 'engine_badge.dart';
import 'voice_picker.dart';
import 'widgets.dart';

/// Settings → TTS providers: Kikiyomu (default, nothing to set up), the
/// phone's own engines, and the user's own accounts and servers.
class ProvidersPage extends StatefulWidget {
  const ProvidersPage({super.key});
  @override
  State<ProvidersPage> createState() => _ProvidersPageState();
}

class _ProvidersPageState extends State<ProvidersPage> {
  AppServices get app => AppServices.I;
  final Map<String, String?> _result = {}; // id -> null ok / error text
  final Set<String> _testing = {};

  Future<void> _test(String id) async {
    setState(() => _testing.add(id));
    String? err;
    try {
      final e = await app.providers.get(id);
      err = e == null ? 'Not available (model not installed?)' : await e.testConnection();
    } catch (e) {
      err = '$e';
    }
    if (!mounted) return;
    setState(() {
      _testing.remove(id);
      _result[id] = err;
    });
  }

  Widget _status(String id) {
    if (_testing.contains(id)) return const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2));
    if (!_result.containsKey(id)) return TextButton(onPressed: () => _test(id), child: const Text('Test'));
    final ok = _result[id] == null;
    return IconButton(
      tooltip: ok ? 'Working · test again' : 'Test again',
      icon: Icon(ok ? Icons.check_circle : Icons.error, color: ok ? Colors.green : Theme.of(context).colorScheme.error),
      onPressed: () => _test(id),
    );
  }

  String? _resultText(String id) {
    if (!_result.containsKey(id)) return null;
    return _result[id] == null ? 'Working' : _result[id];
  }

  Future<void> _add() async {
    final kind = await showModalBottomSheet<ProviderKind>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (ctx) => ListView(shrinkWrap: true, padding: const EdgeInsets.only(bottom: 16), children: [
        const Padding(padding: EdgeInsets.fromLTRB(20, 4, 20, 8), child: Text('Add a TTS provider', style: TextStyle(fontSize: 20))),
        for (final place in const [ProviderPlace.cloud, ProviderPlace.selfHosted]) ...[
          SectionHeader(place == ProviderPlace.cloud ? 'Cloud accounts' : 'Your own server'),
          for (final k in kProviderKinds.where((k) => k.place == place))
            ListTile(
              leading: Icon(place == ProviderPlace.cloud ? Icons.cloud_outlined : Icons.dns_outlined),
              title: Text(k.title),
              subtitle: Text(k.blurb),
              onTap: () => Navigator.pop(ctx, k),
            ),
        ],
      ]),
    );
    if (kind == null || !mounted) return;
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ProviderForm(kind: kind)));
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('TTS providers')),
      floatingActionButton: FloatingActionButton.extended(onPressed: _add, icon: const Icon(Icons.add), label: const Text('Add provider')),
      body: ListenableBuilder(
        listenable: Listenable.merge([app.providers.changes, app.models.progress]),
        builder: (context, _) {
          final configs = app.providers.configs();
          return ListView(padding: const EdgeInsets.only(bottom: 96), children: [
            const SectionHeader('Default'),
            ListTile(
              leading: Icon(engineIcon('kokoro-remote'), color: t.colorScheme.primary),
              title: const Text('Kikiyomu'),
              subtitle: Text(_resultText('kokoro-remote') ??
                  'Kokoro voices on ${ttsServerHost()}. Ready to use: no account or key needed. '
                      'Also builds whole books on the server.'),
              trailing: _status('kokoro-remote'),
              onTap: () => showVoicePicker(context, engine: 'kokoro-remote'),
            ),
            const BookHeavenTokenTile(),
            const SectionHeader('On this phone (offline)'),
            ListTile(
              leading: Icon(engineIcon('os-tts')),
              title: const Text("Phone's built-in voices"),
              subtitle: Text(_resultText('os-tts') ??
                  'Android / iOS text-to-speech. Any language your phone has a voice for; also the last fallback when nothing else can read a passage.'),
              trailing: _status('os-tts'),
              onTap: () => showVoicePicker(context, engine: 'os-tts'),
            ),
            for (final (id, spec) in [('pocket-local', ModelManager.pocket), ('kokoro-local', ModelManager.kokoro)])
              ListTile(
                leading: Icon(engineIcon(id)),
                title: Text(app.providers.nameOf(id)),
                subtitle: Text(_resultText(id) ??
                    (app.models.installed(spec) ? 'Installed' : 'Not installed: download it in TTS and voices → On-device models')),
                trailing: app.models.installed(spec) ? _status(id) : null,
              ),
            ListTile(
              leading: Icon(engineIcon('piper-local')),
              title: Text(app.providers.nameOf('piper-local')),
              subtitle: Text(_resultText('piper-local') ??
                  (ModelManager.piper.any(app.models.installed)
                      ? 'Installed: ${ModelManager.piper.where(app.models.installed).map((m) => langName(m.lang!)).toSet().join(', ')}'
                      : 'Offline voices for German, Russian, Dutch, Polish, Turkish and more: download them in TTS and voices → On-device models')),
              trailing: ModelManager.piper.any(app.models.installed) ? _status('piper-local') : null,
            ),
            SectionHeader('Your providers (${configs.length})'),
            if (configs.isEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text('Add an ElevenLabs, Google, Azure, Cartesia, Deepgram, Inworld or OpenAI account, '
                    'or your own Kokoro, Piper or AllTalk server. Books using them are built on this phone; '
                    'your keys never leave it.'),
              ),
            for (final c in configs)
              ListTile(
                leading: Icon(engineIcon(c.providerId)),
                title: Text(c.name),
                subtitle: Text(_resultText(c.providerId) ?? '${providerKind(c.kind)?.title ?? c.kind} · ${engineWhere(c.providerId)}'),
                trailing: _status(c.providerId),
                onTap: () async {
                  await Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => ProviderForm(kind: providerKind(c.kind)!, existing: c),
                  ));
                  _result.remove(c.providerId);
                },
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: Text(
                'API keys are kept in the phone\'s secure storage (Android Keystore / iOS Keychain). '
                'They are never written to settings or backups, and never sent to Kikiyomu.',
                style: t.textTheme.bodySmall,
              ),
            ),
          ]);
        },
      ),
    );
  }
}

/// Add or edit one provider: name, key, URL/region/model, limits.
class ProviderForm extends StatefulWidget {
  const ProviderForm({super.key, required this.kind, this.existing});
  final ProviderKind kind;
  final ProviderConfig? existing;
  @override
  State<ProviderForm> createState() => _ProviderFormState();
}

class _ProviderFormState extends State<ProviderForm> {
  AppServices get app => AppServices.I;
  late final _name = TextEditingController(text: widget.existing?.name ?? widget.kind.title);
  final _key = TextEditingController();
  late final Map<String, TextEditingController> _text = {
    for (final f in widget.kind.fields)
      if (f.options == null) f.key: TextEditingController(text: widget.existing?.str(f.key) ?? ''),
  };
  late final Map<String, String?> _choice = {
    for (final f in widget.kind.fields)
      if (f.options != null) f.key: (widget.existing?.str(f.key) ?? '').isEmpty ? null : widget.existing!.str(f.key),
  };
  bool _hasKey = false;
  bool _busy = false;

  /// Row once saved (a new provider is saved by "Save and test").
  late int? _row = widget.existing?.row;
  String? _message;
  bool _ok = false;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    if (e != null) {
      Secrets.providerKey(e.row).then((k) {
        if (mounted) setState(() => _hasKey = (k ?? '').isNotEmpty);
      });
    }
  }

  Map<String, dynamic> _fields() {
    final out = <String, dynamic>{};
    _text.forEach((k, c) {
      final v = c.text.trim();
      if (v.isEmpty) return;
      out[k] = (k == 'parallel' || k == 'rpm') ? (int.tryParse(v) ?? v) : v;
    });
    _choice.forEach((k, v) {
      if (v != null && v.isNotEmpty) out[k] = v;
    });
    return out;
  }

  String? _validate() {
    for (final f in widget.kind.fields) {
      if (!f.required) continue;
      final v = f.options == null ? _text[f.key]!.text.trim() : (_choice[f.key] ?? '');
      if (v.isEmpty) return '${f.label} is needed.';
    }
    if (widget.kind.keyRequired && !_hasKey && _key.text.trim().isEmpty) return '${widget.kind.keyLabel} is needed.';
    return null;
  }

  /// Saves, then (optionally) tests the saved provider. Returns the row.
  Future<int?> _save({required bool test}) async {
    final err = _validate();
    if (err != null) {
      setState(() {
        _message = err;
        _ok = false;
      });
      return null;
    }
    setState(() {
      _busy = true;
      _message = test ? 'Testing…' : null;
    });
    final name = _name.text.trim().isEmpty ? widget.kind.title : _name.text.trim();
    final int row;
    final saved = _row;
    if (saved == null) {
      row = app.providers.add(widget.kind.id, name, _fields());
      _row = row;
    } else {
      row = saved;
      await app.providers.update(row, name, _fields());
    }
    if (_key.text.trim().isNotEmpty) {
      await Secrets.setProviderKey(row, _key.text.trim());
      _hasKey = true;
      _key.clear();
    }
    if (!test) {
      if (mounted) setState(() => _busy = false);
      return row;
    }
    String? result;
    try {
      final e = await app.providers.get('${widget.kind.id}#$row');
      result = e == null ? 'Could not create the provider' : await e.testConnection();
    } catch (e) {
      result = '$e';
    }
    if (!mounted) return row;
    setState(() {
      _busy = false;
      _ok = result == null;
      _message = result ?? 'Connected. Saved.';
    });
    return row;
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final k = widget.kind;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.existing == null ? 'Add ${k.title}' : k.title),
        actions: [
          if (widget.existing != null)
            IconButton(
              tooltip: 'Remove provider',
              icon: const Icon(Icons.delete_outline),
              onPressed: () async {
                final ok = await confirm(context, 'Remove ${widget.existing!.name}?',
                    'Its key is deleted from this phone. Voice profiles that use it stop working until you pick another voice.',
                    ok: 'Remove');
                if (!ok) return;
                await app.providers.remove(widget.existing!.row);
                if (context.mounted) Navigator.pop(context);
              },
            ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 32), children: [
        Text(k.blurb, style: t.textTheme.bodyMedium),
        const SizedBox(height: 12),
        TextField(controller: _name, decoration: const InputDecoration(labelText: 'Name', border: OutlineInputBorder())),
        const SizedBox(height: 12),
        if (k.keyRequired || k.keyLabel != 'No key needed')
          TextField(
            controller: _key,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: k.keyLabel,
              border: const OutlineInputBorder(),
              helperText: _hasKey ? 'A key is saved. Leave empty to keep it.' : k.keyHelp,
              helperMaxLines: 3,
            ),
          ),
        for (final f in k.fields) ...[
          const SizedBox(height: 12),
          if (f.options != null)
            DropdownButtonFormField<String?>(
              initialValue: f.options!.contains(_choice[f.key]) ? _choice[f.key] : null,
              decoration: InputDecoration(labelText: f.label, border: const OutlineInputBorder(), helperText: f.help, helperMaxLines: 3),
              items: [
                const DropdownMenuItem<String?>(value: null, child: Text('Default')),
                for (final o in f.options!) DropdownMenuItem<String?>(value: o, child: Text(o)),
              ],
              onChanged: (v) => _choice[f.key] = v,
            )
          else
            TextField(
              controller: _text[f.key],
              keyboardType: (f.key == 'parallel' || f.key == 'rpm') ? TextInputType.number : TextInputType.text,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: f.label + (f.required ? '' : ' (optional)'),
                hintText: f.hint,
                helperText: f.help,
                helperMaxLines: 3,
                border: const OutlineInputBorder(),
              ),
            ),
        ],
        const SizedBox(height: 16),
        if (_message != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(_message!, style: TextStyle(color: _ok ? Colors.green : t.colorScheme.error)),
          ),
        Row(children: [
          Expanded(
            child: OutlinedButton.icon(
              onPressed: _busy ? null : () => _save(test: true),
              icon: _busy
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.network_check),
              label: const Text('Save and test'),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: FilledButton(
              onPressed: _busy
                  ? null
                  : () async {
                      final row = await _save(test: false);
                      if (row != null && context.mounted) Navigator.pop(context);
                    },
              child: const Text('Save'),
            ),
          ),
        ]),
        if (_ok) ...[
          const SizedBox(height: 12),
          TextButton.icon(
            onPressed: () {
              if (_row != null) showVoicePicker(context, engine: '${k.id}#$_row');
            },
            icon: const Icon(Icons.record_voice_over_outlined),
            label: const Text('Browse its voices'),
          ),
        ],
      ]),
    );
  }
}
