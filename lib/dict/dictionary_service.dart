import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../core/db.dart';
import '../core/models.dart';
import '../core/paths.dart';
import 'deinflect.dart';

class DictInfo {
  DictInfo(this.id, this.name, this.lang, this.format, this.entries, this.enabled, this.license);
  final int id;
  final String name;
  final String lang;
  final String format;
  final int entries;
  final bool enabled;
  final String? license;
}

class DictHit {
  DictHit({
    required this.dictName,
    required this.term,
    this.reading,
    required this.definition,
    required this.fmt,
    required this.matchedLength,
  });
  final String dictName;
  final String term;
  final String? reading;
  final String definition;
  final String fmt; // text | html
  final int matchedLength;
}

class LookupResult {
  LookupResult(this.query, this.hits, this.lang);
  final String query;
  final List<DictHit> hits;
  final String lang;
  Map<String, List<DictHit>> get byDict {
    final m = <String, List<DictHit>>{};
    for (final h in hits) {
      m.putIfAbsent(h.dictName, () => []).add(h);
    }
    return m;
  }
}

/// Offline dictionaries (StarDict, Yomitan, Wiktionary/kaikki JSONL, CC-CEDICT)
/// indexed into SQLite, plus per-language word finding.
class DictionaryService {
  DictionaryService(this.app);
  final AppServices app;

  List<DictInfo> list() => app.db
      .query('SELECT * FROM dictionaries ORDER BY lang, name')
      .map((r) => DictInfo(r['id'] as int, r['name'] as String, r['lang'] as String, r['format'] as String,
          r['entries'] as int? ?? 0, (r['enabled'] as int? ?? 1) == 1, r['license'] as String?))
      .toList();

  void setEnabled(int id, bool v) => app.db.update('dictionaries', {'enabled': v ? 1 : 0}, 'id=?', [id]);

  Future<void> remove(int id) async {
    final r = app.db.first('SELECT path FROM dictionaries WHERE id=?', [id]);
    app.db.exec('DELETE FROM dict_entries WHERE dict_id=?', [id]);
    app.db.exec('DELETE FROM dict_forms WHERE dict_id=?', [id]);
    app.db.delete('dictionaries', 'id=?', [id]);
    final path = r?['path'] as String?;
    if (path != null) {
      final d = Directory(app.paths.abs(path));
      if (await d.exists()) await d.delete(recursive: true);
    }
  }

