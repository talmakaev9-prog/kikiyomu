import 'package:flutter/material.dart';

import 'theme.dart';

/// A cover with depth: a page block (two sheets offset 1.5 and 3 px behind it)
/// and, for large covers, one soft shadow. Grid tiles pass [shadow]: false; a
/// blur on every tile was the old grid's scroll jank. Pitch Black: edges only.
/// Platform-free, so the browser app uses it too.
class CoverFrame extends StatelessWidget {
  const CoverFrame({super.key, required this.child, this.shadow = false, this.radius = 8});
  final Widget child;
  final bool shadow;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final s = t.colorScheme;
    final oled = isOled(t);
    final r = BorderRadius.circular(radius);
    Widget sheet(double d, Color c) => Positioned(
          left: d,
          top: d,
          right: -d,
          bottom: -d,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: oled ? Colors.black : c, // Pitch Black: pixels off, edges only
              borderRadius: r,
              border: Border.all(color: s.outlineVariant, width: oled ? 1 : 0.5),
            ),
          ),
        );
    return Stack(clipBehavior: Clip.none, fit: StackFit.expand, children: [
      sheet(3, s.surfaceContainerHighest),
      sheet(1.5, s.surfaceContainerHigh),
      DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: r,
          boxShadow: shadow && !oled
              ? [BoxShadow(color: Colors.black.withValues(alpha: 0.3), blurRadius: 14, offset: const Offset(0, 6))]
              : null,
        ),
        position: DecorationPosition.background,
        child: DecoratedBox(
          // A hairline so light covers keep an edge on light grounds.
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(borderRadius: r, border: Border.all(color: s.outlineVariant.withValues(alpha: 0.8))),
          child: ClipRRect(borderRadius: r, child: child),
        ),
      ),
    ]);
  }
}
