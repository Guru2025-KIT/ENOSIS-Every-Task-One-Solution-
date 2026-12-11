import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/time_slot.dart';

/// What the faculty chose in the preview dialog before downloading.
class ExportOptions {
  final Map<String, String> header; // institute, institute_sub, department, academic_year, semester, title
  final Map<String, String> classTeachers; // class name -> teacher
  final List<Map<String, String>> signatures; // [{label, name}]
  final List<String> classes; // classes to include (empty = all)

  const ExportOptions({
    required this.header,
    required this.classTeachers,
    required this.signatures,
    required this.classes,
  });
}

// Same palette (and the same "sorted by name" assignment) as the backend PDF renderer,
// so the preview shows exactly the colours that are printed.
const List<List<int>> _palette = [
  [0xFFDCE8F5, 0xFF1F3A5F],
  [0xFFE0EDE3, 0xFF2F4F3A],
  [0xFFF3EAD3, 0xFF5C4A1E],
  [0xFFF2DFE3, 0xFF6B2D3B],
  [0xFFE6E3F3, 0xFF40386B],
  [0xFFF6E3D6, 0xFF6B3A1F],
  [0xFFD8ECEC, 0xFF1F4F52],
  [0xFFE3E8EF, 0xFF2D3B4F],
  [0xFFEBEED6, 0xFF4A5220],
  [0xFFEBDDEB, 0xFF5A2F5A],
  [0xFFD9EAF7, 0xFF1B4B6B],
  [0xFFF7E8CF, 0xFF6B4A12],
  [0xFFDDF0E6, 0xFF1F5A3D],
  [0xFFF5DDD8, 0xFF6B2E24],
  [0xFFE0E4F6, 0xFF2F3A75],
  [0xFFE9E6DC, 0xFF4A4636],
];


// ---- short forms (mirror of backend timetable_pdf.py: short_subject / short_person) ----
const _stop = {'and', 'of', 'the', 'for', 'to', 'in', 'on', 'a', 'an', 'with'};
const _labWords = {'lab', 'laboratory', 'practical', 'practicals'};
const _titles = {'dr', 'prof', 'mr', 'mrs', 'ms', 'miss', 'shri', 'smt', 'er', 'sir'};
final _romanRe = RegExp(r'^(?:i{1,3}|iv|v|vi{0,3}|ix|x)$', caseSensitive: false);

List<String> _wordsOf(String name) => RegExp(r'[A-Za-z]+|\d+').allMatches(name.replaceAll(RegExp(r'\([^)]*\)'), ' ')).map((m) => m.group(0)!).toList();

const _noise = {'minor', 'level', 'courses', 'course', 'program', 'programme', 'elective', 'tech', 'btech', 'sem', 'semester'};
final _tagRe = RegExp(r'\b(MDM|PE|OE|IE|DE)[\s\-_]*([0-9]+|IV|V?I{1,3}|V|X)\b', caseSensitive: false);

String shortSubject(String name) {
  var tag = '';
  final m = _tagRe.firstMatch(name);
  if (m != null) tag = (m.group(1)! + m.group(2)!).toUpperCase();
  var n = name.replaceAll(_tagRe, ' ');
  n = n.replaceAll(RegExp(r'\b(?:[A-Za-z]\.)+[A-Za-z]+\b'), ' ');
  n = n.replaceAll(RegExp(r'\b[A-Za-z]{2,}\d{3,}\b'), ' ');
  n = n.replaceAll(RegExp(r'\bsem(?:ester)?[\s\-]*(?:[ivx]+|\d+)\b', caseSensitive: false), ' ');
  var ws = _wordsOf(n).where((w) => !_noise.contains(w.toLowerCase())).toList();
  if (ws.isEmpty) ws = _wordsOf(name);
  final lab = ws.any((w) => _labWords.contains(w.toLowerCase()));
  final core = ws.where((w) => !_labWords.contains(w.toLowerCase()) && !_stop.contains(w.toLowerCase())).toList();
  final tail = <String>[];
  while (core.length > 1 && (RegExp(r'^\d+$').hasMatch(core.last) || _romanRe.hasMatch(core.last))) {
    tail.insert(0, core.removeLast().toUpperCase());
  }
  String base;
  if (core.length <= 1) {
    base = core.isNotEmpty ? core.first : (ws.isNotEmpty ? ws.first : name);
    if (base.length > 6) base = base.substring(0, 4).toUpperCase();
    if (core.length == 1 && base.length <= 3) base = base.toUpperCase();
  } else {
    base = core.map((w) => w[0].toUpperCase()).join();
    if (base.length > 6) base = base.substring(0, 6);
  }
  return base + (tail.isNotEmpty ? '-${tail.join()}' : '') + (tag.isNotEmpty ? '-$tag' : '') + (lab ? ' Lab' : '');
}

