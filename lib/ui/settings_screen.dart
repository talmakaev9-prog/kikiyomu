import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../background/background.dart';
import '../backup/backup_service.dart';
import '../core/debug_log.dart';
import '../core/models.dart';
import '../core/native.dart';
import '../core/settings.dart';
import '../tts/engine.dart';
import 'engine_badge.dart';
import 'tutorial.dart';
import 'words_screen.dart';
import '../tts/kokoro_remote.dart';
import '../tts/model_manager.dart';
import '../tts/server_auth.dart';
import '../web/generic.dart';
import 'browser_screen.dart';
import 'debug_log_screen.dart';
import 'providers_screen.dart';
import 'bookheaven_token.dart';
import 'voice_picker.dart';
import '../tts/languages.dart';
import '../tts/scheduler.dart';
import '../library/library_mover.dart';
import 'widgets.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppServices.I;
    void push(Widget w) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => w));
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListenableBuilder(
        listenable: app.settings,
        builder: (context, _) => Readable(child: ListView(children: [
          const SectionHeader('Library'),
          ListTile(
            leading: const Icon(Icons.folder_outlined),
            title: const Text('Library folder'),
            subtitle: Text(Platform.isIOS ? 'Files app → On My iPhone → Kikiyomu' : app.paths.root),
            // iOS apps cannot move their folder or open another one.
            onTap: Platform.isIOS || kPlayBuild ? null : () => _libraryFolderMenu(context),
          ),
          ListTile(
            leading: const Icon(Icons.pie_chart_outline),
            title: const Text('Storage'),
            subtitle: const Text('Space used per category'),
            onTap: () => push(const _StoragePage()),
          ),
          const SectionHeader('Reading'),
          ListTile(
            leading: const Icon(Icons.palette_outlined),
            title: const Text('App theme'),
            trailing: DropdownButton<String>(
              value: app.settings.get<String>('appTheme'),
              underline: const SizedBox.shrink(),
              items: const [
                DropdownMenuItem(value: 'system', child: Text('System')),
                DropdownMenuItem(value: 'light', child: Text('Light')),
                DropdownMenuItem(value: 'sepia', child: Text('Sepia')),
                DropdownMenuItem(value: 'dark', child: Text('Dark')),
                DropdownMenuItem(value: 'black', child: Text('Pitch Black (OLED)')),
              ],
              onChanged: (v) => app.settings.set('appTheme', v),
            ),
          ),
          if (!Platform.isLinux) ListTile(
            leading: const Icon(Icons.chrome_reader_mode_outlined),
            title: const Text('Reader'),
            subtitle: Text(app.settings.get<String>('readerEngine') == 'native'
                ? 'Native: text drawn by the app; works on every phone. No images or highlights yet'
                : 'Web: full book styling, images, highlights, dictionary'),
            trailing: DropdownButton<String>(
              value: app.settings.get<String>('readerEngine'),
              underline: const SizedBox.shrink(),
              items: const [
                DropdownMenuItem(value: 'native', child: Text('Native')),
                DropdownMenuItem(value: 'web', child: Text('Web')),
              ],
              onChanged: (v) => app.settings.set('readerEngine', v),
            ),
          ),
          if (!Platform.isLinux && app.settings.get<String>('readerEngine') == 'web')
          ListTile(
            leading: const Icon(Icons.screenshot_monitor_outlined),
            title: const Text('Web reader display'),
            subtitle: Text(switch (app.settings.get<String>('readerDisplayMode')) {
              'texture' => 'Texture. Try another mode if books show blank',
              'snapshot' => 'Compatibility: works on every phone; no text selection',
              _ => 'Hybrid (default). Try another mode if books show blank',
            }),
            trailing: DropdownButton<String>(
              value: app.settings.get<String>('readerDisplayMode'),
              underline: const SizedBox.shrink(),
              items: const [
                DropdownMenuItem(value: 'hybrid', child: Text('Hybrid')),
                DropdownMenuItem(value: 'texture', child: Text('Texture')),
                DropdownMenuItem(value: 'snapshot', child: Text('Compatibility')),
              ],
              onChanged: (v) => app.settings.set('readerDisplayMode', v),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.font_download_outlined),
            title: const Text('Reading fonts'),
            subtitle: Text('${(app.settings.get<List>('userFonts')).length} added · add .ttf / .otf files'),
            onTap: () => _addFonts(context),
          ),
          ListTile(
            leading: const Icon(Icons.menu_book_outlined),
            title: const Text('Dictionaries'),
            subtitle: Text('${app.dict.list().length} installed'),
            onTap: () => push(const DictionariesPage()),
          ),
          ListTile(
            leading: const Icon(Icons.translate_outlined),
            title: const Text('Saved words'),
            subtitle: const Text('Words you saved while reading; export for Anki'),
            onTap: () => push(const WordsScreen()),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.public),
            title: const Text('Online lookup (Wiktionary)'),
            subtitle: const Text('Off: lookups never use the network'),
            value: app.settings.get<bool>('onlineLookup'),
            onChanged: (v) => app.settings.set('onlineLookup', v),
          ),
          const SectionHeader('Audio'),
          ListTile(
            leading: const Icon(Icons.record_voice_over_outlined),
            title: const Text('TTS and voices'),
            subtitle: Text(app.settings.serverUrl),
            trailing: const _ServerDot(),
            onTap: () => push(const TtsSettingsPage()),
          ),
          ListTile(
            leading: const Icon(Icons.fast_forward_outlined),
            title: const Text('Skip intervals'),
            subtitle: Text('Back ${app.settings.get<int>('skipBackSec')} s · forward ${app.settings.get<int>('skipForwardSec')} s'),
            onTap: () async {
              final b = await promptText(context, 'Skip back (seconds)', initial: '${app.settings.get<int>('skipBackSec')}');
              if (b != null && int.tryParse(b) != null) app.settings.set('skipBackSec', int.parse(b));
              if (!context.mounted) return;
              final f = await promptText(context, 'Skip forward (seconds)', initial: '${app.settings.get<int>('skipForwardSec')}');
              if (f != null && int.tryParse(f) != null) app.settings.set('skipForwardSec', int.parse(f));
            },
          ),
          if (Platform.isAndroid && !kPlayBuild) ListTile(
            leading: const Icon(Icons.battery_saver_outlined),
            title: const Text('Battery optimisation'),
            subtitle: const Text('Let long generation jobs keep running on aggressive phones'),
            onTap: () async {
              final ok = await Native.requestIgnoreBatteryOptimizations();
              if (context.mounted) toast(context, ok ? 'Kikiyomu is exempt from battery optimisation' : 'Not changed');
            },
          ),
          const SectionHeader('Stories'),
          ListTile(
            leading: const Icon(Icons.travel_explore),
            title: const Text('Story sites'),
            subtitle: const Text('Sign-ins, adult content, updates, site recipes'),
            onTap: () => push(const StorySitesPage()),
          ),
          const SectionHeader('Backup'),
          ListTile(
            leading: const Icon(Icons.backup_outlined),
            title: const Text('Backup and restore'),
            subtitle: const Text('One .bhbackup file; optional password'),
            onTap: () => push(const BackupPage()),
          ),
          const SectionHeader('Help'),
          ListTile(
            leading: const Icon(Icons.help_outline),
            title: const Text('How to use Kikiyomu'),
            subtitle: const Text('A one-minute guide: adding books, reading, audiobooks'),
            onTap: () => openTutorial(context),
          ),
          const SectionHeader('Troubleshooting'),
          ListTile(
            leading: const Icon(Icons.bug_report_outlined),
            title: const Text('Debug log'),
            subtitle: const Text('Errors and freezes, with a Copy button'),
            onTap: () => openDebugLog(context),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.touch_app_outlined),
            title: const Text('Debug button on every screen'),
            subtitle: const Text('Tap: open the log. Long-press: copy it.'),
            value: app.settings.get<bool>('debugButton'),
            onChanged: (v) => app.settings.set('debugButton', v),
          ),
          const SectionHeader('About'),
          ListTile(
            leading: const Icon(Icons.info_outline),
            title: const Text('Licences and attributions'),
            onTap: () => push(const _AboutPage()),
          ),
        ])),
      ),
    );
  }

  Future<void> _libraryFolderMenu(BuildContext context) async {
    final v = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.drive_file_move_outline),
            title: const Text('Move library to another folder'),
            subtitle: const Text('Copies books, audiobooks, dictionaries, voices, settings and progress, then uses the new folder'),
            onTap: () => Navigator.pop(ctx, 'move'),
          ),
          ListTile(
            leading: const Icon(Icons.swap_horiz),
            title: const Text('Switch to another library'),
            subtitle: const Text('Open a different library folder; nothing is moved'),
            onTap: () => Navigator.pop(ctx, 'switch'),
          ),
        ]),
      ),
    );
    if (!context.mounted) return;
    if (v == 'move') await _moveLibrary(context);
    if (v == 'switch') await _changeLibrary(context);
  }

  Future<void> _moveLibrary(BuildContext context) async {
    final app = AppServices.I;
    final r = await Native.pickFolder();
    if (r == null || !context.mounted) return;
    if (r.path == null) {
      toast(context, 'Pick a folder on the phone\'s storage or SD card.');
      return;
    }
    final mover = LibraryMover(app);
    final target = LibraryMover.targetFor(r.path!);
    final problem = mover.problem(target);
    if (problem != null) {
      await showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Cannot move there'),
          content: Text(problem),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
        ),
      );
      return;
    }
    var deleteOld = true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('Move library?'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('From:\n${app.paths.root}\n\nTo:\n$target'),
            const SizedBox(height: 12),
            const Text('Audiobook generation and playback stop during the move and continue afterwards. '
                'Keep the app open until it finishes; Kikiyomu then closes and uses the new folder when opened again.'),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: deleteOld,
              onChanged: (v) => setD(() => deleteOld = v ?? true),
              title: const Text('Delete the old folder after copying'),
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Move')),
          ],
        ),
      ),
    );
    if (ok != true || !context.mounted) return;

    Object? error;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('Moving library'),
          content: ValueListenableBuilder<MoveProgress>(
            valueListenable: mover.progress,
            builder: (c, pr, _) => Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(pr.phase),
              const SizedBox(height: 12),
              LinearProgressIndicator(value: pr.fraction),
              if (pr.total > 0) ...[
                const SizedBox(height: 8),
                Text('${formatBytes(pr.done)} of ${formatBytes(pr.total)}', style: Theme.of(c).textTheme.bodySmall),
              ],
              if (pr.file != null)
                Text(pr.file!, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(c).textTheme.bodySmall),
            ]),
          ),
        ),
      ),
    );
    try {
      await mover.move(target, deleteOld: deleteOld);
    } catch (e, st) {
      error = e;
      DebugLog.error('move', e, st);
    }
    if (!context.mounted) return;
    Navigator.of(context, rootNavigator: true).pop();
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(error == null ? 'Library moved' : 'Move failed'),
        content: Text(error == null
            ? 'Your library is now in\n$target\n\nKikiyomu will close. Open it again to continue.'
            : 'Nothing was lost: your library is still in\n${app.paths.root}\n\n$error'),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(error == null ? 'Close Kikiyomu' : 'OK'),
          ),
        ],
      ),
    );
    if (error == null) exit(0);
  }

  Future<void> _changeLibrary(BuildContext context) async {
    final r = await Native.pickFolder();
    if (r == null) return;
    if (r.path == null) {
      if (context.mounted) toast(context, 'Pick a folder on the phone\'s storage.');
      return;
    }
    if (!context.mounted) return;
    final ok = await confirm(
      context,
      'Switch library?',
      'Kikiyomu will close. Open it again to use ${r.path}. Your current library stays where it is.',
      ok: 'Switch',
    );
    if (!ok) return;
    await AppServices.I.switchLibrary(r.path!);
    exit(0);
  }

  Future<void> _addFonts(BuildContext context) async {
    final app = AppServices.I;
    final files = await Native.pickFiles(mimeTypes: const ['font/ttf', 'font/otf', 'application/x-font-ttf', 'application/octet-stream']);
    final fonts = (app.settings.get<List>('userFonts')).cast<String>().toList();
    for (final f in files) {
      final name = p.basename(f).replaceFirst(RegExp(r'^\d{10,}_'), '');
      if (!RegExp(r'\.(ttf|otf|woff2?)$', caseSensitive: false).hasMatch(name)) continue;
      await File(f).copy(p.join(app.paths.fonts, name));
      if (!fonts.contains(name)) fonts.add(name);
    }
    app.settings.set('userFonts', fonts);
    if (context.mounted) toast(context, 'Fonts: ${fonts.join(', ')}');
  }
}