  /// Imports one dictionary from the picked files. Returns a message.
  Future<String> importFiles(List<String> files, String lang, {void Function(String)? onStatus}) async {
    if (files.isEmpty) return 'No files.';
    final lower = files.map((f) => f.toLowerCase()).toList();
    String kind;
    var name = p.basenameWithoutExtension(files.first).replaceFirst(RegExp(r'^\d{10,}_'), '');
    if (lower.any((f) => f.endsWith('.mdx') || f.endsWith('.mdd'))) {
      return 'MDict (.mdx) files are not supported yet. Use a StarDict, Yomitan or Wiktionary (kaikki.org) version.';
    }
    if (lower.any((f) => f.endsWith('.zip'))) {
      final zip = files[lower.indexWhere((f) => f.endsWith('.zip'))];
      final a = ZipDecoder().decodeStream(InputFileStream(zip));
      final names = a.files.map((f) => f.name.toLowerCase()).toList();
      if (names.any((n) => n.endsWith('index.json')) && names.any((n) => n.contains('term_bank'))) {
        kind = 'yomitan';
        final idx = a.files.firstWhere((f) => f.name.toLowerCase().endsWith('index.json'));
        try {
          final j = jsonDecode(utf8.decode(idx.content as List<int>)) as Map<String, dynamic>;
          name = (j['title'] as String?) ?? name;
        } catch (_) {}
      } else if (names.any((n) => n.endsWith('.ifo'))) {
        kind = 'stardict';
      } else {
        await a.clear();
        return 'This zip does not look like a Yomitan or StarDict dictionary.';
      }
      await a.clear();
    } else if (lower.any((f) => f.endsWith('.ifo') || f.endsWith('.idx') || f.endsWith('.dict') || f.endsWith('.dz'))) {
      kind = 'stardict';
      if (!lower.any((f) => f.endsWith('.ifo')) || !lower.any((f) => f.endsWith('.idx'))) {
        return 'Pick all StarDict files together (.ifo, .idx and .dict or .dict.dz).';
      }
    } else if (lower.any((f) => f.endsWith('.jsonl') || f.endsWith('.json'))) {
      kind = 'wiktionary';
    } else if (lower.any((f) => f.contains('cedict') || f.endsWith('.u8'))) {
      kind = 'cedict';
      lang = 'zh';
      name = 'CC-CEDICT';
    } else {
      return 'Unrecognised dictionary format.';
    }

    // Copy the source files (with their licence text) into dictionaries/.
    final dir = p.join(app.paths.dictionaries, safeName(name, max: 60));
    await Directory(dir).create(recursive: true);
    final copied = <String>[];
    for (final f in files) {
      final dest = p.join(dir, p.basename(f).replaceFirst(RegExp(r'^\d{10,}_'), ''));
      if (f != dest) await File(f).copy(dest);
      copied.add(dest);
      if (f.contains('${Platform.pathSeparator}incoming${Platform.pathSeparator}')) {
        try {
          await File(f).delete();
        } catch (_) {}
      }
    }
    final license = switch (kind) {
      'cedict' => 'CC-CEDICT, CC BY-SA 4.0, MDBG.',
      'wiktionary' => 'Wiktionary content (CC BY-SA 4.0 / GFDL), via kaikki.org.',
      _ => null,
    };
    final id = app.db.insert('dictionaries', {
      'name': name,
      'lang': lang,
      'format': kind,
      'path': app.paths.rel(dir),
      'license': license,
      'entries': 0,
      'enabled': 1,
      'created_at': nowMs(),
    });
    await app.db.mirrorNow();
    onStatus?.call('Indexing $name…');
    final dbPath = app.db.livePath;
    try {
      final count = await _runIndex(dbPath, id, kind, copied, lang);
      app.db.update('dictionaries', {'entries': count}, 'id=?', [id]);
      return 'Imported $name: $count entries.';
    } catch (e) {
      await remove(id);
      return 'Import failed: $e';
    }
  }

  // ----------------------------------------------------------------- lookup

  List<DictHit> _query(List<String> terms, String lang, int matched) {
    if (terms.isEmpty) return const [];
    final q = List.filled(terms.length, '?').join(',');
    final rows = app.db.query(
      '''SELECT e.term, e.reading, e.definition, e.fmt, d.name FROM dict_entries e
         JOIN dictionaries d ON d.id = e.dict_id
         WHERE d.enabled = 1 AND (d.lang = ? OR d.lang = 'any')
           AND (e.term IN ($q) OR e.reading IN ($q))
         ORDER BY d.id LIMIT 40''',
      [lang, ...terms, ...terms],
    );
    // Keep the order of [terms] (surface form before de-inflected forms).
    final hits = rows
        .map((r) => DictHit(
              dictName: r['name'] as String,
              term: r['term'] as String,
              reading: r['reading'] as String?,
              definition: r['definition'] as String,
              fmt: r['fmt'] as String? ?? 'text',
              matchedLength: matched,
            ))
        .toList();
    hits.sort((a, b) {
      int rank(DictHit h) {
        final i = terms.indexOf(h.term);
        return i < 0 ? terms.length : i;
      }

      return rank(a).compareTo(rank(b));
    });
    return hits;
  }

  List<String> _lemmasFromForms(String form, String lang) => app.db
      .query(
        '''SELECT DISTINCT f.lemma FROM dict_forms f JOIN dictionaries d ON d.id = f.dict_id
           WHERE d.enabled = 1 AND d.lang = ? AND f.form = ? LIMIT 8''',
        [lang, form],
      )
      .map((r) => r['lemma'] as String)
      .toList();