String shortPerson(String name) {
  final ws = _wordsOf(name).where((w) => !_titles.contains(w.toLowerCase())).toList();
  if (ws.isEmpty) return name.trim().length > 3 ? name.trim().substring(0, 3).toUpperCase() : name.trim().toUpperCase();
  if (ws.length == 1) return ws.first.length > 3 ? ws.first.substring(0, 3) : ws.first;
  final i = ws.map((w) => w[0].toUpperCase()).join();
  return i.length > 4 ? i.substring(0, 4) : i;
}

/// short form per name; a clash lengthens the later name so two names never share a short form
Map<String, String> uniqueShorts(Iterable<String> names, String Function(String) fn) {
  final out = <String, String>{};
  final taken = <String, String>{};
  final list = names.where((n) => n.isNotEmpty).toSet().toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  for (final n in list) {
    var cand = fn(n);
    var k = 0;
    while (taken.containsKey(cand.toLowerCase()) && taken[cand.toLowerCase()] != n) {
      k++;
      final ws = _wordsOf(n);
      final last = ws.isNotEmpty ? ws.last : '';
      cand = fn(n).replaceAll(' Lab', '') + (last.length > k ? last.substring(1, k + 1).toUpperCase() : '$k') + (fn(n).endsWith(' Lab') ? ' Lab' : '');
    }
    taken[cand.toLowerCase()] = n;
    out[n] = cand;
  }
  return out;
}

class _Item {
  final String subject, faculty, room, batch;
  const _Item(this.subject, this.faculty, this.room, this.batch);
  String get sig => '$subject|$faculty|$room|$batch';
}

bool _isFree(String s) {
  final t = s.trim().toLowerCase();
  return t.isEmpty || t == 'free' || t == '-' || t == '--' || t == 'none' || t == 'break' || t == 'holiday';
}

List<String> _parts(String v) => v.trim().isEmpty ? [] : v.split(' | ').map((e) => e.trim()).toList();

List<_Item> _parseCell(List<String>? cell) {
  if (cell == null || cell.isEmpty) return [];
  String at(int i) => i < cell.length ? cell[i] : '';
  final subs = _parts(at(0));
  if (subs.isEmpty || subs.every(_isFree)) return [];
  List<String> align(List<String> v) {
    final n = subs.length;
    if (n == 1) return [v.where((e) => e.isNotEmpty).join(', ')];
    if (v.length == n) return v;
    if (v.length == 1) return List.filled(n, v.first);
    return List.generate(n, (i) => i < v.length ? v[i] : '');
  }

  final facs = align(_parts(at(1)));
  final rooms = align(_parts(at(2)));
  final bats = align(_parts(at(3)));
  return List.generate(subs.length, (i) {
    final b = bats[i];
    final bl = b.toLowerCase();
    final batch = (bl == 'all' || bl == '-' || bl.isEmpty || bl.startsWith('track')) ? '' : b;
    return _Item(subs[i], facs[i], rooms[i], batch);
  });
}

class _Block {
  final int col, span;
  final List<_Item> items;
  final bool isLab;
  const _Block(this.col, this.span, this.items, this.isLab);
}

Future<ExportOptions?> showTimetableExportDialog(
  BuildContext context, {
  required Map<String, Map<String, List<String>>> grids,
  required List<String> days,
  required List<TimeSlot> slots,
  required String viewType, // class | faculty | room
  required String initialTarget,
  required bool allClasses,
  required Map<String, String> defaults,
}) {
  return showDialog<ExportOptions>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _ExportDialog(
      grids: grids,
      days: days,
      slots: slots,
      viewType: viewType,
      initialTarget: initialTarget,
      allClasses: allClasses,
      defaults: defaults,
    ),
  );
}

