import 'package:flutter/material.dart';

import '../../../../core/theme/app_colors.dart';
import '../../data/copo_repository.dart';

/// Stage 9 of the CO-PO workflow: "Action Plan".
///
/// Shows the reasons for non-attainment and the recommended action plan of every CO that is not
/// attained (written by the server from the marks data, with AI when it is switched on), lets the faculty
/// edit every part, and then offers the PDF and Excel downloads. Whatever is shown here, edited, is exactly
/// what goes into both reports.
class CopoActionPlanStage extends StatefulWidget {
  final CopoRepository repository;
  final CopoAttainmentReport report;
  final VoidCallback onChanged; // save + rebuild
  final VoidCallback onExportPdf;
  final VoidCallback onExportExcel;

  const CopoActionPlanStage({
    super.key,
    required this.repository,
    required this.report,
    required this.onChanged,
    required this.onExportPdf,
    required this.onExportExcel,
  });

  @override
  State<CopoActionPlanStage> createState() => _CopoActionPlanStageState();
}

class _CopoActionPlanStageState extends State<CopoActionPlanStage> {
  bool _busy = false;
  String? _error;
  int _epoch = 0; // bumps when texts are replaced from outside the text boxes

  CopoRepository get _repo => widget.repository;

  int get _notAttained => widget.report.coAttainments
      .where((c) => c.hasDirectData && c.finalAttainment < _repo.config.targetBenchmark)
      .length;