  bool get hasAny => (app.db.scalar('SELECT COUNT(*) FROM dictionaries WHERE enabled=1') as int? ?? 0) > 0;

  /// [selected] is the selected text; [following] is the text from the start of
  /// the selection onwards (used for longest-match in CJK).
  LookupResult lookup(String selected, {String following = '', required String lang}) {
    final l = lang.split('-').first.toLowerCase();
    final sel = selected.trim();
    if (l == 'ja' || l == 'zh') {
      final src = (following.trim().isNotEmpty ? following.trim() : sel).replaceAll(RegExp(r'\s'), '');
      final maxLen = src.length < (l == 'ja' ? 14 : 10) ? src.length : (l == 'ja' ? 14 : 10);
      for (var n = maxLen; n >= 1; n--) {
        final cand = src.substring(0, n);
        final terms = [cand, if (l == 'ja') ...deinflectJapanese(cand)];
        final hits = _query(terms, l, n);
        if (hits.isNotEmpty) return LookupResult(cand, hits, l);
      }
      return LookupResult(sel, const [], l);
    }
    final word = sel.replaceAll(RegExp(r'^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$', unicode: true), '');
    if (word.isEmpty) return LookupResult(sel, const [], l);
    final lowerW = word.toLowerCase();
    final terms = <String>{word, lowerW, stripStress(lowerW)};
    for (final t in [...terms]) {
      terms.addAll(_lemmasFromForms(t, l));
    }
    if (l == 'en') terms.addAll(lemmatizeEnglish(word));
    var hits = _query(terms.toList(), l, word.length);
    if (hits.isEmpty && l == 'ru') {
      for (final stem in russianStems(lowerW)) {
        final rows = app.db.query(
          '''SELECT e.term FROM dict_entries e JOIN dictionaries d ON d.id=e.dict_id
             WHERE d.enabled=1 AND d.lang='ru' AND e.term >= ? AND e.term < ? ORDER BY length(e.term) LIMIT 3''',
          [stem, '$stem￿'],
        );
        if (rows.isNotEmpty) {
          hits = _query(rows.map((r) => r['term'] as String).toList(), l, word.length);
          if (hits.isNotEmpty) break;
        }
      }
    }
    if (hits.isEmpty && l != 'en' && l.isNotEmpty) {
      // Many users read with an English-language dictionary for any language.
      hits = _query(terms.toList(), 'any', word.length);
    }
    return LookupResult(word, hits, l);
  }

  // ------------------------------------------------------------- vocabulary

  int saveWord({
    required String term,
    String? reading,
    String? definition,
    String? sentence,
    int? bookId,
    Locator? locator,
    String? lang,
  }) =>
      app.db.insert('vocab', {
        'term': term,
        'reading': reading,
        'definition': definition,
        'sentence': sentence,
        'book_id': bookId,
        'locator': locator?.encode(),
        'lang': lang,
        'created_at': nowMs(),
      });

  List<VocabEntry> vocabulary({String query = ''}) {
    final rows = query.isEmpty
        ? app.db.query('SELECT * FROM vocab ORDER BY created_at DESC')
        : app.db.query('SELECT * FROM vocab WHERE term LIKE ? OR definition LIKE ? ORDER BY created_at DESC',
            ['%$query%', '%$query%']);
    return rows.map(VocabEntry.fromRow).toList();
  }

  void deleteWord(int id) => app.db.delete('vocab', 'id=?', [id]);

  /// Anki-friendly CSV: Front, Reading, Back, Sentence, Source.
  Future<String> exportCsv() async {
    String esc(String? s) => '"${(s ?? '').replaceAll('"', '""').replaceAll('\n', '<br>')}"';
    final sb = StringBuffer('#separator:Comma\n#html:true\n#columns:Front,Reading,Back,Sentence,Source\n');
    for (final v in vocabulary()) {
      final book = v.bookId == null ? null : app.library.bookById(v.bookId!);
      sb.writeln([esc(v.term), esc(v.reading), esc(v.definition), esc(v.sentence), esc(book?.title)].join(','));
    }
    final path = p.join(app.paths.cache, 'kikiyomu-vocabulary.csv');
    await File(path).writeAsString(sb.toString());
    return path;
  }
}