class _ExportDialog extends StatefulWidget {
  final Map<String, Map<String, List<String>>> grids;
  final List<String> days;
  final List<TimeSlot> slots;
  final String viewType, initialTarget;
  final bool allClasses;
  final Map<String, String> defaults;
  const _ExportDialog({
    required this.grids,
    required this.days,
    required this.slots,
    required this.viewType,
    required this.initialTarget,
    required this.allClasses,
    required this.defaults,
  });

  @override
  State<_ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<_ExportDialog> {
  static const _prefsKey = 'timetable_export_options_v1';
  final Map<String, TextEditingController> _h = {};
  final Map<String, TextEditingController> _teachers = {};
  final List<TextEditingController> _sigLabel = [];
  final List<TextEditingController> _sigName = [];
  late String _previewClass;

  List<String> get _classes {
    final names = widget.allClasses
        ? (widget.grids.keys.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase())))
        : [widget.initialTarget];
    return names.where((n) => widget.grids.containsKey(n)).toList();
  }

  bool get _isClassView => widget.viewType == 'class';

  @override
  void initState() {
    super.initState();
    for (final k in ['institute', 'institute_sub', 'department', 'academic_year', 'semester', 'title']) {
      _h[k] = TextEditingController(text: widget.defaults[k] ?? '')..addListener(_refresh);
    }
    final cls = _classes;
    _previewClass = cls.isNotEmpty ? cls.first : (widget.grids.keys.isNotEmpty ? widget.grids.keys.first : '');
    for (final c in cls) {
      _teachers[c] = TextEditingController()..addListener(_refresh);
    }
    _addSignature('Head of Department', '');
    _restore();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  void _addSignature(String label, String name) {
    _sigLabel.add(TextEditingController(text: label)..addListener(_refresh));
    _sigName.add(TextEditingController(text: name)..addListener(_refresh));
  }

  /// Remember the last heading / teachers / signatures so they only have to be typed once.
  Future<void> _restore() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_prefsKey);
      if (raw == null) return;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      final hdr = Map<String, dynamic>.from(m['header'] ?? {});
      hdr.forEach((k, v) {
        if (_h.containsKey(k) && (v as String).isNotEmpty) _h[k]!.text = v;
      });
      final t = Map<String, dynamic>.from(m['teachers'] ?? {});
      t.forEach((k, v) {
        if (_teachers.containsKey(k)) _teachers[k]!.text = v as String;
      });
      final sigs = (m['signatures'] as List?) ?? [];
      if (sigs.isNotEmpty) {
        for (final c in [..._sigLabel, ..._sigName]) {
          c.dispose();
        }
        _sigLabel.clear();
        _sigName.clear();
        for (final s in sigs) {
          _addSignature(s['label'] ?? '', s['name'] ?? '');
        }
      }
      if (mounted) setState(() {});
    } catch (_) {}
  }

  Future<void> _persist(ExportOptions o) async {
    try {
      final p = await SharedPreferences.getInstance();
      final old = jsonDecode(p.getString(_prefsKey) ?? '{}') as Map<String, dynamic>;
      final t = Map<String, dynamic>.from(old['teachers'] ?? {})..addAll(o.classTeachers);
      await p.setString(_prefsKey, jsonEncode({'header': o.header, 'teachers': t, 'signatures': o.signatures}));
    } catch (_) {}
  }

  ExportOptions _collect() => ExportOptions(
        header: {for (final e in _h.entries) e.key: e.value.text.trim()},
        classTeachers: {for (final e in _teachers.entries) e.key: e.value.text.trim()},
        signatures: [
          for (int i = 0; i < _sigLabel.length; i++)
            if (_sigLabel[i].text.trim().isNotEmpty) {'label': _sigLabel[i].text.trim(), 'name': _sigName[i].text.trim()},
        ],
        classes: _classes,
      );

  @override
  void dispose() {
    for (final c in [..._h.values, ..._teachers.values, ..._sigLabel, ..._sigName]) {
      c.dispose();
    }
    super.dispose();
  }

  Widget _field(String label, String key, {String? hint}) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: TextField(
          controller: _h[key],
          decoration: InputDecoration(labelText: label, hintText: hint, border: const OutlineInputBorder(), isDense: true),
        ),
      );

  Widget _form() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text('Heading', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
        const SizedBox(height: 8),
        _field('Institute name', 'institute', hint: "e.g. KIT's College of Engineering, Kolhapur"),
        _field('Second line (optional)', 'institute_sub', hint: 'e.g. (An Autonomous Institute)'),
        _field('Department', 'department'),
        Row(children: [
          Expanded(child: _field('Academic year', 'academic_year', hint: '2026-27')),
          const SizedBox(width: 8),
          Expanded(child: _field('Semester', 'semester', hint: 'Odd Sem I')),
        ]),
        _field('Title line (optional)', 'title', hint: 'Time Table A.Y. 2026-27 (Odd Sem I)'),
        if (_isClassView) ...[
          const Divider(height: 24),
          const Text('Class teachers', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
          const SizedBox(height: 8),
          for (final c in _classes)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: TextField(
                controller: _teachers[c],
                decoration: InputDecoration(labelText: 'Class teacher - $c', border: const OutlineInputBorder(), isDense: true),
              ),
            ),
        ],
        const Divider(height: 24),
        const Text('Signature block (bottom of every page)', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
        const SizedBox(height: 8),
        for (int i = 0; i < _sigLabel.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(children: [
              Expanded(
                child: TextField(
                  controller: _sigLabel[i],
                  decoration: const InputDecoration(labelText: 'Title', border: OutlineInputBorder(), isDense: true),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _sigName[i],
                  decoration: const InputDecoration(labelText: 'Name (optional)', border: OutlineInputBorder(), isDense: true),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close, size: 18),
                tooltip: 'Remove',
                onPressed: () => setState(() {
                  _sigLabel.removeAt(i).dispose();
                  _sigName.removeAt(i).dispose();
                }),
              ),
            ]),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: const Icon(Icons.add),
            label: const Text('Add signature'),
            onPressed: () => setState(() => _addSignature('', '')),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final classes = _classes;
    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      child: SizedBox(
        width: size.width * 0.95 > 1250 ? 1250 : size.width * 0.95,
        height: size.height * 0.92,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 12, 6),
              child: Row(children: [
                const Expanded(
                  child: Text('Preview & edit before downloading PDF',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                ),
                if (classes.length > 1)
                  DropdownButton<String>(
                    value: classes.contains(_previewClass) ? _previewClass : classes.first,
                    items: [for (final c in classes) DropdownMenuItem(value: c, child: Text('Preview: $c'))],
                    onChanged: (v) => setState(() => _previewClass = v ?? _previewClass),
                  ),
              ]),
            ),
            const Divider(height: 1),
            Expanded(
              child: LayoutBuilder(builder: (context, c) {
                final narrow = c.maxWidth < 800;
                final preview = Container(
                  color: const Color(0xFFE2E8F0),
                  padding: const EdgeInsets.all(12),
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.contain,
                      child: _PagePreview(
                        grid: widget.grids[_previewClass] ?? const {},
                        days: widget.days,
                        slots: widget.slots,
                        header: {for (final e in _h.entries) e.key: e.value.text.trim()},
                        viewLine: '${{'class': 'Class', 'faculty': 'Faculty', 'room': 'Room'}[widget.viewType] ?? ''}: $_previewClass',
                        classTeacher: _teachers[_previewClass]?.text.trim() ?? '',
                        showRoom: _isClassView,
                        signatures: [
                          for (int i = 0; i < _sigLabel.length; i++)
                            if (_sigLabel[i].text.trim().isNotEmpty) [_sigLabel[i].text.trim(), _sigName[i].text.trim()],
                        ],
                      ),
                    ),
                  ),
                );
                if (narrow) {
                  return Column(children: [SizedBox(height: 260, child: preview), Expanded(child: _form())]);
                }
                return Row(children: [
                  SizedBox(width: 380, child: _form()),
                  const VerticalDivider(width: 1),
                  Expanded(child: preview),
                ]);
              }),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                Text('${classes.length} page${classes.length == 1 ? '' : 's'} - one page per ${widget.viewType}',
                    style: const TextStyle(color: Colors.black54)),
                const SizedBox(width: 16),
                TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                const SizedBox(width: 8),
                FilledButton.icon(
                  icon: const Icon(Icons.picture_as_pdf),
                  label: const Text('Download PDF'),
                  onPressed: () {
                    final o = _collect();
                    _persist(o);
                    Navigator.pop(context, o);
                  },
                ),
              ]),
            ),
          ],
        ),
      ),
    );
  }
}

