import 'package:flutter/material.dart';

import '../app_state.dart';

const _pages = [
  (
    Icons.add_circle_outline,
    'Add your first book',
    'On the Library tab, tap Add books. Pick an ebook or audiobook file from your phone, or paste a link to a web story.\n\n'
        'You can also tap Share in another app (a browser or a file manager) and choose Kikiyomu.',
  ),
  (
    Icons.menu_book_outlined,
    'Read',
    'Tap a cover, then Read.\n\n'
        'Tap the right side of the page to go forward and the left side to go back. '
        'Tap the middle for chapters, text size and colours. Your place is saved by itself.',
  ),
  (
    Icons.record_voice_over_outlined,
    'Turn a book into an audiobook',
    'Open a book’s page and tap Generate audiobook. Pick a voice and start.\n\n'
        'It takes a while. The Queue tab shows how far it is, and you can listen to finished chapters before the rest is done.',
  ),
  (
    Icons.headphones_outlined,
    'Listen',
    'Tap Listen on a book’s page. A small player stays at the bottom of the app: tap it to open the full player, '
        'and drag the full player down to put it away.\n\n'
        'Speed, sleep timer, chapters and bookmarks are under the play button.',
  ),
  (
    Icons.link,
    'Follow web stories',
    'Add books → Add a story from a link saves a story from AO3, Syosetu and similar sites as a book.\n\n'
        'Kikiyomu can check followed stories for new chapters. The options are in Settings → Story sites.',
  ),
  (
    Icons.settings_outlined,
    'Make it yours',
    'Settings has themes, reading fonts, dictionaries and voices.\n\n'
        'Settings → Backup and restore saves your library to one file, for a new phone or just in case.\n\n'
        'You can see this guide again any time in Settings → Help.',
  ),
];

/// Shows the guide once per library, the first time the app's home appears.
void showTutorialOnce(BuildContext context) {
  final s = AppServices.I.settings;
  if (s.get<bool>('tutorialSeen')) return;
  s.set('tutorialSeen', true);
  openTutorial(context);
}

void openTutorial(BuildContext context) => Navigator.of(context)
    .push(MaterialPageRoute<void>(fullscreenDialog: true, builder: (_) => const TutorialScreen()));

class TutorialScreen extends StatefulWidget {
  const TutorialScreen({super.key});

  @override
  State<TutorialScreen> createState() => _TutorialScreenState();
}

class _TutorialScreenState extends State<TutorialScreen> {
  final _ctrl = PageController();
  int _page = 0;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _go(int i) {
    if (MediaQuery.of(context).disableAnimations) {
      _ctrl.jumpToPage(i);
    } else {
      _ctrl.animateToPage(i, duration: const Duration(milliseconds: 250), curve: Curves.easeOutCubic);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final last = _page == _pages.length - 1;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        actions: [
          if (!last) TextButton(onPressed: () => Navigator.pop(context), child: const Text('Skip')),
        ],
      ),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: PageView.builder(
              controller: _ctrl,
              onPageChanged: (i) => setState(() => _page = i),
              itemCount: _pages.length,
              itemBuilder: (_, i) {
                final (icon, title, body) = _pages[i];
                // Scrollable: large text or a phone on its side must not clip.
                return Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(32),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 480),
                      child: Column(children: [
                        CircleAvatar(
                          radius: 56,
                          backgroundColor: t.colorScheme.primaryContainer,
                          child: Icon(icon, size: 56, color: t.colorScheme.onPrimaryContainer),
                        ),
                        const SizedBox(height: 28),
                        Semantics(header: true, child: Text(title, style: t.textTheme.headlineSmall, textAlign: TextAlign.center)),
                        const SizedBox(height: 16),
                        Text(body, style: t.textTheme.bodyLarge, textAlign: TextAlign.center),
                      ]),
                    ),
                  ),
                );
              },
            ),
          ),
          Semantics(
            label: 'Step ${_page + 1} of ${_pages.length}',
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              for (var i = 0; i < _pages.length; i++)
                Container(
                  width: i == _page ? 20 : 8,
                  height: 8,
                  margin: const EdgeInsets.symmetric(horizontal: 4),
                  decoration: BoxDecoration(
                    color: i == _page ? t.colorScheme.primary : t.colorScheme.outlineVariant,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
            // OverflowBar: the two buttons stack when large text does not fit on one line.
            child: OverflowBar(
              alignment: MainAxisAlignment.spaceBetween,
              overflowAlignment: OverflowBarAlignment.center,
              children: [
                _page > 0 ? TextButton(onPressed: () => _go(_page - 1), child: const Text('Back')) : const SizedBox.shrink(),
                FilledButton(
                  onPressed: last ? () => Navigator.pop(context) : () => _go(_page + 1),
                  child: Text(last ? 'Start reading' : 'Next'),
                ),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}
