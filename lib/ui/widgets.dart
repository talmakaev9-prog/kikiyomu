import 'dart:io';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/cover_thumbs.dart';
import '../core/models.dart';
import 'cover_frame.dart';

String formatBytes(int b) {
  if (b < 1024) return '$b B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(0)} KB';
  if (b < 1024 * 1024 * 1024) return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
  return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

const languageNames = {
  'en': 'English',
  'ru': 'Русский',
  'ja': '日本語',
  'zh': '中文',
  'de': 'Deutsch',
  'fr': 'Français',
  'es': 'Español',
  'it': 'Italiano',
  'ko': '한국어',
  'pt': 'Português',
  'hi': 'हिन्दी',
  'nl': 'Nederlands',
  'pl': 'Polski',
  'tr': 'Türkçe',
  'sv': 'Svenska',
  'cs': 'Čeština',
  'uk': 'Українська',
  'da': 'Dansk',
  'fi': 'Suomi',
  'el': 'Ελληνικά',
  'hu': 'Magyar',
  'ro': 'Română',
  'no': 'Norsk',
  'ca': 'Català',
  'ar': 'العربية',
  'vi': 'Tiếng Việt',
  'id': 'Bahasa Indonesia',
  '': 'Unknown',
};

String langName(String code) => languageNames[code] ?? code.toUpperCase();

/// 2:3 cover with a hairline edge; placeholder while loading or when missing.
class BookCover extends StatelessWidget {
  const BookCover({super.key, required this.book, this.width, this.showBadges = true, this.heroTag, this.shadow = false});
  final Book book;
  final double? width;
  final bool showBadges;
  final Object? heroTag;

  /// A soft shadow under the cover: for single large covers, not grid tiles.
  final bool shadow;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final original = AppServices.I.library.coverPath(book);
    final thumb = original == null ? null : CoverThumbs.lookup(original);
    final placeholder = Container(
      color: scheme.secondaryContainer,
      padding: const EdgeInsets.all(8),
      alignment: Alignment.center,
      child: Text(
        book.title,
        textAlign: TextAlign.center,
        maxLines: 5,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: scheme.onSecondaryContainer, fontWeight: FontWeight.w600),
      ),
    );
    Widget img = original == null
        ? placeholder
        : LayoutBuilder(builder: (context, box) {
            // Decode at the size actually drawn, rounded up to a 120 px bucket
            // so neighbouring tiles share image-cache entries.
            final logical = box.maxWidth.isFinite ? box.maxWidth : (width ?? 160);
            final px = (logical * MediaQuery.devicePixelRatioOf(context) / 120).ceil() * 120;
            return Image.file(
              File(thumb ?? original),
              fit: BoxFit.cover,
              cacheWidth: thumb != null && px >= CoverThumbs.width ? null : px,
              gaplessPlayback: true,
              filterQuality: FilterQuality.medium,
              errorBuilder: (_, __, ___) => placeholder,
              frameBuilder: (c, child, frame, sync) =>
                  frame == null && !sync ? ColoredBox(color: scheme.surfaceContainerHighest) : child,
            );
          });
    if (heroTag != null) img = Hero(tag: heroTag!, child: img);
    return Semantics(
      label: '${book.title} by ${book.author}',
      image: true,
      child: SizedBox(
        width: width,
        child: AspectRatio(
          aspectRatio: 2 / 3,
          child: Stack(fit: StackFit.expand, children: [
            CoverFrame(shadow: shadow, child: img),
            if (showBadges) ...[
              if (book.progress > 0 && !book.finished)
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: Container(
                    padding: const EdgeInsets.all(2),
                    decoration: BoxDecoration(color: scheme.surface.withValues(alpha: 0.9), shape: BoxShape.circle),
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(value: book.progress.clamp(0.0, 1.0).toDouble(), strokeWidth: 3),
                    ),
                  ),
                ),
              if (book.finished)
                Positioned(right: 6, bottom: 6, child: Icon(Icons.check_circle, color: scheme.primary, size: 22)),
              Positioned(
                left: 6,
                top: 6,
                child: Row(children: [
                  if (book.isAudio || book.hasAudio) _badge(context, Icons.headphones),
                  if (book.hasNewChapters) _badge(context, null, label: 'NEW', amber: true),
                ]),
              ),
            ],
          ]),
        ),
      ),
    );
  }

  Widget _badge(BuildContext context, IconData? icon, {String? label, bool amber = false}) {
    final scheme = Theme.of(context).colorScheme;
    final bg = amber ? scheme.tertiaryContainer : scheme.primary;
    final fg = amber ? scheme.onTertiaryContainer : scheme.onPrimary;
    return Container(
      margin: const EdgeInsets.only(right: 4),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(8)),
      child: icon != null
          ? Icon(icon, size: 14, color: fg)
          : Text(label!, style: TextStyle(color: fg, fontSize: 10, fontWeight: FontWeight.w700)),
    );
  }
}

/// Keeps a list or form at most [max] wide and centred on tablets; phones
/// are unaffected.
class Readable extends StatelessWidget {
  const Readable({super.key, required this.child, this.max = 760});
  final Widget child;
  final double max;

  @override
  Widget build(BuildContext context) =>
      Align(alignment: Alignment.topCenter, child: ConstrainedBox(constraints: BoxConstraints(maxWidth: max), child: child));
}

class EmptyState extends StatelessWidget {
  const EmptyState({super.key, required this.icon, required this.title, required this.message, this.action});
  final IconData icon;
  final String title;
  final String message;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 64, color: t.colorScheme.outline),
          const SizedBox(height: 16),
          Text(title, style: t.textTheme.titleLarge, textAlign: TextAlign.center),
          const SizedBox(height: 8),
          Text(message, style: t.textTheme.bodyMedium, textAlign: TextAlign.center),
          if (action != null) ...[const SizedBox(height: 20), action!],
        ]),
      ),
    );
  }
}

class SectionHeader extends StatelessWidget {
  const SectionHeader(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 6),
        child: Text(text, style: Theme.of(context).textTheme.titleSmall?.copyWith(color: Theme.of(context).colorScheme.primary)),
      );
}

void toast(BuildContext context, String msg) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(msg)));
}

Future<bool> confirm(BuildContext context, String title, String message, {String ok = 'OK', bool destructive = false}) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Text(message),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        FilledButton(
          style: destructive ? FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error) : null,
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(ok),
        ),
      ],
    ),
  );
  return r == true;
}

Future<String?> promptText(BuildContext context, String title, {String initial = '', String? hint, bool obscure = false, int maxLines = 1}) {
  final c = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: c,
        autofocus: true,
        obscureText: obscure,
        maxLines: obscure ? 1 : maxLines,
        decoration: InputDecoration(hintText: hint),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('OK')),
      ],
    ),
  );
}