/// A4-landscape (842 x 595) replica of the printed page, scaled by the parent FittedBox.
class _PagePreview extends StatelessWidget {
  final Map<String, List<String>> grid;
  final List<String> days;
  final List<TimeSlot> slots;
  final Map<String, String> header;
  final String viewLine, classTeacher;
  final bool showRoom;
  final List<List<String>> signatures;

  const _PagePreview({
    required this.grid,
    required this.days,
    required this.slots,
    required this.header,
    required this.viewLine,
    required this.classTeacher,
    required this.showRoom,
    required this.signatures,
  });

  static const double _w = 842, _h = 595, _m = 24, _dayW = 58, _brkW = 20;

  @override
  Widget build(BuildContext context) {
    // blocks per day (labs spanning consecutive teaching slots are merged)
    final cols = slots;
    final nTeach = cols.where((s) => !s.isBreak).length;
    final nBrk = cols.length - nTeach;
    final slotW = (_w - 2 * _m - _dayW - nBrk * _brkW) / (nTeach == 0 ? 1 : nTeach);

    List<_Item> cellAt(String day, int ci) => _parseCell(grid['${day}_${cols[ci].lectureNumber}']);

    final subjects = <String>{};
    final perDay = <String, List<_Block>>{};
    for (final d in days) {
      final blocks = <_Block>[];
      int c = 0;
      while (c < cols.length) {
        if (cols[c].isBreak) {
          c++;
          continue;
        }
        final items = _parseCell(grid['${d}_${cols[c].lectureNumber}']);
        if (items.isEmpty) {
          c++;
          continue;
        }
        final isLab = items.any((i) => i.batch.isNotEmpty);
        int span = 1;
        final sig = items.map((e) => e.sig).join('#');
        while (isLab &&
            c + span < cols.length &&
            !cols[c + span].isBreak &&
            cellAt(d, c + span).map((e) => e.sig).join('#') == sig) {
          span++;
        }
        for (final i in items) {
          subjects.add(i.subject);
        }
        blocks.add(_Block(c, span, items, isLab));
        c += span;
      }
      perDay[d] = blocks;
    }
    final sorted = subjects.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    final color = {for (int i = 0; i < sorted.length; i++) sorted[i]: _palette[i % _palette.length]};

    // legend counts (same rule as the PDF: lectures = periods, labs = sessions)
    final lec = <String, int>{}, lab = <String, int>{}, labH = <String, int>{};
    final fac = <String, List<String>>{};
    for (final bl in perDay.values.expand((e) => e)) {
      for (final i in bl.items) {
        for (final f in i.faculty.split(', ')) {
          if (f.isNotEmpty && !(fac[i.subject] ??= []).contains(f)) fac[i.subject]!.add(f);
        }
        if (i.batch.isNotEmpty) {
          lab[i.subject] = (lab[i.subject] ?? 0) + 1;
          labH[i.subject] = (labH[i.subject] ?? 0) + bl.span;
        } else {
          lec[i.subject] = (lec[i.subject] ?? 0) + bl.span;
        }
      }
    }
    final sAb = uniqueShorts(sorted, shortSubject);
    final fAb = uniqueShorts(fac.values.expand((e) => e), shortPerson);
    String shortFac(String v) => v.split(', ').where((f) => f.isNotEmpty).map((f) => fAb[f] ?? shortPerson(f)).join(', ');

    final roomCount = <String, int>{};
    for (final bl in perDay.values.expand((e) => e)) {
      if (!bl.isLab && bl.items.length == 1 && bl.items.first.room.isNotEmpty) {
        roomCount[bl.items.first.room] = (roomCount[bl.items.first.room] ?? 0) + 1;
      }
    }
    String room = '';
    int best = 0;
    roomCount.forEach((k, v) {
      if (v > best) {
        best = v;
        room = k;
      }
    });

    // rows shrink so heading + grid + key + signatures always fit the page (a long signature title never overflows)
    final legendRows = sorted.length > 8 ? (sorted.length + 1) ~/ 2 : sorted.length;
    final legendH = sorted.isEmpty ? 0.0 : 16.0 + (legendRows + 1) * 11.0;
    final sigH = signatures.isEmpty ? 0.0 : 46.0;
    final rowH = ((_h - 2 * _m - 118.0 - legendH - sigH - 8.0) / (days.isEmpty ? 1 : days.length)).clamp(24.0, 52.0).toDouble();
    Widget txt(String s, double size, {bool bold = false, Color? c, TextAlign a = TextAlign.center}) => Text(
          s,
          textAlign: a,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: size, fontWeight: bold ? FontWeight.bold : FontWeight.normal, color: c ?? const Color(0xFF0F172A), height: 1.15),
        );

