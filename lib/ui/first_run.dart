import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../core/native.dart';
import '../core/settings.dart';
import '../tts/server_auth.dart';

/// Three skippable steps: library folder, server, optional model download
/// (models are offered later in Settings once the library exists).
class FirstRunScreen extends StatefulWidget {
  const FirstRunScreen({super.key, required this.onDone});
  final Future<void> Function(String root) onDone;

  @override
  State<FirstRunScreen> createState() => _FirstRunScreenState();
}

class _FirstRunScreenState extends State<FirstRunScreen> {
  final _desktop = Platform.isWindows || Platform.isLinux;
  int _step = 0;
  String? _folder;
  bool _hasAccess = false;
  final _server = TextEditingController(text: kDefaultServer);
  final _token = TextEditingController();
  String? _serverStatus;
  bool? _serverOk;
  bool _checking = false;
  bool _existingLibrary = false;

  @override
  void initState() {
    super.initState();
    Native.hasAllFilesAccess().then((v) => setState(() => _hasAccess = v));
    if (Platform.isIOS || kPlayBuild) _useDefault();
    LibraryPointer.read().then((v) {
      if (v != null) setState(() => _folder = v);
    });
  }

  Future<void> _grant() async {
    final ok = await Native.requestAllFilesAccess();
    setState(() => _hasAccess = ok);
  }