String plainDefinition(DictHit h) {
  if (h.fmt != 'html') return h.definition;
  return h.definition
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'</(p|div|li)>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'<[^>]+>'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
}

// ===================================================================== worker

Future<int> _runIndex(String dbPath, int id, String kind, List<String> files, String lang) =>
    Isolate.run(() => _indexWorker(dbPath, id, kind, files, lang));


int _indexWorker(String dbPath, int dictId, String kind, List<String> files, String lang) {
  final db = Db.openRaw(dbPath);
  var count = 0;
  final ins = db.prepare('INSERT INTO dict_entries(dict_id, term, reading, definition, fmt) VALUES(?,?,?,?,?)');
  final insForm = db.prepare('INSERT INTO dict_forms(dict_id, form, lemma) VALUES(?,?,?)');
  var inTx = 0;
  void begin() => db.execute('BEGIN');
  void commit() => db.execute('COMMIT');
  void add(String term, String? reading, String def, String fmt) {
    if (term.isEmpty || def.isEmpty) return;
    ins.execute([dictId, term, reading, def, fmt]);
    count++;
    if (++inTx >= 5000) {
      commit();
      begin();
      inTx = 0;
    }
  }

  void addForm(String form, String lemma) {
    if (form.isEmpty || form == lemma) return;
    insForm.execute([dictId, form, lemma]);
    if (++inTx >= 5000) {
      commit();
      begin();
      inTx = 0;
    }
  }

  begin();
  try {
    switch (kind) {
      case 'cedict':
        for (final f in files) {
          for (final line in File(f).readAsLinesSync()) {
            if (line.startsWith('#') || line.trim().isEmpty) continue;
            final m = RegExp(r'^(\S+)\s+(\S+)\s+\[([^\]]*)\]\s+/(.*)/\s*$').firstMatch(line);
            if (m == null) continue;
            final trad = m.group(1)!, simp = m.group(2)!, pin = pinyinMarks(m.group(3)!);
            final defs = m.group(4)!.split('/').where((s) => s.isNotEmpty).toList();
            final def = defs.length == 1 ? defs.first : [for (var i = 0; i < defs.length; i++) '${i + 1}. ${defs[i]}'].join('\n');
            add(simp, pin, trad == simp ? def : '$def\n[$trad]', 'text');
            if (trad != simp) add(trad, pin, '$def\n[$simp]', 'text');
          }
        }
      case 'wiktionary':
        for (final f in files) {
          final raf = File(f).openSync();
          try {
            _forEachLine(raf, (line) {
              if (line.isEmpty || line[0] != '{') return;
              Map<String, dynamic> j;
              try {
                j = jsonDecode(line) as Map<String, dynamic>;
              } catch (_) {
                return;
              }
              final word = j['word'] as String?;
              if (word == null) return;
              final pos = j['pos'] as String? ?? '';
              final senses = (j['senses'] as List?) ?? const [];
              final glosses = <String>[];
              for (final s in senses) {
                final g = (s as Map)['glosses'] as List?;
                if (g != null && g.isNotEmpty) glosses.add(g.map((e) => e.toString()).join(': '));
                if (glosses.length >= 12) break;
              }
              if (glosses.isEmpty) {
                // Form-of entries ("plural of X") still help lemmatisation.
                for (final s in senses) {
                  final fo = (s as Map)['form_of'] as List?;
                  if (fo != null) {
                    for (final x in fo) {
                      final lemma = (x as Map)['word'] as String?;
                      if (lemma != null) addForm(stripStress(word.toLowerCase()), stripStress(lemma));
                    }
                  }
                }
                return;
              }
              String? ipa;
              for (final s in (j['sounds'] as List?) ?? const []) {
                final i = (s as Map)['ipa'] as String?;
                if (i != null) {
                  ipa = i;
                  break;
                }
              }
              final def = [
                if (pos.isNotEmpty) '($pos)',
                for (var i = 0; i < glosses.length; i++) '${i + 1}. ${glosses[i]}',
              ].join('\n');
              final term = stripStress(word);
              add(term, ipa, def, 'text');
              if (term.toLowerCase() != term) add(term.toLowerCase(), ipa, def, 'text');
              for (final fm in (j['forms'] as List?) ?? const []) {
                final form = (fm as Map)['form'] as String?;
                if (form == null || form.contains(' ') && !word.contains(' ')) continue;
                addForm(stripStress(form.toLowerCase()), term);
              }
            });
          } finally {
            raf.closeSync();
          }
        }
      case 'yomitan':
        final zip = files.firstWhere((f) => f.toLowerCase().endsWith('.zip'));
        final a = ZipDecoder().decodeStream(InputFileStream(zip));
        for (final f in a.files) {
          final n = f.name.toLowerCase();
          if (!f.isFile || !p.basename(n).startsWith('term_bank')) continue;
          final list = jsonDecode(utf8.decode(f.content as List<int>)) as List;
          for (final e in list) {
            final row = e as List;
            if (row.length < 6) continue;
            final term = row[0].toString();
            final reading = row[1].toString();
            final tags = row[2]?.toString() ?? '';
            final gloss = row[5];
            final parts = <String>[];
            if (gloss is List) {
              for (final g in gloss) {
                final t = _yomitanText(g).trim();
                if (t.isNotEmpty) parts.add(t);
              }
            } else {
              // v1: glossary items are the remaining columns.
              for (final g in row.skip(5)) {
                if (g is String && g.isNotEmpty) parts.add(g);
              }
            }
            if (parts.isEmpty) continue;
            final def = [
              if (tags.isNotEmpty) '($tags)',
              if (parts.length == 1) parts.first else for (var i = 0; i < parts.length; i++) '${i + 1}. ${parts[i]}',
            ].join('\n');
            add(term, reading.isEmpty || reading == term ? null : reading, def, 'text');
          }
        }
      case 'stardict':
        count += _stardict(files, add, addForm);
    }
    commit();
  } catch (e) {
    try {
      db.execute('ROLLBACK');
    } catch (_) {}
    ins.dispose();
    insForm.dispose();
    db.dispose();
    rethrow;
  }
  ins.dispose();
  insForm.dispose();
  db.dispose();
  return count;
}