class _ServerDot extends StatefulWidget {
  const _ServerDot();
  @override
  State<_ServerDot> createState() => _ServerDotState();
}

class _ServerDotState extends State<_ServerDot> {
  bool? _ok;
  int _ms = 0;
  @override
  void initState() {
    super.initState();
    AppServices.I.tts.remote.health().then((h) {
      if (mounted) {
        setState(() {
          _ok = h.ok;
          _ms = h.latencyMs;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.circle, size: 12, color: _ok == null ? Colors.grey : (_ok! ? Colors.green : Colors.red)),
        if (_ok == true) Padding(padding: const EdgeInsets.only(left: 4), child: Text('$_ms ms')),
      ]);
}

// ============================================================== TTS settings

class TtsSettingsPage extends StatefulWidget {
  const TtsSettingsPage({super.key});
  @override
  State<TtsSettingsPage> createState() => _TtsSettingsPageState();
}

class _TtsSettingsPageState extends State<TtsSettingsPage> {
  AppServices get app => AppServices.I;
  String? _health;
  bool? _ok;
  String? _bench;
  String? _builds;

  Future<void> _check() async {
    setState(() {
      _health = 'Checking…';
      _builds = null;
    });
    final h = await app.tts.remote.health();
    final b = await app.serverBuilds.health();
    if (!mounted) return;
    setState(() {
      _ok = h.ok;
      _health = h.ok ? 'Online · ${h.latencyMs} ms' : (h.error ?? 'Offline');
      final why = b.unavailableReason;
      _builds = why != null
          ? 'Unavailable: $why'
          : 'Kikiyomu Server ready · Kokoro up'
              '${b.charsPerSecond == null ? '' : ' · ${b.charsPerSecond!.toStringAsFixed(0)} chars/s${b.speedMeasured ? '' : ' (not measured yet)'}'}';
    });
  }

  Future<void> _editServer() async {
    final url = await promptText(context, 'Server address', initial: app.settings.serverUrl);
    if (url != null && url.trim().isNotEmpty && url.trim() != app.settings.serverUrl) {
      app.settings.set('serverUrl', url.trim());
      await ServerAuth.serverChanged();
    }
    if (!mounted) return;
    final token = await promptText(context, 'Access token (optional: Kikiyomu Server gives the app one by itself)', obscure: true);
    if (token != null && token.isNotEmpty) {
      await Secrets.setServerToken(token);
      await ServerAuth.manualTokenSet();
    }
    _check();
  }

  Future<void> _editProfile([VoiceProfile? existing]) async {
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
        child: _ProfileEditor(existing: existing),
      ),
    );
    setState(() {});
  }

  Widget _int(String key, String label, {String suffix = ''}) => ListTile(
        title: Text(label),
        trailing: Text('${app.settings.get<int>(key)}$suffix'),
        onTap: () async {
          final v = await promptText(context, label, initial: '${app.settings.get<int>(key)}');
          final n = int.tryParse(v ?? '');
          if (n != null) app.settings.set(key, n);
        },
      );

  Widget _engine(String lang, List<String> engines) => ListTile(
        title: Text('${langName(lang)} audiobooks'),
        subtitle: DropdownButton<String>(
          value: app.settings.engineFor(lang),
          isExpanded: true,
          underline: const SizedBox.shrink(),
          items: [
            for (final e in engines)
              DropdownMenuItem(
                value: e,
                child: Row(children: [
                  Icon(engineIcon(e), size: 18),
                  const SizedBox(width: 8),
                  Expanded(child: Text(engineLabel(e), overflow: TextOverflow.ellipsis)),
                ]),
              ),
          ],
          onChanged: (v) => app.settings.set('engine${lang[0].toUpperCase()}${lang.substring(1)}', v),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('TTS and voices')),
      body: ListenableBuilder(
        listenable: Listenable.merge([app.settings, app.db.table('voice_profiles'), app.models.progress, app.providers.changes]),
        builder: (context, _) {
          final profiles = app.voices.list();
          final defaults = app.settings.get<Map>('voiceForLang');
          return Readable(child: ListView(children: [
            ListTile(
              leading: const Icon(Icons.hub_outlined),
              title: const Text('TTS providers'),
              subtitle: Text('Kikiyomu (default) · ${app.providers.configs().length} of your own · phone voices'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const ProvidersPage())),
            ),
            ListTile(
              leading: const Icon(Icons.record_voice_over_outlined),
              title: const Text('Browse voices'),
              subtitle: const Text('Every provider\'s voices, curated Kokoro blends, previews. Pick one to save it as a profile.'),
              onTap: () async {
                final id = await pickVoiceAsProfile(context);
                if (id != null && context.mounted) toast(context, 'Voice profile saved');
              },
            ),
            const SectionHeader('Kikiyomu server'),
            ListTile(
              title: Text(app.settings.serverUrl),
              subtitle: Text(_health ?? 'Tap Check to test the connection'),
              leading: Icon(Icons.dns_outlined, color: _ok == null ? null : (_ok! ? Colors.green : Colors.red)),
              trailing: TextButton(onPressed: _check, child: const Text('Check')),
              onTap: _editServer,
            ),
            const BookHeavenTokenTile(),
            _int('remoteParallel', 'Requests in flight', suffix: ''),
            ListTile(
              leading: const Icon(Icons.cloud_queue),
              title: const Text('Server builds'),
              subtitle: Text(_builds ??
                  'Build whole audiobooks on Kikiyomu Server (choose "Server" when you make an audiobook). Tap Check to test.'),
            ),
            SwitchListTile(
              title: const Text('Keep a copy on the server'),
              subtitle: const Text('After downloading, leave server builds there until they expire (48 hours), '
                  'for a second device. Off: the server deletes the book as soon as this phone has it.'),
              value: app.settings.get<bool>('serverKeepCopy'),
              onChanged: (v) => app.settings.set('serverKeepCopy', v),
            ),
            SwitchListTile(
              title: const Text('Word-level read-along'),
              subtitle: const Text('Uses /dev/captioned_speech for word timings'),
              value: app.settings.get<bool>('readAlongWords'),
              onChanged: (v) => app.settings.set('readAlongWords', v),
            ),
            SwitchListTile(
              title: const Text('Server text normalisation: Japanese'),
              value: app.settings.get<bool>('normalizeJa'),
              onChanged: (v) => app.settings.set('normalizeJa', v),
            ),
            SwitchListTile(
              title: const Text('Server text normalisation: Chinese'),
              value: app.settings.get<bool>('normalizeZh'),
              onChanged: (v) => app.settings.set('normalizeZh', v),
            ),
            const SectionHeader('Default engine per language'),
            _engine('en', const ['kokoro-remote', 'pocket-local']),
            _engine('ja', const ['kokoro-remote', 'kokoro-local']),
            _engine('zh', const ['kokoro-remote', 'kokoro-local']),
            SwitchListTile(
              title: const Text('Offline fallback'),
              subtitle: const Text('Use Kokoro on the phone for Chinese when the server is down'),
              value: app.settings.get<bool>('offlineFallback'),
              onChanged: (v) => app.settings.set('offlineFallback', v),
            ),
            SwitchListTile(
              title: const Text('Allow Japanese on the phone'),
              subtitle: const Text('Experimental: check quality with Preview first'),
              value: app.settings.get<bool>('kokoroLocalJa'),
              onChanged: (v) => app.settings.set('kokoroLocalJa', v),
            ),
            SectionHeader('Voice profiles (${profiles.length})'),
            for (final pr in profiles)
              ListTile(
                leading: Icon(engineIcon(pr.engine)),
                title: Text(pr.name),
                subtitle: Text('${engineWhere(pr.engine)}\n${langName(pr.lang)} · ${pr.voice} · ${pr.speed}×'
                    '${(defaults[pr.lang] as num?)?.toInt() == pr.id ? ' · default' : ''}'),
                trailing: PopupMenuButton<String>(
                  onSelected: (v) async {
                    switch (v) {
                      case 'default':
                        app.voices.setDefault(pr.lang, pr.id);
                      case 'preview':
                        try {
                          await app.tts.speakPreview(previewTextFor(pr.lang), pr.lang, profile: pr);
                        } catch (e) {
                          if (context.mounted) toast(context, '$e');
                        }
                      case 'edit':
                        _editProfile(pr);
                      case 'delete':
                        app.voices.delete(pr.id);
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'preview', child: Text('Preview')),
                    PopupMenuItem(value: 'default', child: Text('Use as default for its language')),
                    PopupMenuItem(value: 'edit', child: Text('Edit')),
                    PopupMenuItem(value: 'delete', child: Text('Delete')),
                  ],
                ),
              ),
            ListTile(leading: const Icon(Icons.add), title: const Text('New voice profile'), onTap: () => _editProfile()),
            ListTile(
              leading: const Icon(Icons.library_music_outlined),
              title: const Text('Add from the voice library'),
              onTap: () => pickVoiceAsProfile(context),
            ),
            const SectionHeader('On-device models'),
            for (final m in ModelManager.all) _ModelTile(spec: m),
            ExpansionTile(
              title: const Text('More languages (Piper)'),
              subtitle: const Text('Offline voices for German, Russian, Dutch, Polish, Turkish and 13 more languages'),
              children: [for (final m in ModelManager.piper) _ModelTile(spec: m)],
            ),
            ListTile(
              title: const Text('Workers × threads'),
              subtitle: Text(_bench ?? 'Pick the fastest split for this phone'),
              trailing: Text('${app.settings.get<int>(TtsScheduler.workersKey)} × ${app.settings.get<int>(TtsScheduler.threadsKey)}'),
              onTap: () async {
                final engine = app.models.installed(ModelManager.pocket)
                    ? 'pocket-local'
                    : (app.models.installed(ModelManager.kokoro) ? 'kokoro-local' : null);
                if (engine == null) {
                  toast(context, 'Install an on-device model first.');
                  return;
                }
                setState(() => _bench = 'Benchmarking 1×4, 2×2, 4×1…');
                final r = await app.tts.benchmarkLocal(engine);
                setState(() => _bench = r);
              },
            ),
            SwitchListTile(
              title: const Text('Only while charging'),
              value: app.settings.get<bool>('onlyWhileCharging'),
              onChanged: (v) => app.settings.set('onlyWhileCharging', v),
            ),
            SwitchListTile(
              title: const Text('Slow down when the phone is hot'),
              value: app.settings.get<bool>('thermalThrottle'),
              onChanged: (v) => app.settings.set('thermalThrottle', v),
            ),
            _int('batteryMinPercent', 'Pause on-device work below battery', suffix: ' %'),
            const SectionHeader('Audio output'),
            _int('chunkChars', 'Chunk size (characters)'),
            _int('sentencePauseMs', 'Pause between sentences', suffix: ' ms'),
            _int('paragraphPauseMs', 'Pause between paragraphs', suffix: ' ms'),
            _int('chapterPauseMs', 'Pause between chapters', suffix: ' ms'),
            ListTile(
              title: const Text('AAC bitrate'),
              trailing: DropdownButton<int>(
                value: app.settings.get<int>('bitrateKbps'),
                underline: const SizedBox.shrink(),
                items: [for (final k in const [32, 48, 64, 80, 96]) DropdownMenuItem(value: k, child: Text('$k kbps'))],
                onChanged: (v) => app.settings.set('bitrateKbps', v),
              ),
            ),
            SwitchListTile(
              title: const Text('Speak author notes'),
              subtitle: const Text('Notes, forewords/afterwords and summaries are skipped by default'),
              value: app.settings.get<bool>('speakAuthorNotes'),
              onChanged: (v) => app.settings.set('speakAuthorNotes', v),
            ),
            SwitchListTile(
              title: const Text('Delete chunk cache after an audiobook is written'),
              value: app.settings.get<bool>('deleteChunkCache'),
              onChanged: (v) => app.settings.set('deleteChunkCache', v),
            ),
            const SizedBox(height: 32),
          ]));
        },
      ),
    );
  }
}

