import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/native.dart';
import '../reader/reader_screen.dart';
import 'widgets.dart';

/// Saved vocabulary with the sentence it came from; export to Anki CSV.
class WordsScreen extends StatefulWidget {
  const WordsScreen({super.key});

  @override
  State<WordsScreen> createState() => _WordsScreenState();
}

class _WordsScreenState extends State<WordsScreen> {
  AppServices get app => AppServices.I;
  String _q = '';

  Future<void> _export() async {
    final path = await app.dict.exportCsv();
    final ok = await Native.saveFile(path, 'kikiyomu-vocabulary.csv', mimeType: 'text/csv');
    if (mounted && ok) toast(context, 'Exported');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Words'),
        actions: [IconButton(tooltip: 'Export for Anki (CSV)', icon: const Icon(Icons.ios_share), onPressed: _export)],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(60),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: SearchBar(hintText: 'Search saved words', leading: const Icon(Icons.search), onChanged: (v) => setState(() => _q = v)),
          ),
        ),
      ),
      body: ListenableBuilder(
        listenable: app.db.table('vocab'),
        builder: (context, _) {
          final words = app.dict.vocabulary(query: _q);
          if (words.isEmpty) {
            return const EmptyState(
              icon: Icons.translate,
              title: 'No saved words',
              message: 'Long-press a word while reading, then tap the bookmark in the lookup sheet to save it here.',
            );
          }
          return ListView.separated(
            itemCount: words.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (c, i) {
              final w = words[i];
              final book = w.bookId == null ? null : app.library.bookById(w.bookId!);
              return Dismissible(
                key: ValueKey(w.id),
                direction: DismissDirection.endToStart,
                background: Container(
                  color: Theme.of(c).colorScheme.errorContainer,
                  alignment: Alignment.centerRight,
                  padding: const EdgeInsets.only(right: 24),
                  child: const Icon(Icons.delete_outline),
                ),
                onDismissed: (_) => app.dict.deleteWord(w.id),
                child: ExpansionTile(
                  title: Text(w.reading != null && w.reading!.isNotEmpty ? '${w.term}  ·  ${w.reading}' : w.term),
                  subtitle: Text(
                    (w.definition ?? '').split('\n').first,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  expandedCrossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (w.definition != null) SelectableText(w.definition!),
                    if (w.sentence != null && w.sentence!.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text('“${w.sentence}”', style: Theme.of(c).textTheme.bodySmall?.copyWith(fontStyle: FontStyle.italic)),
                    ],
                    if (book != null)
                      TextButton.icon(
                        icon: const Icon(Icons.menu_book),
                        label: Text('Back to ${book.title}'),
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute(builder: (_) => ReaderScreen(book: book, initialCfi: w.locator?.cfi)),
                        ),
                      ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}