/// Reads a (possibly huge) text file line by line without loading it whole.
void _forEachLine(RandomAccessFile raf, void Function(String line) onLine) {
  const chunk = 1 << 20;
  final pending = BytesBuilder(copy: false);
  while (true) {
    final bytes = raf.readSync(chunk);
    if (bytes.isEmpty) break;
    var start = 0;
    for (var i = 0; i < bytes.length; i++) {
      if (bytes[i] == 0x0A) {
        pending.add(Uint8List.sublistView(bytes, start, i));
        onLine(utf8.decode(pending.takeBytes(), allowMalformed: true).trimRight());
        start = i + 1;
      }
    }
    if (start < bytes.length) pending.add(Uint8List.fromList(bytes.sublist(start)));
  }
  if (pending.length > 0) onLine(utf8.decode(pending.takeBytes(), allowMalformed: true).trimRight());
}

String _yomitanText(dynamic g) {
  if (g == null) return '';
  if (g is String) return g;
  if (g is List) return g.map(_yomitanText).join();
  if (g is Map) {
    final type = g['type'];
    if (type == 'text') return g['text']?.toString() ?? '';
    if (type == 'image') return '';
    final tag = g['tag'];
    final inner = _yomitanText(g['content']);
    if (tag == 'li' || tag == 'div' || tag == 'p' || tag == 'tr') return '$inner\n';
    if (tag == 'br') return '\n';
    if (tag == 'rt' || tag == 'rp') return '';
    return inner;
  }
  return g.toString();
}