class _ModelTile extends StatelessWidget {
  const _ModelTile({required this.spec});
  final ModelSpec spec;

  @override
  Widget build(BuildContext context) {
    final app = AppServices.I;
    final installed = app.models.installed(spec);
    final prog = app.models.progress.value[spec.id];
    return ListTile(
      title: Text(spec.name),
      subtitle: prog != null
          ? LinearProgressIndicator(value: prog)
          : Text(installed ? 'Installed · ${spec.license}' : 'About ${spec.sizeMb} MB · ${spec.license}'),
      trailing: prog != null
          ? IconButton(icon: const Icon(Icons.close), tooltip: 'Cancel', onPressed: () => app.models.cancel(spec))
          : installed
              ? IconButton(icon: const Icon(Icons.delete_outline), tooltip: 'Remove', onPressed: () => app.models.remove(spec))
              : IconButton(
                  icon: const Icon(Icons.download),
                  tooltip: 'Download',
                  onPressed: () async {
                    final ok = await confirm(context, 'Download ${spec.name}?',
                        'About ${spec.sizeMb} MB from the sherpa-onnx releases on GitHub.\n\n${spec.attribution}',
                        ok: 'Download');
                    if (!ok) return;
                    final err = await app.models.download(spec);
                    if (context.mounted) toast(context, err ?? '${spec.name} installed');
                  },
                ),
      onLongPress: installed
          ? null
          : () async {
              final url = await promptText(context, 'Download from another URL (.tar.bz2)', initial: spec.url);
              if (url == null || url.isEmpty) return;
              final err = await app.models.download(spec, overrideUrl: url);
              if (context.mounted) toast(context, err ?? '${spec.name} installed');
            },
    );
  }
}