    Widget blockWidget(_Block b) {
      final w = List.generate(b.span, (k) => cols[b.col + k].isBreak ? _brkW : slotW).fold<double>(0, (a, e) => a + e);
      return SizedBox(
        width: w,
        height: rowH,
        child: Column(
          children: [
            for (final it in b.items)
              Expanded(
                child: Container(
                  width: double.infinity,
                  margin: const EdgeInsets.all(0.4),
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  decoration: BoxDecoration(
                    color: Color(color[it.subject]![0]),
                    border: Border.all(color: const Color(0xFF64748B), width: 0.5),
                  ),
                  child: Center(
                    child: b.items.length == 1
                        ? Column(mainAxisSize: MainAxisSize.min, children: [
                            txt(sAb[it.subject] ?? it.subject, 7.2, bold: true, c: Color(color[it.subject]![1])),
                            if (it.faculty.isNotEmpty) txt(shortFac(it.faculty), 6.4, c: Color(color[it.subject]![1])),
                            txt([it.batch, it.room].where((e) => e.isNotEmpty).join(' · '), 6.4, c: Color(color[it.subject]![1])),
                          ])
                        : txt('${sAb[it.subject] ?? it.subject}\n${[shortFac(it.faculty), it.batch, it.room].where((e) => e.isNotEmpty).join(' · ')}', 5.2,
                            c: Color(color[it.subject]![1])),
                  ),
                ),
              ),
          ],
        ),
      );
    }