  Future<void> _pick() async {
    final r = await Native.pickFolder();
    if (r == null) return;
    if (r.path == null) {
      if (!mounted) return;
      await showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Cloud folder'),
          content: Text(_desktop
              ? 'This folder is not on this computer\'s disk. Pick a folder on the computer; you can keep a copy elsewhere with Settings → Backup.'
              : 'This folder is not on the phone\'s own storage (for example Google Drive). For now, pick a folder on the phone; '
                  'you can keep a copy in Drive with Settings → Backup.'),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
        ),
      );
      return;
    }
    final existing = await File(p.join(r.path!, '.bookheaven', 'library.db')).exists();
    setState(() {
      _folder = r.path;
      _existingLibrary = existing;
    });
  }

  Future<void> _useDefault() async {
    final root = await Native.storageRoot();
    final dir = p.join(root, 'Kikiyomu');
    await Directory(dir).create(recursive: true);
    setState(() {
      _folder = dir;
      _existingLibrary = File(p.join(dir, '.bookheaven', 'library.db')).existsSync();
    });
  }

  bool _autoChecked = false;

  /// Connects to the server. With no token typed, the app registers itself
  /// with Kikiyomu (no account, nothing to paste); a typed token (made with
  /// `bookheaven-server token add`) is checked as is.
  Future<void> _checkServer() async {
    setState(() {
      _checking = true;
      _serverStatus = null;
      _serverOk = null;
    });
    final url = _server.text.trim().replaceAll(RegExp(r'/+$'), '');
    final typed = _token.text.trim();
    final sw = Stopwatch()..start();
    try {
      // A different server than the one a self-made token belongs to: start over.
      if (url != kDefaultServer && typed.isEmpty) await ServerAuth.serverChanged();
      final token = typed.isNotEmpty ? typed : await ServerAuth.tokenFor(url);
      final dio = Dio(BaseOptions(connectTimeout: const Duration(seconds: 10), validateStatus: (_) => true));
      final headers = {if (token != null) 'Authorization': 'Bearer $token'};
      var r = await dio.get<dynamic>('$url/api/v1/health', options: Options(headers: headers));
      final bookheaven = r.statusCode != 404;
      // A plain Kokoro server has no /api/v1: check its voice list instead.
      if (!bookheaven) r = await dio.get<dynamic>('$url/v1/audio/voices', options: Options(headers: headers));
      sw.stop();
      if (!mounted) return;
      final ok = r.statusCode == 200;
      final unlimited = ok && bookheaven && r.data is Map && (r.data as Map).containsKey('limits') && (r.data as Map)['limits'] == null;
      setState(() {
        _serverOk = ok;
        _serverStatus = ok
            ? (bookheaven
                ? 'Connected to Kikiyomu · ${sw.elapsedMilliseconds} ms${unlimited ? ' · your token, no limits' : ''}'
                : 'Connected · ${sw.elapsedMilliseconds} ms')
            : r.statusCode == 401 || r.statusCode == 403
                ? (typed.isNotEmpty ? 'That token was rejected. Check it, or clear it to use the automatic one.' : 'The server refused a new device right now. You can continue; the app tries again later.')
                : 'The server answered HTTP ${r.statusCode}. You can continue; the app tries again later.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _serverOk = false;
        _serverStatus = 'Not reachable right now. You can continue; the app connects when it needs to.';
      });
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  void _enterStep(int i) {
    setState(() => _step = i);
    if (i == 1 && !_autoChecked) {
      _autoChecked = true;
      _checkServer();
    }
  }

  Future<void> _finish() async {
    final folder = _folder;
    if (folder == null) return;
    await Native.requestNotificationPermission();
    await LibraryPointer.write(folder);
    // Only a typed token replaces the automatic one.
    final typed = _token.text.trim();
    if (typed.isNotEmpty) {
      await Secrets.setServerToken(typed);
      await ServerAuth.manualTokenSet();
    }
    await widget.onDone(folder);
    // The server address is a library setting (it travels with the folder).
    final url = _server.text.trim();
    if (AppServices.ready && url.isNotEmpty && url != AppServices.I.settings.serverUrl) {
      AppServices.I.settings.set('serverUrl', url);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Scaffold(
      body: SafeArea(
        child: Stepper(
          currentStep: _step,
          onStepTapped: _enterStep,
          onStepContinue: () {
            if (_step < 2) {
              _enterStep(_step + 1);
            } else {
              _finish();
            }
          },
          onStepCancel: _step == 0 ? null : () => setState(() => _step--),
          controlsBuilder: (c, d) => Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Row(children: [
              FilledButton(
                onPressed: (_step == 0 && (_folder == null || (!_hasAccess && !kPlayBuild))) ? null : d.onStepContinue,
                child: Text(_step == 2 ? 'Open my library' : 'Next'),
              ),
              const SizedBox(width: 8),
              if (_step > 0) TextButton(onPressed: d.onStepCancel, child: const Text('Back')),
            ]),
          ),
          steps: [
            Step(
              title: const Text('Library folder'),
              subtitle: const Text('Books, audiobooks, dictionaries and settings live here'),
              isActive: _step >= 0,
              content: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(
                  Platform.isIOS
                      ? 'Everything lives in one folder, in the Files app under On My iPhone → Kikiyomu. Copy that folder to another device and the whole library moves with it.'
                      : kPlayBuild
                      ? 'Your books are kept in Kikiyomu\'s own storage, so no permission is needed. Uninstalling the app can delete them: use Settings → Backup and restore first.'
                      : _desktop
                          ? 'Pick one folder for everything. Copy that folder to another computer and the whole library moves with it.'
                          : 'Pick one folder for everything. Copy that folder to another phone and the whole library moves with it.',
                  style: t.textTheme.bodyMedium,
                ),
                const SizedBox(height: 12),
                if (Platform.isIOS || kPlayBuild) ...[
                  // No folder choice on iOS: apps can only keep their own folder.
                ] else if (!_hasAccess) ...[
                  Text('Kikiyomu needs "All files access" to read and write that folder directly.', style: t.textTheme.bodySmall),
                  const SizedBox(height: 8),
                  FilledButton.tonalIcon(onPressed: _grant, icon: const Icon(Icons.folder_open), label: const Text('Allow file access')),
                ] else ...[
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    FilledButton.tonalIcon(onPressed: _pick, icon: const Icon(Icons.folder), label: const Text('Choose folder')),
                    OutlinedButton(onPressed: _useDefault, child: Text(_desktop ? 'Use Documents › Kikiyomu' : 'Use /Kikiyomu')),
                  ]),
                ],
                if (_folder != null) ...[
                  const SizedBox(height: 12),
                  ListTile(contentPadding: EdgeInsets.zero, leading: const Icon(Icons.check_circle, color: Colors.green), title: Text(_folder!)),
                  if (_existingLibrary)
                    Text('This folder already has a Kikiyomu library. It will be restored, with progress and bookmarks.',
                        style: t.textTheme.bodySmall),
                ],
                const SizedBox(height: 8),
                if (!Platform.isIOS && !kPlayBuild) Text('You can change this later.', style: t.textTheme.bodySmall),
              ]),
            ),
            Step(
              title: const Text('Audiobook voices'),
              subtitle: const Text('Kikiyomu voices are ready: nothing to set up'),
              isActive: _step >= 1,
              content: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(
                  'Audiobooks are made with Kokoro voices on the Kikiyomu server, in English, Japanese, Chinese, '
                  'Spanish, French, Italian, Portuguese and Hindi. No account or key is needed.',
                  style: t.textTheme.bodyMedium,
                ),
                const SizedBox(height: 12),
                Row(children: [
                  if (_checking) const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                  if (_serverOk != null) Icon(_serverOk! ? Icons.check_circle : Icons.info_outline, color: _serverOk! ? Colors.green : t.colorScheme.outline),
                  const SizedBox(width: 8),
                  Expanded(child: Text(_checking ? 'Connecting…' : (_serverStatus ?? ''))),
                ]),
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: const Text('Advanced: own server or access token'),
                  children: [
                    TextField(controller: _server, decoration: const InputDecoration(labelText: 'Server address', border: OutlineInputBorder())),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _token,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: 'Access token (optional)',
                        helperText: 'Only for a token made on the server (no limits). Leave empty for the automatic one.',
                        helperMaxLines: 2,
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton(onPressed: _checking ? null : _checkServer, child: const Text('Check again')),
                    ),
                    const SizedBox(height: 8),
                  ],
                ),
              ]),
            ),
            Step(
              title: const Text('On-device voices (optional)'),
              isActive: _step >= 2,
              content: Text(
                'English audiobooks can be made on ${_desktop ? 'this computer' : 'the phone'} with Pocket TTS, and Chinese works offline with Kokoro. '
                'Download them any time from Settings → TTS and voices (about 130–140 MB each).',
                style: t.textTheme.bodyMedium,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
