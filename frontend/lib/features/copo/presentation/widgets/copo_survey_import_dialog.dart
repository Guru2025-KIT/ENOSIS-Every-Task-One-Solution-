import 'package:flutter/material.dart';

import '../../../../core/theme/app_colors.dart';

/// Counts chosen for one CO in the preview.
class SurveyCounts {
  final int stronglyAgree;
  final int agree;
  final int neutral;
  const SurveyCounts(this.stronglyAgree, this.agree, this.neutral);
}

/// Preview of a Google Forms import. The faculty checks the questions, the CO chosen for each of them
/// and the counted answers, and only then presses Import. Returns coId -> counts, or null if cancelled.
class CopoSurveyImportDialog extends StatefulWidget {
  final Map<String, dynamic> result;
  final List<String> coIds;
  final int studentCount;

  const CopoSurveyImportDialog({
    super.key,
    required this.result,
    required this.coIds,
    required this.studentCount,
  });

  static Future<Map<String, SurveyCounts>?> show(BuildContext context,
      {required Map<String, dynamic> result, required List<String> coIds, required int studentCount}) {
    return showDialog<Map<String, SurveyCounts>>(
      context: context,
      builder: (_) => CopoSurveyImportDialog(result: result, coIds: coIds, studentCount: studentCount),
    );
  }

  @override
  State<CopoSurveyImportDialog> createState() => _CopoSurveyImportDialogState();
}

class _Q {
  final String title;
  String co;
  final int sa, a, n, dis, sdis, invalid, blank;
  _Q(this.title, this.co, this.sa, this.a, this.n, this.dis, this.sdis, this.invalid, this.blank);
}

class _CopoSurveyImportDialogState extends State<CopoSurveyImportDialog> {
  late final List<_Q> _qs;

  @override
  void initState() {
    super.initState();
    int i(dynamic v) => v is num ? v.toInt() : 0;
    final raw = (widget.result['questions'] is List) ? widget.result['questions'] as List : const [];
    _qs = [
      for (final m in raw.whereType<Map>())
        _Q('${m['title'] ?? ''}', widget.coIds.contains('${m['co'] ?? ''}') ? '${m['co']}' : '', i(m['strongly_agree']),
            i(m['agree']), i(m['neutral']), i(m['disagree']), i(m['strongly_disagree']), i(m['invalid']), i(m['blank'])),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final warnings = (widget.result['warnings'] is List) ? [for (final w in widget.result['warnings']) '$w'] : <String>[];
    final problem = _problem(_qs, widget.studentCount);
    return AlertDialog(
      title: const Text('Check the survey answers before importing'),
      content: SizedBox(
        width: 940,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Sheet "${widget.result['sheet']}" · ${widget.result['rows_read']} response rows read. '
                  'Only Strongly Agree, Agree and Neutral are imported. Empty cells, other answers and unrelated '
                  'columns are ignored.',
                  style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary)),
              if (warnings.isNotEmpty)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(top: 10),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                      color: const Color(0xFFFFF7ED),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFFDBA74))),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [for (final w in warnings) Text('• $w', style: const TextStyle(fontSize: 12))],
                  ),
                ),
              const SizedBox(height: 12),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: DataTable(
                  columnSpacing: 16,
                  headingRowColor: WidgetStateProperty.all(AppColors.primarySoft),
                  dataRowMinHeight: 44,
                  dataRowMaxHeight: 64,
                  columns: const [
                    DataColumn(label: Text('Question in the file')),
                    DataColumn(label: Text('CO')),
                    DataColumn(label: Text('Strongly\nAgree (3)'), numeric: true),
                    DataColumn(label: Text('Agree\n(2)'), numeric: true),
                    DataColumn(label: Text('Neutral\n(1)'), numeric: true),
                    DataColumn(label: Text('Not\nimported*'), numeric: true),
                    DataColumn(label: Text('Total\nimported'), numeric: true),
                  ],
                  rows: [
                    for (int k = 0; k < _qs.length; k++)
                      DataRow(cells: [
                        DataCell(ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 300),
                            child: Text(_qs[k].title, maxLines: 3, overflow: TextOverflow.ellipsis))),
                        DataCell(DropdownButton<String>(
                          key: Key('survey_co_$k'),
                          value: _qs[k].co.isEmpty ? '' : _qs[k].co,
                          isDense: true,
                          underline: const SizedBox(),
                          items: [
                            const DropdownMenuItem(value: '', child: Text('Skip')),
                            for (final c in widget.coIds) DropdownMenuItem(value: c, child: Text(c)),
                          ],
                          onChanged: (v) => setState(() => _qs[k].co = v ?? ''),
                        )),
                        DataCell(Text('${_qs[k].sa}')),
                        DataCell(Text('${_qs[k].a}')),
                        DataCell(Text('${_qs[k].n}')),
                        DataCell(Text('${_qs[k].dis + _qs[k].sdis + _qs[k].invalid}')),
                        DataCell(Text('${_qs[k].sa + _qs[k].a + _qs[k].n}',
                            style: const TextStyle(fontWeight: FontWeight.bold))),
                      ]),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              const Text('* Disagree, Strongly Disagree and answers that are not one of the options. '
                  'Blank cells are not counted at all.',
                  style: TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
              if (problem != null)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(problem, style: const TextStyle(color: AppColors.error, fontSize: 12.5)),
                ),
              const SizedBox(height: 6),
              const Text('Importing replaces the numbers of the chosen COs. You can still edit every number by hand afterwards.',
                  style: TextStyle(fontSize: 12)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          key: const Key('survey_import_apply'),
          onPressed: problem != null
              ? null
              : () => Navigator.pop(context, {
                    for (final q in _qs)
                      if (q.co.isNotEmpty) q.co: SurveyCounts(q.sa, q.a, q.n),
                  }),
          child: const Text('Import these counts'),
        ),
      ],
    );
  }
}

/// Why the current choice cannot be imported (null when it can).
String? _problem(List<_Q> qs, int students) {
  final used = <String>{};
  int chosen = 0;
  for (final q in qs) {
    if (q.co.isEmpty) continue;
    chosen++;
    if (!used.add(q.co)) return 'Two questions are set to ${q.co}. Only one question can be used for each CO.';
    if (students > 0 && q.sa + q.a + q.n > students) {
      return '${q.co}: ${q.sa + q.a + q.n} answers counted but there are only $students students. '
          'Check the file or the roll call.';
    }
  }
  if (chosen == 0) return 'Choose a CO for at least one question.';
  return null;
}