    Widget dayRow(String d) {
      final blocks = perDay[d]!;
      final children = <Widget>[];
      int c = 0;
      while (c < cols.length) {
        final b = blocks.where((x) => x.col == c).toList();
        if (b.isNotEmpty) {
          children.add(blockWidget(b.first));
          c += b.first.span;
          continue;
        }
        children.add(Container(
          width: cols[c].isBreak ? _brkW : slotW,
          height: rowH,
          decoration: BoxDecoration(
            color: cols[c].isBreak ? const Color(0xFFE2E8F0) : Colors.white,
            border: Border.all(color: const Color(0xFFCBD5E1), width: 0.5),
          ),
        ));
        c++;
      }
      return Row(children: [
        Container(
          width: _dayW,
          height: rowH,
          alignment: Alignment.center,
          color: const Color(0xFFF1F5F9),
          child: txt(d.length > 4 ? d.substring(0, 3).toUpperCase() : d, 9, bold: true),
        ),
        ...children,
      ]);
    }

    return Container(
      width: _w,
      height: _h,
      color: Colors.white,
      padding: const EdgeInsets.all(_m),
      child: ClipRect(
       child: Stack(children: [
        // permanent ENOSIS mark, top-left of every page (also printed in the PDF)
        Positioned(left: 0, top: 0, child: Image.asset('assets/branding/enosis_logo.png', height: 44, fit: BoxFit.contain)),
        Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if ((header['institute'] ?? '').isNotEmpty) SizedBox(width: double.infinity, child: txt(header['institute']!, 15, bold: true)),
          if ((header['institute_sub'] ?? '').isNotEmpty) SizedBox(width: double.infinity, child: txt(header['institute_sub']!, 9.5)),
          if ((header['department'] ?? '').isNotEmpty)
            SizedBox(width: double.infinity, child: txt('Department of ${header['department']}', 11, bold: true)),
          SizedBox(
            width: double.infinity,
            child: txt(
              (header['title'] ?? '').isNotEmpty
                  ? header['title']!
                  : 'Time Table A.Y. ${header['academic_year'] ?? ''} (${header['semester'] ?? ''})',
              10.5,
              bold: true,
            ),
          ),
          const SizedBox(height: 4),
          Row(children: [
            Expanded(child: txt(viewLine, 10, bold: true, a: TextAlign.left)),
            txt([if (showRoom && room.isNotEmpty) 'Classroom: $room', if (classTeacher.isNotEmpty) 'Class Teacher: $classTeacher'].join('     '), 9.5),
          ]),
          const SizedBox(height: 4),
          Container(
            height: 28,
            color: const Color(0xFF0B2A5B),
            child: Row(children: [
              SizedBox(width: _dayW, child: txt('Day / Time', 8, bold: true, c: Colors.white)),
              for (final s in cols)
                SizedBox(
                  width: s.isBreak ? _brkW : slotW,
                  child: s.isBreak
                      ? const SizedBox()
                      : Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                          txt(s.startTime.replaceAll(' AM', '').replaceAll(' PM', ''), 8, bold: true, c: Colors.white),
                          txt('to ${s.endTime}', 7, c: Colors.white),
                        ]),
                ),
            ]),
          ),
          for (final d in days) dayRow(d),
          const SizedBox(height: 6),
          txt('Key (row colour = subject colour in the timetable; stacked parts = parallel batches / electives)', 8.5, bold: true, a: TextAlign.left),
          const SizedBox(height: 2),
          Builder(builder: (_) {
            final cols = sorted.length > 8 ? 2 : 1;
            final per = (sorted.length + cols - 1) ~/ cols;
            Widget cell(String t, double fs, {bool bold = false, Color? bg, Color? fg}) => Container(
                  color: bg,
                  padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                  child: Text(t, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: fs, fontWeight: bold ? FontWeight.bold : FontWeight.normal, color: fg ?? const Color(0xFF0F172A))),
                );
            Widget table(List<String> rows) {
              return Table(
                columnWidths: const {0: FlexColumnWidth(15), 1: FlexColumnWidth(38), 2: FlexColumnWidth(47)},
                border: TableBorder.all(color: const Color(0xFF94A3B8), width: 0.4),
                children: [
                  TableRow(children: [
                    for (final h in ['Short form', 'Subject', 'Faculty'])
                      cell(h, 6.5, bold: true, bg: const Color(0xFF0B2A5B), fg: Colors.white),
                  ]),
                  for (final s in rows)
                    TableRow(decoration: BoxDecoration(color: Color(color[s]![0])), children: [
                      cell(sAb[s] ?? s, 6.5, bold: true),
                      cell(s, 6.5),
                      cell((fac[s] ?? []).map((f) => '${fAb[f]} - $f').join('; '), 6.5),
                    ]),
                ],
              );
            }
            return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              for (int p = 0; p < cols; p++) ...[
                if (p > 0) const SizedBox(width: 10),
                Expanded(child: table(sorted.skip(p * per).take(per).toList())),
              ],
            ]);
          }),
          const Spacer(),
          if (signatures.isNotEmpty)
            SizedBox(height: sigH, child: ClipRect(child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              for (final s in signatures)
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Column(children: [
                      const Divider(height: 1, color: Color(0xFF334155)),
                      const SizedBox(height: 3),
                      txt(s[0], 9, bold: true),
                      if (s[1].isNotEmpty) txt(s[1], 8.5),
                    ]),
                  ),
                ),
            ]))),
        ],
      ),
       ]),
     ),
    );
  }
}