class _ProfileEditor extends StatefulWidget {
  const _ProfileEditor({this.existing});
  final VoiceProfile? existing;
  @override
  State<_ProfileEditor> createState() => _ProfileEditorState();
}

class _ProfileEditorState extends State<_ProfileEditor> {
  AppServices get app => AppServices.I;
  late final _name = TextEditingController(text: widget.existing?.name ?? '');
  late String _engine = widget.existing?.engine ?? 'kokoro-remote';
  late final _voice = TextEditingController(text: widget.existing?.voice ?? '');
  late String _lang = widget.existing?.lang ?? 'en';
  late double _speed = widget.existing?.speed ?? 1.0;
  List<Voice> _voices = [];
  String? _err;

  @override
  void initState() {
    super.initState();
    _loadVoices();
  }

  Future<void> _loadVoices() async {
    try {
      final e = await app.tts.engine(_engine);
      final v = e == null ? <Voice>[] : await e.listVoices();
      if (mounted) setState(() => _voices = v);
    } catch (e) {
      if (mounted) setState(() => _err = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final forLang = _voices.where((v) => v.lang == _lang || v.lang == '*').take(80).toList();
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(widget.existing == null ? 'New voice profile' : 'Edit voice profile', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 12),
        TextField(controller: _name, decoration: const InputDecoration(labelText: 'Name')),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(
            child: DropdownButtonFormField<String>(
              key: ValueKey('lang-$_lang'),
              initialValue: kBookLanguages.contains(_lang) ? _lang : 'en',
              decoration: const InputDecoration(labelText: 'Language'),
              items: [for (final l in kBookLanguages) DropdownMenuItem(value: l, child: Text(langName(l)))],
              onChanged: (v) => setState(() => _lang = v ?? 'en'),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: DropdownButtonFormField<String>(
              key: ValueKey('engine-$_engine'),
              initialValue: _engine,
              decoration: const InputDecoration(labelText: 'Provider'),
              isExpanded: true,
              items: [
                for (final e in {...app.providers.allIds(), _engine})
                  DropdownMenuItem(
                    value: e,
                    child: Text(e == 'kokoro-remote' ? 'Kikiyomu' : app.providers.nameOf(e), overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (v) {
                setState(() {
                  _engine = v ?? 'kokoro-remote';
                  _voices = [];
                });
                _loadVoices();
              },
            ),
          ),
        ]),
        const SizedBox(height: 8),
        EngineBadge(engineId: _engine, large: true),
        const SizedBox(height: 8),
        TextField(
          controller: _voice,
          decoration: InputDecoration(
            labelText: 'Voice',
            helperText: app.providers.isKokoro(_engine) ? 'Mixes work too, e.g. af_bella(2)+af_sky(1)' : null,
            suffixIcon: IconButton(
              tooltip: 'Browse voices',
              icon: const Icon(Icons.library_music_outlined),
              onPressed: () async {
                final v = await showVoicePicker(context, lang: _lang, engine: _engine);
                if (v == null) return;
                final changed = v.engine != _engine;
                setState(() {
                  _engine = v.engine;
                  _voice.text = v.voice;
                  if (v.lang != '*') _lang = v.lang;
                  if (_name.text.trim().isEmpty) _name.text = v.name;
                  if (changed) _voices = [];
                });
                if (changed) _loadVoices();
              },
            ),
          ),
        ),
        if (_err != null) Text(_err!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        if (forLang.isNotEmpty)
          SizedBox(
            height: 150,
            child: SingleChildScrollView(
              child: Wrap(spacing: 6, runSpacing: 6, children: [
                for (final v in forLang)
                  ChoiceChip(
                    label: Text(v.name),
                    selected: _voice.text == v.id,
                    onSelected: (_) => setState(() {
                      _voice.text = v.id;
                      if (_name.text.isEmpty) _name.text = v.name;
                    }),
                  ),
              ]),
            ),
          ),
        Row(children: [
          const Text('Speed'),
          Expanded(
            child: Slider(value: _speed, min: 0.6, max: 1.6, divisions: 20, label: '${_speed.toStringAsFixed(2)}×', onChanged: (v) => setState(() => _speed = v)),
          ),
          Text('${_speed.toStringAsFixed(2)}×'),
        ]),
        const SizedBox(height: 8),
        Row(mainAxisAlignment: MainAxisAlignment.end, children: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: () {
              if (_voice.text.trim().isEmpty) return;
              app.voices.save(
                id: widget.existing?.id,
                name: _name.text.trim().isEmpty ? _voice.text.trim() : _name.text.trim(),
                engine: _engine,
                voice: _voice.text.trim(),
                lang: app.providers.isKokoro(_engine) && RegExp(r'^[a-z][fm]_').hasMatch(_voice.text.trim()) ? kokoroLangOfVoice(_voice.text) : _lang,
                speed: double.parse(_speed.toStringAsFixed(2)),
              );
              Navigator.pop(context);
            },
            child: const Text('Save'),
          ),
        ]),
      ]),
    );
  }
}

