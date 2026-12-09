import 'package:flutter/material.dart';

import 'theme.dart';

/// IndexedStack that cross-fades the incoming tab. Every tab keeps its state;
/// hidden tabs do not paint, take taps, run tickers or reach the screen reader.
class FadeIndexedStack extends StatelessWidget {
  const FadeIndexedStack({super.key, required this.index, required this.children});
  final int index;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Stack(fit: StackFit.expand, children: [
      for (var i = 0; i < children.length; i++)
        _Tab(key: ValueKey(i), visible: i == index, child: children[i]),
    ]);
  }
}

class _Tab extends StatelessWidget {
  const _Tab({super.key, required this.visible, required this.child});
  final bool visible;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(end: visible ? 1 : 0),
      duration: motion(context, visible ? 220 : 0), // the outgoing tab goes at once
      curve: kEase,
      // HeroMode: a hidden tab's covers and FAB must not fly into pushed routes.
      child: HeroMode(enabled: visible, child: TickerMode(enabled: visible, child: child)),
      builder: (context, v, child) => Offstage(
        offstage: v == 0,
        child: IgnorePointer(
          ignoring: !visible,
          child: ExcludeSemantics(
            excluding: !visible,
            child: Opacity(
              opacity: v,
              child: Transform.translate(offset: Offset(0, (1 - v) * 8), child: child),
            ),
          ),
        ),
      ),
    );
  }
}