  @override
  void initState() {
    super.initState();
    // First visit with nothing (or an out-of-date plan): make it, so the faculty has something to review.
    if (_notAttained > 0 && (_repo.actionPlan == null || !_repo.actionPlanIsCurrent)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _generate();
      });
    }
  }

  Future<void> _generate() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final err = await _repo.generateActionPlan();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = err;
      _epoch++;
    });
    if (err == null) widget.onChanged();
  }

  Future<void> _regenerate() async {
    final plan = _repo.actionPlan;
    if (plan != null && plan['edited'] == true) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Replace your changes?'),
          content: const Text('Generating again writes a new plan and removes the changes you made to this one.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep my plan')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Generate again')),
          ],
        ),
      );
      if (ok != true) return;
    }
    await _generate();
  }

  // ── editing helpers ──────────────────────────────────────────────────────
  List<Map<String, dynamic>> get _items {
    final plan = _repo.actionPlan;
    if (plan == null) return [];
    final raw = plan['items'];
    if (raw is! List) return [];
    // make sure every element is a mutable Map<String, dynamic> stored back in the plan
    for (int i = 0; i < raw.length; i++) {
      if (raw[i] is! Map<String, dynamic>) raw[i] = Map<String, dynamic>.from(raw[i] as Map);
    }
    return raw.cast<Map<String, dynamic>>();
  }

  List<Map<String, dynamic>> _mapList(Map<String, dynamic> it, String key) {
    var v = it[key];
    if (v is! List) {
      v = <dynamic>[];
      it[key] = v;
    }
    final list = v as List;
    for (int i = 0; i < list.length; i++) {
      if (list[i] is! Map<String, dynamic>) list[i] = Map<String, dynamic>.from(list[i] as Map);
    }
    return list.cast<Map<String, dynamic>>();
  }

  List<dynamic> _strList(Map<String, dynamic> it, String key) {
    var v = it[key];
    if (v is! List) {
      v = <dynamic>[];
      it[key] = v;
    }
    return v as List<dynamic>;
  }

  void _edited() {
    _repo.actionPlan?['edited'] = true;
    _repo.actionPlan?['reviewed'] = false;
    widget.onChanged();
  }

  void _structural(VoidCallback change) {
    setState(() {
      change();
      _epoch++;
    });
    _edited();
  }

  Widget _field(String label, String initial, String keyId, ValueChanged<String> onChanged,
      {int lines = 2, double? width}) {
    final f = TextFormField(
      key: ValueKey('plan_${keyId}_$_epoch'),
      initialValue: initial,
      minLines: 1,
      maxLines: lines + 2,
      style: const TextStyle(fontSize: 12.5),
      decoration: InputDecoration(labelText: label, isDense: true, border: const OutlineInputBorder()),
      onChanged: (t) {
        onChanged(t);
        _edited();
      },
    );
    return width == null ? f : SizedBox(width: width, child: f);
  }

  Widget _section(String title, {Widget? trailing, required List<Widget> children}) => Padding(
        padding: const EdgeInsets.only(top: 14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5))),
            if (trailing != null) trailing,
          ]),
          const SizedBox(height: 8),
          ...children,
        ]),
      );

  Widget _box(Widget child, {VoidCallback? onRemove}) => Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: AppColors.border),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: child),
          if (onRemove != null)
            IconButton(
                tooltip: 'Remove', icon: const Icon(Icons.close, size: 18, color: AppColors.error), onPressed: onRemove),
        ]),
      );

  Widget _addButton(String label, VoidCallback onTap) => TextButton.icon(
        onPressed: onTap,
        icon: const Icon(Icons.add, size: 16),
        label: Text(label, style: const TextStyle(fontSize: 12.5)),
      );

  String _n(dynamic v) => v is num ? v.toStringAsFixed(2) : '-';

  Widget _itemCard(int idx, Map<String, dynamic> it) {
    final id = '$idx';
    final reasons = _mapList(it, 'reasons');
    final actions = _mapList(it, 'corrective_actions');
    final prevent = _strList(it, 'preventive_measures');
    final pos = _mapList(it, 'affected_pos');
    final statement = '${it['statement'] ?? ''}';
    return Card(
      margin: const EdgeInsets.only(top: 14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Wrap(spacing: 10, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(color: AppColors.primary, borderRadius: BorderRadius.circular(8)),
              child: Text('${it['co']}', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            ),
            Text('Final attainment ${_n(it['final'])}  ·  Target ${_n(it['target'])}',
                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
          ]),
          if (statement.isNotEmpty)
            Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(statement, style: const TextStyle(fontSize: 12, color: AppColors.textSecondary))),

          _section('Reasons for non-attainment',
              trailing: _addButton('Add reason', () => _structural(() => reasons.add({'text': '', 'evidence': '', 'basis': 'assumption'}))),
              children: [
                for (int r = 0; r < reasons.length; r++)
                  _box(
                    Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      _field('Reason ${r + 1}', '${reasons[r]['text'] ?? ''}', '${id}_r$r', (t) => reasons[r]['text'] = t),
                      const SizedBox(height: 8),
                      _field('Supporting evidence', '${reasons[r]['evidence'] ?? ''}', '${id}_e$r', (t) => reasons[r]['evidence'] = t),
                      Row(children: [
                        Checkbox(
                          value: reasons[r]['basis'] == 'assumption',
                          onChanged: (v) => _structural(() => reasons[r]['basis'] = v == true ? 'assumption' : 'evidence'),
                        ),
                        const Expanded(
                            child: Text('This is an assumption - to be verified',
                                style: TextStyle(fontSize: 12, color: AppColors.textSecondary))),
                      ]),
                    ]),
                    onRemove: () => _structural(() => reasons.removeAt(r)),
                  ),
              ]),

          _section('Corrective actions',
              trailing: _addButton(
                  'Add action',
                  () => _structural(() => actions.add(
                      {'action': '', 'responsible': 'Course Faculty', 'timeline': '', 'measurable_outcome': ''}))),
              children: [
                for (int a = 0; a < actions.length; a++)
                  _box(
                    Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      _field('Action ${a + 1}', '${actions[a]['action'] ?? ''}', '${id}_a$a', (t) => actions[a]['action'] = t),
                      const SizedBox(height: 8),
                      Wrap(spacing: 8, runSpacing: 8, children: [
                        _field('Responsible', '${actions[a]['responsible'] ?? ''}', '${id}_ar$a',
                            (t) => actions[a]['responsible'] = t, width: 220),
                        _field('Timeline', '${actions[a]['timeline'] ?? ''}', '${id}_at$a',
                            (t) => actions[a]['timeline'] = t, width: 220),
                        _field('Expected measurable outcome', '${actions[a]['measurable_outcome'] ?? ''}', '${id}_am$a',
                            (t) => actions[a]['measurable_outcome'] = t, width: 340),
                      ]),
                    ]),
                    onRemove: () => _structural(() => actions.removeAt(a)),
                  ),
              ]),

          _section('Preventive measures',
              trailing: _addButton('Add measure', () => _structural(() => prevent.add(''))),
              children: [
                for (int p = 0; p < prevent.length; p++)
                  _box(
                    _field('Measure ${p + 1}', '${prevent[p]}', '${id}_p$p', (t) => prevent[p] = t),
                    onRemove: () => _structural(() => prevent.removeAt(p)),
                  ),
              ]),

          if (pos.isNotEmpty)
            _section('POs / PSOs affected', children: [
              for (int k = 0; k < pos.length; k++)
                _box(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('${pos[k]['po'] ?? ''}  (strength ${pos[k]['correlation'] ?? ''})',
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: AppColors.primary)),
                  const SizedBox(height: 6),
                  _field('Impact', '${pos[k]['impact'] ?? ''}', '${id}_po$k', (t) => pos[k]['impact'] = t),
                  const SizedBox(height: 8),
                  _field('Measure', '${pos[k]['measure'] ?? ''}', '${id}_pm$k', (t) => pos[k]['measure'] = t),
                ])),
            ]),

          const SizedBox(height: 12),
          _field('Expected measurable outcome (next cycle)', '${it['expected_outcome'] ?? ''}', '${id}_eo',
              (t) => it['expected_outcome'] = t),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final plan = _repo.actionPlan;
    final current = _repo.actionPlanIsCurrent;
    final items = plan == null ? <Map<String, dynamic>>[] : _items;
    final notAttained = _notAttained;
    final reviewed = plan != null && plan['reviewed'] == true;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1100),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Action Plan', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 20, color: AppColors.primary)),
            const SizedBox(height: 4),
            const Text(
                'Reasons for non-attainment and the recommended action plan for each CO that did not reach the target. '
                'Review and change anything below. Exactly this content is printed in the PDF and written to the Excel report.',
                style: TextStyle(fontSize: 12.5, color: AppColors.textSecondary)),
            const SizedBox(height: 14),
            Wrap(spacing: 10, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
              FilledButton.icon(
                key: const Key('plan_generate'),
                onPressed: _busy ? null : (plan == null ? _generate : _regenerate),
                icon: _busy
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.refresh_rounded, size: 18),
                label: Text(_busy ? 'Preparing the plan...' : (plan == null ? 'Generate plan' : 'Generate again')),
              ),
              Text(
                  notAttained == 0
                      ? 'Every CO with marks has reached the target, so no action plan is needed.'
                      : '$notAttained CO(s) not attained.',
                  style: const TextStyle(fontSize: 12.5)),
            ]),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(_error!, style: const TextStyle(color: AppColors.error, fontSize: 12.5)),
              ),
            if (plan != null && !current)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 10),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                    color: const Color(0xFFFFF7ED),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xFFFDBA74))),
                child: const Text(
                    'The marks or the target changed after this plan was made, so it is NOT included in the PDF / Excel. '
                    'Press "Generate again" to update it.',
                    style: TextStyle(fontSize: 12.5)),
              ),
            if (plan != null) ...[
              const SizedBox(height: 10),
              Text(
                  '${plan['generated_by'] == 'ai' ? 'Written with AI from the marks data. ' : 'Built from the marks data. '}'
                  '${plan['summary'] ?? ''}',
                  style: const TextStyle(fontSize: 12.5)),
              for (int i = 0; i < items.length; i++) _itemCard(i, items[i]),
              for (final n in (plan['notes'] is List ? plan['notes'] as List : const []))
                Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text('Note: $n', style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary))),
            ],
            const SizedBox(height: 18),
            Card(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('Finish and download', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                  const SizedBox(height: 6),
                  if (plan != null && items.isNotEmpty && current)
                    CheckboxListTile(
                      key: const Key('plan_reviewed'),
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: reviewed,
                      onChanged: (v) {
                        setState(() => plan['reviewed'] = v == true);
                        widget.onChanged();
                      },
                      title: const Text('I have reviewed this action plan', style: TextStyle(fontSize: 13)),
                    ),
                  const SizedBox(height: 6),
                  Wrap(spacing: 12, runSpacing: 10, children: [
                    FilledButton.icon(
                      key: const Key('plan_export_pdf'),
                      style: FilledButton.styleFrom(backgroundColor: AppColors.secondary),
                      onPressed: _busy ? null : widget.onExportPdf,
                      icon: const Icon(Icons.picture_as_pdf_outlined, size: 18),
                      label: const Text('Download PDF report'),
                    ),
                    OutlinedButton.icon(
                      key: const Key('plan_export_excel'),
                      onPressed: _busy ? null : widget.onExportExcel,
                      icon: const Icon(Icons.table_chart_outlined, size: 18),
                      label: const Text('Download Excel report'),
                    ),
                  ]),
                ]),
              ),
            ),
            const SizedBox(height: 30),
          ]),
        ),
      ),
    );
  }
}