// ============================================================== Story sites

class StorySitesPage extends StatelessWidget {
  const StorySitesPage({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppServices.I;
    return Scaffold(
      appBar: AppBar(title: const Text('Story sites')),
      body: ListenableBuilder(
        listenable: app.settings,
        builder: (context, _) {
          final recipes = SiteRecipe.loadAll(app.paths.recipes);
          return Readable(child: ListView(children: [
            const SectionHeader('Archive of Our Own'),
            if (!Platform.isLinux) ListTile(
              leading: const Icon(Icons.login),
              title: const Text('Sign in to AO3'),
              subtitle: const Text('Needed only for works limited to logged-in users. Only the session cookie is kept.'),
              onTap: () => openAo3SignIn(context),
            ),
            ListTile(
              leading: const Icon(Icons.logout),
              title: const Text('Forget AO3 session'),
              onTap: () async {
                await Secrets.setSiteCookies('ao3', null);
                if (context.mounted) toast(context, 'AO3 session removed');
              },
            ),
            SwitchListTile(
              title: const Text('Allow adult works on AO3'),
              value: app.settings.get<bool>('ao3Adult'),
              onChanged: (v) => app.settings.set('ao3Adult', v),
            ),
            const SectionHeader('小説家になろう (Syosetu)'),
            SwitchListTile(
              title: const Text('Allow adult stories (novel18)'),
              subtitle: const Text('Confirms the age check on your behalf'),
              value: app.settings.get<bool>('syosetuAdult'),
              onChanged: (v) => app.settings.set('syosetuAdult', v),
            ),
            const SectionHeader('Downloads'),
            SwitchListTile(
              title: const Text('Keep author notes'),
              subtitle: const Text('Notes are kept in the book, marked, and skipped when reading aloud'),
              value: app.settings.get<bool>('includeAuthorNotes'),
              onChanged: (v) => app.settings.set('includeAuthorNotes', v),
            ),
            SwitchListTile(
              title: const Text('Include downloaded stories in backups'),
              value: app.settings.get<bool>('backupIncludeStories'),
              onChanged: (v) => app.settings.set('backupIncludeStories', v),
            ),
            const SectionHeader('Update checks'),
            SwitchListTile(
              title: const Text('Check followed stories on a schedule'),
              value: app.settings.get<bool>('updateChecks'),
              onChanged: (v) {
                app.settings.set('updateChecks', v);
                _reconfigure();
              },
            ),
            ListTile(
              title: const Text('Interval'),
              trailing: DropdownButton<int>(
                value: app.settings.get<int>('updateIntervalHours'),
                underline: const SizedBox.shrink(),
                items: [for (final h in const [6, 12, 24, 48, 168]) DropdownMenuItem(value: h, child: Text(h == 168 ? 'Weekly' : 'Every $h h'))],
                onChanged: (v) {
                  app.settings.set('updateIntervalHours', v);
                  _reconfigure();
                },
              ),
            ),
            SwitchListTile(
              title: const Text('Only on Wi-Fi'),
              value: app.settings.get<bool>('updateWifiOnly'),
              onChanged: (v) {
                app.settings.set('updateWifiOnly', v);
                _reconfigure();
              },
            ),
            ListTile(
              title: const Text('Auto-generate audio for new chapters'),
              subtitle: const Text('When "Make audio for new chapters" is on for a story'),
              trailing: DropdownButton<String>(
                value: app.settings.get<String>('autoGenCondition'),
                underline: const SizedBox.shrink(),
                items: const [
                  DropdownMenuItem(value: 'wifi_charging', child: Text('While charging')),
                  DropdownMenuItem(value: 'server_only', child: Text('Server voices only')),
                  DropdownMenuItem(value: 'always', child: Text('Any time')),
                ],
                onChanged: (v) => app.settings.set('autoGenCondition', v),
              ),
            ),
            SectionHeader('Site recipes (${recipes.length})'),
            for (final r in recipes)
              ListTile(
                leading: const Icon(Icons.receipt_long_outlined),
                title: Text(r.name),
                subtitle: Text(r.hostPattern),
                trailing: IconButton(
                  icon: const Icon(Icons.copy),
                  tooltip: 'Copy JSON to share',
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: const JsonEncoder.withIndent('  ').convert(r.toJson())));
                    toast(context, 'Recipe copied');
                  },
                ),
              ),
            ListTile(
              leading: const Icon(Icons.add),
              title: const Text('Add a recipe (paste JSON)'),
              subtitle: const Text('{"name","host","title","author","chapterList","content","chapterTitle","next","remove"}'),
              onTap: () async {
                final j = await promptText(context, 'Site recipe JSON', maxLines: 10, hint: '{"name": "Example", "host": "example\\\\.com", "content": "#chapter"}');
                if (j == null || j.trim().isEmpty) return;
                try {
                  final r = SiteRecipe.fromJson(jsonDecode(j) as Map<String, dynamic>);
                  await SiteRecipe.save(app.paths.recipes, r);
                  app.settings.set('recipesChanged', nowMs());
                } catch (e) {
                  if (context.mounted) toast(context, 'Invalid recipe: $e');
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.folder_open),
              title: const Text('Recipes folder'),
              subtitle: Text(app.paths.recipes),
            ),
          ]));
        },
      ),
    );
  }

  void _reconfigure() => unawaited(Background.configure(AppServices.I.settings));
}