int _stardict(
  List<String> files,
  void Function(String, String?, String, String) add,
  void Function(String, String) addForm,
) {
  // Files may come loose or inside a zip.
  final contents = <String, Uint8List>{};
  for (final f in files) {
    final lf = f.toLowerCase();
    if (lf.endsWith('.zip')) {
      final a = ZipDecoder().decodeStream(InputFileStream(f));
      for (final e in a.files) {
        if (e.isFile) contents[e.name.toLowerCase()] = Uint8List.fromList(e.content as List<int>);
      }
    } else {
      contents[lf] = File(f).readAsBytesSync();
    }
  }
  Uint8List? find(bool Function(String) test) {
    for (final e in contents.entries) {
      if (test(e.key)) return e.value;
    }
    return null;
  }

  final ifo = find((n) => n.endsWith('.ifo'));
  final idx = find((n) => n.endsWith('.idx')) ?? (find((n) => n.endsWith('.idx.gz')) != null ? Uint8List.fromList(gzip.decode(find((n) => n.endsWith('.idx.gz'))!)) : null);
  var dict = find((n) => n.endsWith('.dict'));
  final dz = find((n) => n.endsWith('.dict.dz') || n.endsWith('.dz'));
  if (dict == null && dz != null) dict = Uint8List.fromList(gzip.decode(dz));
  if (ifo == null || idx == null || dict == null) throw StateError('StarDict needs .ifo, .idx and .dict(.dz)');
  final info = <String, String>{};
  for (final line in utf8.decode(ifo, allowMalformed: true).split('\n')) {
    final i = line.indexOf('=');
    if (i > 0) info[line.substring(0, i).trim()] = line.substring(i + 1).trim();
  }
  final sts = info['sametypesequence'];
  final off64 = info['idxoffsetbits'] == '64';
  final isHtml = sts != null && (sts.contains('h') || sts.contains('g') || sts.contains('x'));
  final bd = ByteData.sublistView(idx);
  final words = <String>[];
  var pos = 0;
  while (pos < idx.length) {
    var end = pos;
    while (end < idx.length && idx[end] != 0) {
      end++;
    }
    if (end + (off64 ? 13 : 9) > idx.length) break;
    final word = utf8.decode(idx.sublist(pos, end), allowMalformed: true);
    var q = end + 1;
    final offset = off64 ? bd.getUint64(q) : bd.getUint32(q);
    q += off64 ? 8 : 4;
    final size = bd.getUint32(q);
    q += 4;
    pos = q;
    words.add(word);
    if (offset + size > dict.length) continue;
    final data = dict.sublist(offset, offset + size);
    String def;
    var fmt = isHtml ? 'html' : 'text';
    if (sts != null) {
      def = utf8.decode(data, allowMalformed: true).replaceAll('\x00', '\n');
    } else {
      // Type char + NUL-terminated text, repeated.
      final type = data.isEmpty ? 'm' : String.fromCharCode(data[0]);
      if ('hgx'.contains(type)) fmt = 'html';
      def = utf8.decode(data.sublist(data.isEmpty ? 0 : 1), allowMalformed: true).replaceAll('\x00', '\n');
    }
    add(word, null, def.trim(), fmt);
  }
  final syn = find((n) => n.endsWith('.syn'));
  if (syn != null) {
    final sd = ByteData.sublistView(syn);
    var sp = 0;
    while (sp < syn.length) {
      var end = sp;
      while (end < syn.length && syn[end] != 0) {
        end++;
      }
      if (end + 5 > syn.length) break;
      final form = utf8.decode(syn.sublist(sp, end), allowMalformed: true);
      final wi = sd.getUint32(end + 1);
      if (wi < words.length) addForm(form.toLowerCase(), words[wi]);
      sp = end + 5;
    }
  }
  return 0; // entries counted by add()
}
