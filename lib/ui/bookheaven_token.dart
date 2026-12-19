import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../core/settings.dart';
import '../tts/server_auth.dart';
import '../tts/server_builds.dart';
import 'widgets.dart';

/// "Kikiyomu access token" row: shows whether the app uses its own
/// self-registered token (with daily limits) or a token you made on the
/// server with `bookheaven-server token add` (no limits), and lets you paste
/// one in.
class BookHeavenTokenTile extends StatefulWidget {
  const BookHeavenTokenTile({super.key});
  @override
  State<BookHeavenTokenTile> createState() => _BookHeavenTokenTileState();
}

class _BookHeavenTokenTileState extends State<BookHeavenTokenTile> {
  String _status = 'Checking…';
  bool? _good;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final has = (await Secrets.serverToken()) != null;
    final auto = await ServerAuth.isAuto();
    final h = await AppServices.I.serverBuilds.health();
    if (!mounted) return;
    setState(() {
      if (h.error != null && !has) {
        _status = 'Automatic: the app gets its own token on first use';
        _good = null;
      } else if (h.error != null) {
        _status = h.error!;
        _good = false;
      } else if (h.unlimited == true) {
        _status = '${auto ? 'Automatic token' : 'Your own token'} · no limits';
        _good = true;
      } else if (h.unlimited == false) {
        final used = h.usedToday, max = h.maxPerDay;
        _status = 'Automatic token · limited'
            '${used != null && max != null ? ' (${_fmt(used)} of ${_fmt(max)} characters today)' : ''}'
            '. Tap to paste your own token for no limits.';
        _good = null;
      } else {
        _status = has ? (auto ? 'Automatic token' : 'Your own token') : 'Not set';
        _good = null;
      }
    });
  }

  static String _fmt(int n) => n >= 1000000 ? '${(n / 1000000).toStringAsFixed(1)} M' : (n >= 1000 ? '${(n / 1000).round()} k' : '$n');

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return ListTile(
      leading: Icon(Icons.key_outlined, color: _good == null ? null : (_good! ? Colors.green : t.colorScheme.error)),
      title: const Text('Kikiyomu access token'),
      subtitle: Text(_status),
      trailing: const Icon(Icons.edit_outlined),
      onTap: () async {
        await showBookHeavenTokenDialog(context);
        if (mounted) {
          setState(() => _status = 'Checking…');
          await _refresh();
        }
      },
    );
  }
}

/// Paste a token made on the server (`bookheaven-server token add "My phone"`)
/// to build without limits, or go back to the automatic one.
Future<void> showBookHeavenTokenDialog(BuildContext context) async {
  final ctrl = TextEditingController();
  final auto = await ServerAuth.isAuto();
  final has = (await Secrets.serverToken()) != null;
  if (!context.mounted) return;
  var hidden = true;
  final action = await showDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setD) => AlertDialog(
        title: const Text('Kikiyomu access token'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Paste the token you made on the server with\n'
              'bookheaven-server token add "My phone"\n'
              'to build without the daily limits.'),
          const SizedBox(height: 12),
          TextField(
            controller: ctrl,
            obscureText: hidden,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: 'Token (bh_…)',
              border: const OutlineInputBorder(),
              suffixIcon: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(
                  tooltip: hidden ? 'Show' : 'Hide',
                  icon: Icon(hidden ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                  onPressed: () => setD(() => hidden = !hidden),
                ),
                IconButton(
                  tooltip: 'Paste',
                  icon: const Icon(Icons.content_paste),
                  onPressed: () async {
                    final c = await Clipboard.getData(Clipboard.kTextPlain);
                    final text = c?.text?.trim() ?? '';
                    if (text.isNotEmpty) ctrl.text = text;
                  },
                ),
              ]),
            ),
          ),
          if (has && !auto)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text('Your own token is in use. Leave empty to keep it.', style: Theme.of(ctx).textTheme.bodySmall),
            ),
        ]),
        actions: [
          if (has && !auto)
            TextButton(onPressed: () => Navigator.pop(ctx, 'auto'), child: const Text('Use automatic token')),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'save'), child: const Text('Use this token')),
        ],
      ),
    ),
  );
  final token = ctrl.text.trim().replaceAll(RegExp(r'\s'), '');
  ctrl.dispose();
  if (!context.mounted) return;

  if (action == 'auto') {
    await ServerAuth.useAutomatic();
    if (context.mounted) toast(context, 'Back to the automatic token (with daily limits)');
    return;
  }
  if (action != 'save' || token.isEmpty) return;
  if (token.length < 16) {
    toast(context, 'That does not look like a full token.');
    return;
  }

  // Keep the old token until the new one is known to work.
  final previous = await Secrets.serverToken();
  final wasAuto = await ServerAuth.isAuto();
  await Secrets.setServerToken(token);
  await ServerAuth.manualTokenSet();
  final ServerHealth h = await AppServices.I.serverBuilds.health();
  if (!context.mounted) return;
  if (h.error != null && h.error!.contains('rejected')) {
    // Wrong token: put the previous one back exactly as it was.
    if (previous == null) {
      await ServerAuth.useAutomatic();
    } else {
      await Secrets.setServerToken(previous);
      if (wasAuto) await ServerAuth.markAuto();
    }
    if (context.mounted) toast(context, 'The server rejected that token. Nothing was changed.');
    return;
  }
  toast(
    context,
    h.unlimited == true
        ? 'Token saved: no limits on this phone'
        : h.error != null
            ? 'Token saved, but the server could not be reached to check it'
            : 'Token saved',
  );
}