// ============================================================== Dictionaries

class DictionariesPage extends StatefulWidget {
  const DictionariesPage({super.key});
  @override
  State<DictionariesPage> createState() => _DictionariesPageState();
}

class _DictionariesPageState extends State<DictionariesPage> {
  AppServices get app => AppServices.I;
  String? _status;

  Future<void> _import() async {
    final lang = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(title: const Text('Dictionary for which language?'), children: [
        for (final l in const ['en', 'ru', 'ja', 'zh'])
          SimpleDialogOption(onPressed: () => Navigator.pop(ctx, l), child: Text(langName(l))),
        SimpleDialogOption(onPressed: () => Navigator.pop(ctx, 'any'), child: const Text('Any language')),
      ]),
    );
    if (lang == null) return;
    final files = await Native.pickFiles();
    if (files.isEmpty) return;
    setState(() => _status = 'Importing…');
    final msg = await app.dict.importFiles(files, lang, onStatus: (s) => setState(() => _status = s));
    setState(() => _status = msg);
  }

  @override
  Widget build(BuildContext context) {
    final dicts = app.dict.list();
    return Scaffold(
      appBar: AppBar(title: const Text('Dictionaries')),
      floatingActionButton: FloatingActionButton.extended(onPressed: _import, icon: const Icon(Icons.add), label: const Text('Import')),
      body: Readable(child: ListView(children: [
        if (_status != null) ListTile(leading: const Icon(Icons.info_outline), title: Text(_status!)),
        if (dicts.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'Suggested:\n'
              '• English, Russian: Wiktionary extracts from kaikki.org (JSONL)\n'
              '• Japanese: JMdict as a Yomitan zip\n'
              '• Chinese: CC-CEDICT (cedict_ts.u8)\n'
              '• Any: StarDict (.ifo + .idx + .dict.dz, or a zip of them)\n\n'
              'Each dictionary keeps its licence text in the dictionaries folder.',
            ),
          ),
        for (final d in dicts)
          SwitchListTile(
            title: Text(d.name),
            subtitle: Text('${langName(d.lang)} · ${d.format} · ${d.entries} entries${d.license != null ? '\n${d.license}' : ''}'),
            isThreeLine: d.license != null,
            value: d.enabled,
            onChanged: (v) => setState(() => app.dict.setEnabled(d.id, v)),
            secondary: IconButton(
              icon: const Icon(Icons.delete_outline),
              onPressed: () async {
                if (await confirm(context, 'Remove ${d.name}?', 'The index and copied files are deleted.', destructive: true, ok: 'Remove')) {
                  await app.dict.remove(d.id);
                  setState(() {});
                }
              },
            ),
          ),
        const SizedBox(height: 80),
      ])),
    );
  }
}

