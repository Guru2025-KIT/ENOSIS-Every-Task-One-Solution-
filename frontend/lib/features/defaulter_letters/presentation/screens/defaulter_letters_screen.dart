import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../data/defaulter_repository.dart';
import '../widgets/letter_paper.dart';
import 'template_designer_screen.dart';

/// Defaulter Letters Generator: template -> Excel -> check the mapping and the students -> preview ->
/// one consolidated Word file and one consolidated PDF (blank template first, then every letter).
class DefaulterLettersScreen extends StatefulWidget {
  const DefaulterLettersScreen({super.key});

  @override
  State<DefaulterLettersScreen> createState() => _DefaulterLettersScreenState();
}

class _DefaulterLettersScreenState extends State<DefaulterLettersScreen> {
  static const List<String> _fieldOrder = [
    'student_name', 'parent_name', 'address', 'mobile', 'attendance'
  ];

  Map<String, dynamic>? _template;
  String? _templateError;

  List<int>? _sheetBytes;
  String? _sheetName;
  Map<String, dynamic>? _parsed;
  Map<String, String?> _mapping = {};
  final TextEditingController _minCtrl = TextEditingController(text: '75');
  bool _includeAll = false;
  bool _tidy = true;
  List<Map<String, dynamic>> _rows = [];

  int _selected = -1;
  bool _showBlank = true;
  Map<String, dynamic>? _letter;

  bool _busy = false;
  String? _busyLabel;

  /// Letter details the Excel does not hold (academic year, branch, class, period ...), keyed by the
  /// blank's text in the template, e.g. "[शाखा]".
  final Map<String, TextEditingController> _extraCtl = {};
  Timer? _extraDebounce;
  int _stepNo = 0;
  String _next() => '${++_stepNo}';

  @override
  void initState() {
    super.initState();
    _loadTemplate();
  }

  @override
  void dispose() {
    _minCtrl.dispose();
    _extraDebounce?.cancel();
    for (final c in _extraCtl.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _toast(String msg, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: error ? AppColors.error : AppColors.primary,
      behavior: SnackBarBehavior.floating,
    ));
  }

  Future<T?> _run<T>(String label, Future<T> Function() job) async {
    setState(() {
      _busy = true;
      _busyLabel = label;
    });
    try {
      return await job();
    } on DefaulterApiException catch (e) {
      _toast(e.message, error: true);
      return null;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ─── letter details (the blanks the Excel does not have) ─────────────────

  List<Map<String, dynamic>> get _extraFields => (_template?['extra_fields'] is List)
      ? (_template!['extra_fields'] as List).map((e) => Map<String, dynamic>.from(e as Map)).toList()
      : <Map<String, dynamic>>[];

  Map<String, String> get _extras => {
        for (final e in _extraCtl.entries)
          if (e.value.text.trim().isNotEmpty) e.key: e.value.text.trim()
      };

  List<String> get _missingExtras => [
        for (final f in _extraFields)
          if ((_extraCtl[f['key']]?.text.trim() ?? '').isEmpty) f['label'].toString()
      ];

  /// Keeps what was typed when the template changes; adds boxes for new blanks, removes old ones.
  void _syncExtraControllers() {
    final keys = _extraFields.map((f) => f['key'].toString()).toSet();
    for (final k in _extraCtl.keys.where((k) => !keys.contains(k)).toList()) {
      _extraCtl.remove(k)?.dispose();
    }
    for (final k in keys) {
      _extraCtl.putIfAbsent(k, () => TextEditingController());
    }
  }

  void _extraChanged() {
    setState(() {});
    _extraDebounce?.cancel();
    _extraDebounce = Timer(const Duration(milliseconds: 500), _loadSelectedPreview);
  }

  // ─── template ────────────────────────────────────────────────────────────

  Future<void> _loadTemplate() async {
    try {
      final t = await DefaulterRepository.getTemplate();
      if (mounted) {
        setState(() {
          _template = t;
          _templateError = null;
          _syncExtraControllers();
        });
      }
    } on DefaulterApiException catch (e) {
      if (mounted) setState(() => _templateError = e.message);
    }
  }

  Future<void> _openDesigner() async {
    final t = _template;
    if (t == null) return;
    final design = Map<String, dynamic>.from((t['design'] ?? t['default_design']) as Map);
    final defaults = Map<String, dynamic>.from(t['default_design'] as Map);
    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => TemplateDesignerScreen(design: design, defaults: defaults)),
    );
    if (saved == true) {
      await _loadTemplate();
      _toast('Template saved.');
      _afterTemplateChanged();
    }
  }

