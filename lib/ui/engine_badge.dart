import 'package:flutter/material.dart';

import '../app_state.dart';
import '../tts/engine.dart';

/// Where a provider runs: Kikiyomu, your own server, a cloud account, or
/// this phone. Every voice picker shows it, so it is always clear where the
/// book text is sent.

ProviderPlace _place(String id) {
  if (AppServices.ready) return AppServices.I.providers.placeOf(id);
  return switch (id) {
    'kokoro-remote' => ProviderPlace.bookheaven,
    'pocket-local' || 'kokoro-local' || 'piper-local' || 'os-tts' => ProviderPlace.device,
    _ => ProviderPlace.cloud,
  };
}

/// Text leaves the phone.
bool isCloudEngine(String engineId) => _place(engineId) != ProviderPlace.device;

/// Host of the Kikiyomu server, e.g. "tts.sutekihost.com".
String ttsServerHost() {
  final url = AppServices.ready ? AppServices.I.settings.serverUrl : 'https://tts.sutekihost.com';
  final host = Uri.tryParse(url)?.host ?? '';
  return host.isEmpty ? url : host;
}

/// "Kokoro", "Pocket TTS", or the name the user gave a provider.
String engineModelName(String engineId) => switch (engineId) {
      'pocket-local' => 'Pocket TTS',
      'piper-local' => 'Piper',
      'kokoro-local' || 'kokoro-remote' => 'Kokoro',
      'os-tts' => "Phone's voice",
      _ => AppServices.ready ? AppServices.I.providers.nameOf(engineId) : engineId,
    };

/// "Kikiyomu · tts.sutekihost.com", "Cloud · ElevenLabs", "Your server · 192.168.1.10",
/// "Local · on your phone".
String engineWhere(String engineId) {
  final host = AppServices.ready ? AppServices.I.providers.hostOf(engineId) : null;
  return switch (_place(engineId)) {
    ProviderPlace.bookheaven => 'Kikiyomu · ${ttsServerHost()}',
    ProviderPlace.selfHosted => 'Your server · ${host ?? engineModelName(engineId)}',
    ProviderPlace.cloud => 'Cloud · ${engineModelName(engineId)}',
    ProviderPlace.device => 'Local · on your phone',
  };
}

/// "Kokoro — Kikiyomu · tts.sutekihost.com".
String engineLabel(String engineId) => '${engineModelName(engineId)} — ${engineWhere(engineId)}';

IconData engineIcon(String engineId) => switch (_place(engineId)) {
      ProviderPlace.bookheaven => Icons.auto_stories_outlined,
      ProviderPlace.selfHosted => Icons.dns_outlined,
      ProviderPlace.cloud => Icons.cloud_outlined,
      ProviderPlace.device => Icons.phone_android,
    };

/// Small chip with the provider's icon and where it runs.
class EngineBadge extends StatelessWidget {
  const EngineBadge({super.key, required this.engineId, this.large = false});
  final String engineId;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final cloud = isCloudEngine(engineId);
    final fg = cloud ? s.onTertiaryContainer : s.onSecondaryContainer;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: large ? 10 : 6, vertical: large ? 4 : 2),
      decoration: BoxDecoration(color: cloud ? s.tertiaryContainer : s.secondaryContainer, borderRadius: BorderRadius.circular(8)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(engineIcon(engineId), size: large ? 16 : 12, color: fg),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            engineWhere(engineId),
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: large ? 13 : 11, color: fg),
          ),
        ),
      ]),
    );
  }
}