// ================================================================== Backup

class BackupPage extends StatefulWidget {
  const BackupPage({super.key});
  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  AppServices get app => AppServices.I;
  bool _books = true, _audio = false, _dicts = false, _models = false;
  final _pw = TextEditingController();
  Map<String, int>? _sizes;
  String? _status;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    app.backup.sizes().then((s) => setState(() => _sizes = s));
  }

  Future<void> _export() async {
    setState(() {
      _busy = true;
      _status = 'Preparing…';
    });
    try {
      final path = await app.backup.export(
        BackupOptions(books: _books, audiobooks: _audio, dictionaries: _dicts, models: _models, password: _pw.text.isEmpty ? null : _pw.text),
        onStatus: (s) => setState(() => _status = s),
      );
      setState(() => _status = 'Saved in the library: ${p.basename(path)}');
      final ok = await Native.saveFile(path, p.basename(path));
      if (ok) setState(() => _status = 'Exported ${p.basename(path)}');
    } catch (e) {
      setState(() => _status = 'Backup failed: $e');
    } finally {
      setState(() => _busy = false);
    }
  }

  Future<void> _restore() async {
    final files = await Native.pickFiles(multiple: false);
    if (files.isEmpty) return;
    final path = files.first;
    String? password;
    if (await app.backup.isEncrypted(path)) {
      if (!mounted) return;
      password = await promptText(context, 'Backup password', obscure: true);
      if (password == null) return;
    }
    if (!mounted) return;
    final mode = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(title: const Text('Restore how?'), children: [
        SimpleDialogOption(
          onPressed: () => Navigator.pop(ctx, 'merge'),
          child: const ListTile(title: Text('Merge'), subtitle: Text('Match books by content; keep the furthest position')),
        ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(ctx, 'replace'),
          child: const ListTile(title: Text('Replace'), subtitle: Text('Make this library exactly the backup')),
        ),
      ]),
    );
    if (mode == null) return;
    setState(() {
      _busy = true;
      _status = 'Restoring…';
    });
    try {
      final r = await app.backup.restore(path, password: password, replace: mode == 'replace', onStatus: (s) => setState(() => _status = s));
      setState(() => _status = r.message);
      if (r.needsRestart && mounted) {
        await showDialog(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Restored'),
            content: const Text('Kikiyomu will close now. Open it again to use the restored library.'),
            actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
          ),
        );
        exit(0);
      }
    } catch (e) {
      setState(() => _status = 'Restore failed: $e');
    } finally {
      setState(() => _busy = false);
    }
  }

  String _size(String k) => _sizes == null ? '' : ' (${formatBytes(_sizes![k] ?? 0)})';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Backup and restore'),
        bottom: _busy ? const PreferredSize(preferredSize: Size.fromHeight(2), child: LinearProgressIndicator(minHeight: 2)) : null,
      ),
      body: Readable(child: ListView(children: [
        const SectionHeader('Always included'),
        const ListTile(
          leading: Icon(Icons.check),
          title: Text('Database, settings, fonts, site recipes'),
          subtitle: Text('Books, progress, bookmarks, highlights, voice profiles, job history. Server tokens are never included.'),
        ),
        const SectionHeader('Optional'),
        CheckboxListTile(title: Text('Book files${_size('books')}'), value: _books, onChanged: (v) => setState(() => _books = v!)),
        CheckboxListTile(title: Text('Generated and imported audiobooks${_size('audiobooks')}'), value: _audio, onChanged: (v) => setState(() => _audio = v!)),
        CheckboxListTile(title: Text('Dictionaries${_size('dictionaries')}'), value: _dicts, onChanged: (v) => setState(() => _dicts = v!)),
        CheckboxListTile(title: Text('TTS models${_size('models')}'), subtitle: const Text('Can be downloaded again instead'), value: _models, onChanged: (v) => setState(() => _models = v!)),
        Padding(
          padding: const EdgeInsets.all(16),
          child: TextField(
            controller: _pw,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'Password (optional)',
              helperText: 'AES-256-GCM, key derived with Argon2id. There is no way to recover a lost password.',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(children: [
            Expanded(child: FilledButton.icon(onPressed: _busy ? null : _export, icon: const Icon(Icons.save_alt), label: const Text('Create backup'))),
            const SizedBox(width: 12),
            Expanded(child: OutlinedButton.icon(onPressed: _busy ? null : _restore, icon: const Icon(Icons.restore), label: const Text('Restore'))),
          ]),
        ),
        if (_status != null) Padding(padding: const EdgeInsets.all(16), child: Text(_status!)),
      ])),
    );
  }
}