  Future<void> _uploadTemplate() async {
    final file = await FilePicker.pickFile(type: FileType.custom, allowedExtensions: ['docx']);
    if (file == null) return;
    final bytes = await file.readAsBytes();
    final t = await _run('Reading the Word template…',
        () => DefaulterRepository.uploadTemplate(bytes, file.name));
    if (t != null) {
      setState(() {
        _template = t;
        _templateError = null;
        _syncExtraControllers();
      });
      _toast('Template "${file.name}" uploaded.');
      _afterTemplateChanged();
    }
  }

  Future<void> _downloadTemplate() async {
    final bytes = await _run('Preparing the template…', DefaulterRepository.downloadTemplate);
    if (bytes == null) return;
    final ok = DefaulterRepository.saveFile('defaulter_letter_template.docx', bytes,
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document');
    _toast(ok ? 'Template downloaded.' : 'Downloads work in the web app.', error: !ok);
  }

  Future<void> _resetTemplate() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Use the starter template?'),
        content: const Text('Your saved template will be removed and the starter letter is used again.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Use starter')),
        ],
      ),
    );
    if (ok != true) return;
    final t = await _run('Resetting…', DefaulterRepository.resetTemplate);
    if (t != null) {
      setState(() {
        _template = t;
        _syncExtraControllers();
      });
      _afterTemplateChanged();
    }
  }

  void _afterTemplateChanged() {
    _letter = null;
    _loadSelectedPreview();
  }

  // ─── Excel ───────────────────────────────────────────────────────────────

  Future<void> _pickSheet() async {
    final file = await FilePicker.pickFile(
        type: FileType.custom, allowedExtensions: ['xlsx', 'xls', 'csv']);
    if (file == null) return;
    final bytes = await file.readAsBytes();
    _sheetBytes = bytes;
    _sheetName = file.name;
    _mapping = {};
    await _parse(useMapping: false);
  }

  double get _minValue => double.tryParse(_minCtrl.text.trim()) ?? 75;

  Future<void> _parse({required bool useMapping}) async {
    final bytes = _sheetBytes;
    if (bytes == null) return;
    final min = _minValue;
    if (min <= 0 || min > 100) {
      _toast('Minimum attendance must be between 1 and 100.', error: true);
      return;
    }
    final res = await _run(
        'Reading the Excel…',
        () => DefaulterRepository.parseSheet(bytes, _sheetName ?? 'sheet.xlsx',
            mapping: useMapping ? _mapping : null,
            minAttendance: min,
            includeAll: _includeAll,
            tidyAddress: _tidy));
    if (res == null) return;
    final mapping = <String, String?>{};
    final raw = res['mapping'];
    if (raw is Map) {
      raw.forEach((k, v) => mapping[k.toString()] = v?.toString());
    }
    setState(() {
      _parsed = res;
      _mapping = mapping;
      _rows = (res['rows'] is List)
          ? (res['rows'] as List).map((e) => Map<String, dynamic>.from(e as Map)).toList()
          : <Map<String, dynamic>>[];
      _selected = -1;
      _letter = null;
      _showBlank = true;
    });
    final first = _rows.indexWhere((r) => r['included'] == true);
    if (first >= 0) await _select(first);  // show a real letter straight away
    final problems = (res['problems'] is List) ? (res['problems'] as List) : const [];
    if (problems.isNotEmpty) _toast(problems.first.toString(), error: true);
  }

  // ─── students ────────────────────────────────────────────────────────────

  int get _includedCount => _rows.where((r) => r['included'] == true).length;

  String _pct(dynamic v) => v is num ? v.toStringAsFixed(2) : '–';

  Future<void> _select(int i) async {
    setState(() {
      _selected = i;
      _showBlank = false;
    });
    await _loadSelectedPreview();
  }

  Future<void> _loadSelectedPreview() async {
    if (_selected < 0 || _selected >= _rows.length) return;
    final row = _rows[_selected];
    try {
      final l = await DefaulterRepository.preview(row, extras: _extras);
      if (mounted) setState(() => _letter = l);
    } on DefaulterApiException catch (e) {
      _toast(e.message, error: true);
    }
  }

  Future<void> _editRow(int i) async {
    final r = _rows[i];
    final ctl = {
      'student_name': TextEditingController(text: (r['student_name'] ?? '').toString()),
      'parent_name': TextEditingController(text: (r['parent_name'] ?? '').toString()),
      'address': TextEditingController(text: (r['address'] ?? '').toString()),
      'mobile': TextEditingController(text: (r['mobile'] ?? '').toString()),
      'attendance': TextEditingController(text: r['attendance'] is num ? _pct(r['attendance']) : ''),
    };
    final labels = {
      'student_name': 'Student name',
      'parent_name': 'Parent name',
      'address': 'Address',
      'mobile': 'Mobile number',
      'attendance': 'Attendance %',
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Edit this letter'),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              for (final k in _fieldOrder)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: TextField(
                    controller: ctl[k],
                    maxLines: k == 'address' ? 3 : 1,
                    keyboardType: k == 'attendance'
                        ? const TextInputType.numberWithOptions(decimal: true)
                        : TextInputType.text,
                    inputFormatters:
                        k == 'attendance' ? [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))] : null,
                    decoration: InputDecoration(
                        labelText: labels[k], isDense: true, border: const OutlineInputBorder()),
                  ),
                ),
            ]),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
        ],
      ),
    );
    if (ok == true) {
      final att = double.tryParse(ctl['attendance']!.text.trim());
      setState(() {
        r['student_name'] = ctl['student_name']!.text.trim();
        r['parent_name'] = ctl['parent_name']!.text.trim();
        r['address'] = ctl['address']!.text.trim();
        r['mobile'] = ctl['mobile']!.text.trim();
        r['attendance'] = att;
        r['warnings'] = _warningsFor(r);
      });
      if (_selected == i) await _loadSelectedPreview();
    }
    for (final c in ctl.values) {
      c.dispose();
    }
  }

  List<String> _warningsFor(Map<String, dynamic> r) {
    final w = <String>[];
    final a = r['attendance'];
    if (a is! num) {
      w.add('Attendance is missing or not a number');
    } else if (a < 0 || a > 100) {
      w.add('Attendance is outside 0-100');
    }
    if ((r['parent_name'] ?? '').toString().isEmpty) w.add('Parent name is missing');
    if ((r['address'] ?? '').toString().isEmpty) w.add('Address is missing');
    final m = (r['mobile'] ?? '').toString();
    if (m.isEmpty) {
      w.add('Mobile number is missing');
    } else if (m.replaceAll(RegExp(r'\D'), '').length < 10) {
      w.add('Mobile number looks too short');
    }
    return w;
  }

  void _setAll(bool v) => setState(() {
        for (final r in _rows) {
          r['included'] = v;
        }
      });

  // ─── export ──────────────────────────────────────────────────────────────

  Future<void> _export(String format) async {
    final chosen = _rows.where((r) => r['included'] == true).toList();
    if (chosen.isEmpty) {
      _toast('Tick at least one student first.', error: true);
      return;
    }
    final missingAtt = chosen.where((r) => r['attendance'] is! num).toList();
    if (missingAtt.isNotEmpty) {
      _toast('${missingAtt.first['student_name']} has no attendance percentage. Edit the row first.', error: true);
      return;
    }
    final missing = _missingExtras;
    if (missing.isNotEmpty) {
      _toast('Fill in the letter details first: ${missing.join(', ')}.', error: true);
      return;
    }
    final label = format == 'pdf' ? 'PDF' : 'Word';
    final bytes = await _run('Creating the $label file for ${chosen.length} students…',
        () => DefaulterRepository.export(format, chosen, extras: _extras));
    if (bytes == null) return;
    final name = 'defaulter_letters.$format';
    final ok = DefaulterRepository.saveFile(
        name,
        bytes,
        format == 'pdf'
            ? 'application/pdf'
            : 'application/vnd.openxmlformats-officedocument.wordprocessingml.document');
    _toast(
        ok
            ? '$name downloaded (1 blank template page + ${chosen.length} letters).'
            : 'The file was created, but saving works in the web app. Open ENOSIS in the browser to download it.',
        error: !ok);
  }

  // ─── UI pieces ───────────────────────────────────────────────────────────

  Widget _card(String number, String title, String? note, Widget child) {
    return Card(
      margin: const EdgeInsets.only(bottom: 14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('$number. $title', style: AppTypography.h3.copyWith(fontWeight: FontWeight.bold)),
          if (note != null) ...[
            const SizedBox(height: 4),
            Text(note, style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary)),
          ],
          const SizedBox(height: 12),
          child,
        ]),
      ),
    );
  }

  Widget _fieldChip(String label, int count) {
    final found = count > 0;
    return Chip(
      avatar: Icon(found ? Icons.check_circle : Icons.remove_circle_outline,
          size: 16, color: found ? AppColors.success : AppColors.textTertiary),
      label: Text(label, style: const TextStyle(fontSize: 12)),
      backgroundColor: found ? AppColors.successLight : AppColors.surfaceVariant,
      visualDensity: VisualDensity.compact,
    );
  }

  Widget _templateCard() {
    final t = _template;
    if (_templateError != null) {
      return _card(_next(), 'Letter template', null,
          Text(_templateError!, style: const TextStyle(color: AppColors.error)));
    }
    if (t == null) {
      return _card(_next(), 'Letter template', null, const LinearProgressIndicator());
    }
    final source = (t['source'] ?? 'default').toString();
    final fields = (t['fields'] is Map) ? Map<String, dynamic>.from(t['fields'] as Map) : <String, dynamic>{};
    final warnings = (t['warnings'] is List) ? (t['warnings'] as List) : const [];
    String sourceText;
    switch (source) {
      case 'upload':
        sourceText = 'Your Word file: ${t['filename'] ?? 'template.docx'}';
        break;
      case 'designer':
        sourceText = 'Made in the designer';
        break;
      default:
        sourceText = 'Starter template (not customised yet)';
    }
    int n(String k) => (fields[k] is num) ? (fields[k] as num).toInt() : 0;
    return _card(
      _next(),
      'Choose your letter',
      'Start with the ready-made letter, edit it in the designer, or upload your own Word (.docx) letter. '
          'Student name, parent name, address, mobile and attendance are filled in for every student automatically; '
          'the rest of the letter stays as you wrote it. Every letter is fitted on one page.',
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(sourceText, style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 4, children: [
          _fieldChip('Student name', n('student_name')),
          _fieldChip('Parent name', n('parent_name')),
          _fieldChip('Address', n('address')),
          _fieldChip('Mobile', n('mobile')),
          _fieldChip('Attendance %', n('attendance')),
        ]),
        for (final w in warnings)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Icon(Icons.warning_amber_rounded, size: 16, color: AppColors.warning),
              const SizedBox(width: 6),
              Expanded(child: Text(w.toString(), style: const TextStyle(fontSize: 12.5))),
            ]),
          ),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          ElevatedButton.icon(
            onPressed: _busy ? null : _openDesigner,
            icon: const Icon(Icons.edit_note, size: 18),
            label: const Text('Design template'),
            style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.primary, foregroundColor: Colors.white),
          ),
          OutlinedButton.icon(
            onPressed: _busy ? null : _uploadTemplate,
            icon: const Icon(Icons.upload_file, size: 18),
            label: const Text('Upload Word template'),
          ),
          OutlinedButton.icon(
            onPressed: _busy ? null : _downloadTemplate,
            icon: const Icon(Icons.download_outlined, size: 18),
            label: const Text('Download template (.docx)'),
          ),
          if (source != 'default')
            TextButton(onPressed: _busy ? null : _resetTemplate, child: const Text('Use starter')),
        ]),
      ]),
    );
  }

  List<DropdownMenuItem<String?>> _mapItems(String field) {
    final headers = (_parsed?['headers'] is List)
        ? (_parsed!['headers'] as List).map((e) => e.toString()).where((e) => e.isNotEmpty).toList()
        : <String>[];
    final composed = (_parsed?['composed'] is Map)
        ? Map<String, dynamic>.from(_parsed!['composed'] as Map)
        : <String, dynamic>{};
    return [
      const DropdownMenuItem<String?>(value: null, child: Text('(not used)')),
      if (field == 'student_name' || field == 'parent_name')
        for (final e in composed.entries)
          DropdownMenuItem<String?>(value: e.key, child: Text(e.value.toString())),
      for (final h in headers) DropdownMenuItem<String?>(value: h, child: Text(h)),
    ];
  }

  Widget _mappingBlock() {
    final titles = (_parsed?['field_titles'] is Map)
        ? Map<String, dynamic>.from(_parsed!['field_titles'] as Map)
        : <String, dynamic>{};
    return Wrap(spacing: 12, runSpacing: 12, children: [
      for (final f in _fieldOrder)
        SizedBox(
          width: 250,
          child: Builder(builder: (_) {
            final items = _mapItems(f);
            final value = _mapping[f];
            final safe = items.any((i) => i.value == value) ? value : null;
            return DropdownButtonFormField<String?>(
              value: safe,
              isExpanded: true,
              decoration: InputDecoration(
                  labelText: (titles[f] ?? f).toString(),
                  isDense: true,
                  border: const OutlineInputBorder()),
              items: items,
              onChanged: _busy
                  ? null
                  : (v) {
                      setState(() => _mapping[f] = v);
                      _parse(useMapping: true);
                    },
            );
          }),
        ),
    ]);
  }

  Widget _sheetCard() {
    final parsed = _parsed;
    final problems = (parsed?['problems'] is List) ? (parsed!['problems'] as List) : const [];
    final warnings = (parsed?['warnings'] is List) ? (parsed!['warnings'] as List) : const [];
    return _card(
      _next(),
      'Upload the student Excel',
      'Choose the attendance sheet (.xls, .xlsx or .csv). Columns are matched automatically '
          '(student name = first + middle + last, parent = middle + last). If a box below looks wrong, pick the right column.',
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 10, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
          ElevatedButton.icon(
            onPressed: _busy ? null : _pickSheet,
            icon: const Icon(Icons.upload_file, size: 18),
            label: Text(_sheetName == null ? 'Choose Excel file' : 'Choose another file'),
            style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.secondary, foregroundColor: Colors.white),
          ),
          if (_sheetName != null)
            Text(_sheetName!, style: const TextStyle(fontWeight: FontWeight.w600)),
        ]),
        if (parsed != null) ...[
          const SizedBox(height: 14),
          _mappingBlock(),
          const SizedBox(height: 14),
          Wrap(spacing: 14, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
            SizedBox(
              width: 200,
              child: TextField(
                controller: _minCtrl,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
                decoration: const InputDecoration(
                    labelText: 'Defaulter if attendance below',
                    suffixText: '%',
                    isDense: true,
                    border: OutlineInputBorder()),
                onSubmitted: (_) => _parse(useMapping: true),
              ),
            ),
            FilterChip(
              label: const Text('Include all students'),
              selected: _includeAll,
              onSelected: _busy
                  ? null
                  : (v) {
                      setState(() => _includeAll = v);
                      _parse(useMapping: true);
                    },
            ),
            FilterChip(
              label: const Text('Tidy addresses'),
              selected: _tidy,
              onSelected: _busy
                  ? null
                  : (v) {
                      setState(() => _tidy = v);
                      _parse(useMapping: true);
                    },
            ),
            OutlinedButton(
                onPressed: _busy ? null : () => _parse(useMapping: true), child: const Text('Apply')),
          ]),
          for (final p in problems)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(p.toString(),
                  style: const TextStyle(color: AppColors.error, fontWeight: FontWeight.w600)),
            ),
          for (final w in warnings)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(w.toString(), style: const TextStyle(color: AppColors.warning)),
            ),
        ],
      ]),
    );
  }

  Widget _studentsCard() {
    if (_rows.isEmpty) return const SizedBox.shrink();
    return _card(
      _next(),
      'Check the students (${_includedCount} of ${_rows.length} selected)',
      'Tick the students who get a letter. Tap a name to preview their letter; use the pencil to correct a detail. Rows with a warning need a look.',
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 8, children: [
          TextButton(onPressed: () => _setAll(true), child: const Text('Select all')),
          TextButton(onPressed: () => _setAll(false), child: const Text('Select none')),
        ]),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 380),
          child: ListView.separated(
            shrinkWrap: true,
            itemCount: _rows.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (_, i) {
              final r = _rows[i];
              final warns = (r['warnings'] is List) ? (r['warnings'] as List) : const [];
              return ListTile(
                dense: true,
                selected: i == _selected && !_showBlank,
                selectedTileColor: AppColors.primarySoft,
                leading: Checkbox(
                  value: r['included'] == true,
                  onChanged: (v) => setState(() => r['included'] = v == true),
                ),
                title: Text((r['student_name'] ?? '').toString(),
                    style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text(
                  '${_pct(r['attendance'])}%  ·  ${(r['parent_name'] ?? '').toString().isEmpty ? 'no parent name' : r['parent_name']}'
                  '${warns.isEmpty ? '' : '\n⚠ ${warns.join(' · ')}'}',
                  style: TextStyle(
                      fontSize: 12, color: warns.isEmpty ? AppColors.textSecondary : AppColors.warning),
                ),
                isThreeLine: warns.isNotEmpty,
                trailing: IconButton(
                  icon: const Icon(Icons.edit_outlined, size: 18),
                  tooltip: 'Edit',
                  onPressed: () => _editRow(i),
                ),
                onTap: () => _select(i),
              );
            },
          ),
        ),
      ]),
    );
  }

  Widget _detailsCard() {
    final fields = _extraFields;
    if (fields.isEmpty) return const SizedBox.shrink();
    final missing = _missingExtras;
    return _card(
      _next(),
      'Letter details',
      'These details are written in your letter but are not in the Excel. Enter them once; they are used in every letter '
          'and the download stays locked until all are filled, so no letter goes out with an empty blank.',
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 12, runSpacing: 12, children: [
          for (final f in fields)
            SizedBox(
              width: 270,
              child: TextField(
                controller: _extraCtl[f['key']],
                onChanged: (_) => _extraChanged(),
                decoration: InputDecoration(
                  labelText: f['label'].toString(),
                  hintText: (f['hint'] ?? '').toString(),
                  isDense: true,
                  border: const OutlineInputBorder(),
                  suffixIcon: (_extraCtl[f['key']]?.text.trim().isNotEmpty ?? false)
                      ? const Icon(Icons.check_circle, size: 18, color: AppColors.success)
                      : null,
                ),
              ),
            ),
        ]),
        const SizedBox(height: 8),
        Text(
          missing.isEmpty ? 'All details filled.' : '${missing.length} still to fill: ${missing.join(', ')}',
          style: TextStyle(
              fontSize: 12.5, color: missing.isEmpty ? AppColors.success : AppColors.warning),
        ),
      ]),
    );
  }

  Widget _progressStrip() {
    final steps = <MapEntry<String, bool>>[
      MapEntry('Letter', _template != null),
      MapEntry('Excel', _rows.isNotEmpty),
      if (_extraFields.isNotEmpty) MapEntry('Details', _missingExtras.isEmpty),
      MapEntry('Students', _includedCount > 0),
      const MapEntry('Download', false),
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
        for (var i = 0; i < steps.length; i++) ...[
          Chip(
            avatar: steps[i].value
                ? const Icon(Icons.check_circle, size: 16, color: AppColors.success)
                : CircleAvatar(
                    radius: 8,
                    backgroundColor: AppColors.border,
                    child: Text('${i + 1}', style: const TextStyle(fontSize: 10, color: Colors.black87))),
            label: Text(steps[i].key, style: const TextStyle(fontSize: 12.5)),
            backgroundColor: steps[i].value ? AppColors.successLight : AppColors.surface,
            visualDensity: VisualDensity.compact,
          ),
          if (i < steps.length - 1)
            const Icon(Icons.chevron_right, size: 16, color: AppColors.textTertiary),
        ],
      ]),
    );
  }

  Widget _previewCard() {
    final blank = _template?['blank'];
    final Map<String, dynamic>? shown = _showBlank || _letter == null
        ? (blank is Map ? Map<String, dynamic>.from(blank) : null)
        : _letter;
    return _card(
      _next(),
      'Preview',
      'This is how the printed page looks. Page 1 of the downloaded files is the blank template; each student\'s letter follows on its own page.',
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 8, children: [
          ChoiceChip(
            label: const Text('Blank template (page 1)'),
            selected: _showBlank,
            onSelected: (_) => setState(() => _showBlank = true),
          ),
          ChoiceChip(
            label: Text(_selected >= 0 && _selected < _rows.length
                ? 'Letter: ${_rows[_selected]['student_name']}'
                : 'Pick a student above'),
            selected: !_showBlank,
            onSelected: (_selected >= 0)
                ? (_) {
                    setState(() => _showBlank = false);
                    if (_letter == null) _loadSelectedPreview();
                  }
                : null,
          ),
        ]),
        const SizedBox(height: 12),
        if (shown == null)
          const Text('Loading…')
        else
          Center(child: LetterPaper(letter: shown)),
      ]),
    );
  }

  Widget _exportCard() {
    final count = _includedCount;
    final blockers = <String>[
      if (_rows.isEmpty) 'Upload the student Excel.',
      if (_rows.isNotEmpty && count == 0) 'Tick at least one student.',
      if (_missingExtras.isNotEmpty) 'Fill in: ${_missingExtras.join(', ')}.',
    ];
    final ready = blockers.isEmpty;
    return _card(
      _next(),
      'Download',
      ready
          ? 'Ready: $count letter${count == 1 ? '' : 's'}${_extraFields.isEmpty ? '' : ' with your letter details'}. '
              'You get one Word file and one PDF with all letters together (page 1 = blank template, then one page per student).'
          : 'Complete the points below to enable the download.',
      Wrap(spacing: 10, runSpacing: 10, children: [
        ElevatedButton.icon(
          onPressed: (_busy || !ready) ? null : () => _export('pdf'),
          icon: const Icon(Icons.picture_as_pdf_outlined),
          label: Text('Download PDF · defaulter_letters.pdf'),
          style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.secondary,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14)),
        ),
        ElevatedButton.icon(
          onPressed: (_busy || !ready) ? null : () => _export('docx'),
          icon: const Icon(Icons.description_outlined),
          label: Text('Download Word · defaulter_letters.docx'),
          style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.primary,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14)),
        ),
        for (final b in blockers)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: SizedBox(
              width: double.infinity,
              child: Row(children: [
                const Icon(Icons.info_outline, size: 16, color: AppColors.warning),
                const SizedBox(width: 6),
                Expanded(child: Text(b, style: const TextStyle(color: AppColors.textSecondary))),
              ]),
            ),
          ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    _stepNo = 0;
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        primary: Scaffold.maybeOf(context) == null,
        backgroundColor: AppColors.primary,
        foregroundColor: Colors.white,
        title: const Text('Defaulter Letters'),
        bottom: _busy
            ? PreferredSize(
                preferredSize: const Size.fromHeight(3), child: const LinearProgressIndicator(minHeight: 3))
            : null,
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 900),
            child: ListView(
              padding: const EdgeInsets.all(18),
              children: [
                if (_busy && _busyLabel != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Text(_busyLabel!, style: const TextStyle(color: AppColors.textSecondary)),
                  ),
                _progressStrip(),
                _templateCard(),
                _sheetCard(),
                _detailsCard(),
                _studentsCard(),
                _previewCard(),
                _exportCard(),
                const SizedBox(height: 30),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