// ================================================================= Storage

class _StoragePage extends StatefulWidget {
  const _StoragePage();
  @override
  State<_StoragePage> createState() => _StoragePageState();
}

class _StoragePageState extends State<_StoragePage> {
  Map<String, int>? _u;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final u = AppServices.I.library.storageUsage();
    setState(() => _u = u);
  }

  @override
  Widget build(BuildContext context) {
    final app = AppServices.I;
    final u = _u;
    final total = u?.values.fold<int>(0, (a, b) => a + b) ?? 0;
    return Scaffold(
      appBar: AppBar(title: const Text('Storage')),
      body: u == null
          ? const Center(child: CircularProgressIndicator())
          : Readable(child: ListView(children: [
              for (final e in u.entries)
                ListTile(
                  title: Text(e.key),
                  subtitle: LinearProgressIndicator(value: total == 0 ? 0 : e.value / total),
                  trailing: Text(formatBytes(e.value)),
                ),
              ListTile(title: const Text('Total'), trailing: Text(formatBytes(total))),
              Padding(
                padding: const EdgeInsets.all(16),
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.cleaning_services_outlined),
                  label: const Text('Clear cache (page cache, finished chunk audio)'),
                  onPressed: () async {
                    final active = app.tts.jobs().any((j) => j.status == 'running' || j.status == 'queued');
                    if (active) {
                      toast(context, 'Wait for generation to finish first.');
                      return;
                    }
                    for (final d in [app.paths.webCache, app.paths.ttsCache]) {
                      final dir = Directory(d);
                      if (await dir.exists()) await dir.delete(recursive: true);
                      await dir.create(recursive: true);
                    }
                    await _load();
                  },
                ),
              ),
            ])),
    );
  }
}

// =================================================================== About

class _AboutPage extends StatelessWidget {
  const _AboutPage();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Licences and attributions')),
      body: Readable(child: ListView(padding: const EdgeInsets.all(16), children: [
        const Text('Kikiyomu 0.1.0', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
        const SizedBox(height: 12),
        for (final m in ModelManager.all) ...[
          Text(m.name, style: const TextStyle(fontWeight: FontWeight.w600)),
          Text(m.attribution),
          const SizedBox(height: 12),
        ],
        const Text('Piper voices', style: TextStyle(fontWeight: FontWeight.w600)),
        const Text('Piper (rhasspy/piper, MIT) voices, packaged by the sherpa-onnx project. Each voice has its own licence; '
            'see huggingface.co/rhasspy/piper-voices.'),
        const SizedBox(height: 12),
        const Text('foliate-js', style: TextStyle(fontWeight: FontWeight.w600)),
        const Text('Ebook rendering by John Factotum, MIT licence (github.com/johnfactotum/foliate-js).'),
        const SizedBox(height: 12),
        const Text('Kokoro-FastAPI', style: TextStyle(fontWeight: FontWeight.w600)),
        const Text('Server voices via remsky/Kokoro-FastAPI (Apache-2.0), running on your own server.'),
        const SizedBox(height: 12),
        const Text('Dictionaries', style: TextStyle(fontWeight: FontWeight.w600)),
        const Text('Each imported dictionary keeps its own licence; see Settings → Dictionaries.'),
        const SizedBox(height: 12),
        const Text('Kikiyomu never removes DRM. Kindle KFX and DRM-protected files are declined.'),
        const SizedBox(height: 20),
        OutlinedButton(onPressed: () => showLicensePage(context: context, applicationName: 'Kikiyomu'), child: const Text('Open-source licences')),
      ])),
    );
  }
}
