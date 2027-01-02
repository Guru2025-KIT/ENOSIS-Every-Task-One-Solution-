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

  // ── editing helpers (type-safe against any AI / JSON shape) ────────────────
  List<Map<String, dynamic>> get _items {
    final plan = _repo.actionPlan;
    if (plan == null) return [];
    final raw = plan['items'];
    if (raw is! List) return [];
    final normalized = <Map<String, dynamic>>[];
    for (final item in raw) {
      if (item is Map<String, dynamic>) {
        normalized.add(item);
      } else if (item is Map) {
        normalized.add(item.map((k, v) => MapEntry('$k', v)));
      }
    }
    plan['items'] = normalized;
    return normalized;
  }

  List<Map<String, dynamic>> _mapList(Map<String, dynamic> it, String key) {
    final raw = it[key];
    final normalized = <Map<String, dynamic>>[];
    if (raw is List) {
      for (final elem in raw) {
        if (elem is Map<String, dynamic>) {
          normalized.add(elem);
        } else if (elem is Map) {
          normalized.add(elem.map((k, v) => MapEntry('$k', v)));
        } else if (elem != null && '$elem'.trim().isNotEmpty) {
          normalized.add({'text': '$elem', 'action': '$elem'});
        }
      }
    }
    it[key] = normalized;
    return normalized;
  }

  List<String> _strList(Map<String, dynamic> it, String key) {
    final raw = it[key];
    final normalized = <String>[];
    if (raw is List) {
      for (final elem in raw) {
        if (elem != null) normalized.add('$elem');
      }
    }
    it[key] = normalized;
    return normalized;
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
    final f = _PlanTextField(
      key: ValueKey('plan_${keyId}_$_epoch'),
      label: label,
      initialValue: initial,
      maxLines: lines + 2,
      onChanged: (t) {
        onChanged(t);
        _edited();
      },
    );
    return width == null ? f : SizedBox(width: width, child: f);
  }

  // ── look and feel ─────────────────────────────────────────────────────────

  static const Color _accentReasons = Color(0xFFB45309); // amber-brown: what went wrong
  static const Color _accentActions = AppColors.primary; // navy: what we will do
  static const Color _accentPrevent = AppColors.success; // green: how it is prevented
  static const Color _accentPo = AppColors.secondary; // orange: programme impact

  double? _num(dynamic v) => v is num ? v.toDouble() : null;

  Widget _sectionHeader(IconData icon, String title, Color color, {String? hint, Widget? trailing}) => Padding(
        padding: const EdgeInsets.only(top: 18, bottom: 8),
        child: Row(children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(8)),
            child: Icon(icon, size: 17, color: color),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: color)),
              if (hint != null)
                Text(hint, style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
            ]),
          ),
          if (trailing != null) trailing,
        ]),
      );

  Widget _box(Widget child, {VoidCallback? onRemove, int? number, Color color = AppColors.primary}) => Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.fromLTRB(12, 12, 6, 12),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: AppColors.border),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (number != null)
            Container(
              width: 24,
              height: 24,
              margin: const EdgeInsets.only(right: 10, top: 2),
              alignment: Alignment.center,
              decoration: BoxDecoration(color: color.withOpacity(0.12), shape: BoxShape.circle),
              child: Text('$number', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: color)),
            ),
          Expanded(child: child),
          if (onRemove != null)
            IconButton(
                tooltip: 'Remove',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 18, color: AppColors.textTertiary),
                onPressed: onRemove),
        ]),
      );

  Widget _addButton(String label, VoidCallback onTap) => TextButton.icon(
        onPressed: onTap,
        icon: const Icon(Icons.add_circle_outline, size: 16),
        label: Text(label, style: const TextStyle(fontSize: 12.5)),
      );

  String _n(dynamic v) => v is num ? v.toStringAsFixed(2) : '-';

  Widget _summaryTile(IconData icon, String label, String value, Color color) => Container(
        width: 200,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppColors.border),
        ),
        child: Row(children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(10)),
            child: Icon(icon, size: 20, color: color),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 17, color: AppColors.textPrimary)),
              Text(label, style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
            ]),
          ),
        ]),
      );

  /// A bar from 0 to 3 (attainment levels) with a tick at the target.
  Widget _attainmentBar(double? value, double? target) {
    const maxScale = 3.0;
    final v = (value ?? 0).clamp(0.0, maxScale);
    final t = (target ?? 0).clamp(0.0, maxScale);
    final below = value != null && target != null && value < target;
    final color = below ? AppColors.error : AppColors.success;
    return LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth;
      return SizedBox(
        height: 22,
        child: Stack(clipBehavior: Clip.none, children: [
          Positioned(
            left: 0,
            right: 0,
            top: 8,
            child: Container(
              height: 8,
              decoration: BoxDecoration(color: AppColors.surfaceVariant, borderRadius: BorderRadius.circular(4)),
            ),
          ),
          Positioned(
            left: 0,
            top: 8,
            child: Container(
              width: w * v / maxScale,
              height: 8,
              decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(4)),
            ),
          ),
          Positioned(
            left: (w * t / maxScale - 1).clamp(0.0, w - 2),
            top: 2,
            child: Container(width: 2, height: 20, color: AppColors.primary),
          ),
        ]),
      );
    });
  }

  Widget _pill(String text, Color color, {IconData? icon}) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(20)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) ...[Icon(icon, size: 13, color: color), const SizedBox(width: 4)],
          Text(text, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: color)),
        ]),
      );

  Widget _itemCard(int idx, Map<String, dynamic> it) {
    final id = '$idx';
    final reasons = _mapList(it, 'reasons');
    final actions = _mapList(it, 'corrective_actions');
    final prevent = _strList(it, 'preventive_measures');
    final pos = _mapList(it, 'affected_pos');
    final statement = '${it['statement'] ?? ''}';
    final fin = _num(it['final']);
    final target = _num(it['target']);
    final gap = (fin != null && target != null) ? target - fin : null;
    return Container(
      margin: const EdgeInsets.only(top: 14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        boxShadow: const [BoxShadow(color: Color(0x0F0F1F44), blurRadius: 10, offset: Offset(0, 3))],
      ),
      child: Material(
        color: AppColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: AppColors.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(children: [
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 5,
            child: ColoredBox(color: (gap != null && gap > 0.5) ? AppColors.error : AppColors.warning),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 5),
            child: _ExpandablePlanCard(
              initiallyExpanded: idx == 0,
              header: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(color: AppColors.primary, borderRadius: BorderRadius.circular(8)),
                    child: Text('${it['co'] ?? ''}',
                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                      Text('Attainment ${_n(it['final'])} of target ${_n(it['target'])}',
                          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5)),
                      if (gap != null && gap > 0)
                        _pill('${gap.toStringAsFixed(2)} below target', AppColors.error, icon: Icons.trending_down),
                    ]),
                  ),
                ]),
                const SizedBox(height: 6),
                if (statement.isNotEmpty)
                  Text(statement,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                const SizedBox(height: 6),
                _attainmentBar(fin, target),
              ]),
              body: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  _sectionHeader(Icons.search_rounded, 'Why it was not attained', _accentReasons,
                      hint: 'Mark each reason as evidence-based or an assumption to verify.',
                      trailing: _addButton('Add reason',
                          () => _structural(() => reasons.add({'text': '', 'evidence': '', 'basis': 'assumption'})))),
                  for (int r = 0; r < reasons.length; r++)
                    _box(
                      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        _field('Reason', '${reasons[r]['text'] ?? ''}', '${id}_r$r', (t) => reasons[r]['text'] = t),
                        const SizedBox(height: 8),
                        _field('Supporting evidence', '${reasons[r]['evidence'] ?? ''}', '${id}_e$r',
                            (t) => reasons[r]['evidence'] = t),
                        const SizedBox(height: 8),
                        Wrap(spacing: 8, children: [
                          ChoiceChip(
                            label: const Text('Backed by marks data', style: TextStyle(fontSize: 12)),
                            selected: reasons[r]['basis'] != 'assumption',
                            onSelected: (_) => _structural(() => reasons[r]['basis'] = 'evidence'),
                          ),
                          ChoiceChip(
                            label: const Text('Assumption - to be verified', style: TextStyle(fontSize: 12)),
                            selected: reasons[r]['basis'] == 'assumption',
                            onSelected: (_) => _structural(() => reasons[r]['basis'] = 'assumption'),
                          ),
                        ]),
                      ]),
                      number: r + 1,
                      color: _accentReasons,
                      onRemove: () => _structural(() => reasons.removeAt(r)),
                    ),
                  _sectionHeader(Icons.build_circle_outlined, 'Corrective actions', _accentActions,
                      hint: 'Who does what, by when, and how success is measured.',
                      trailing: _addButton(
                          'Add action',
                          () => _structural(() => actions.add(
                              {'action': '', 'responsible': 'Course Faculty', 'timeline': '', 'measurable_outcome': ''})))),
                  for (int a = 0; a < actions.length; a++)
                    _box(
                      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        _field('Action', '${actions[a]['action'] ?? ''}', '${id}_a$a', (t) => actions[a]['action'] = t),
                        const SizedBox(height: 8),
                        Wrap(spacing: 8, runSpacing: 8, children: [
                          _field('Responsible', '${actions[a]['responsible'] ?? ''}', '${id}_ar$a',
                              (t) => actions[a]['responsible'] = t, width: 210),
                          _field('Timeline', '${actions[a]['timeline'] ?? ''}', '${id}_at$a',
                              (t) => actions[a]['timeline'] = t, width: 210),
                          _field('Expected measurable outcome', '${actions[a]['measurable_outcome'] ?? ''}', '${id}_am$a',
                              (t) => actions[a]['measurable_outcome'] = t, width: 330),
                        ]),
                      ]),
                      number: a + 1,
                      color: _accentActions,
                      onRemove: () => _structural(() => actions.removeAt(a)),
                    ),
                  _sectionHeader(Icons.shield_outlined, 'Preventive measures', _accentPrevent,
                      hint: 'Habits that stop the same gap from coming back next cycle.',
                      trailing: _addButton('Add measure', () => _structural(() => prevent.add('')))),
                  for (int p = 0; p < prevent.length; p++)
                    _box(
                      _field('Measure', '${prevent[p]}', '${id}_p$p', (t) => prevent[p] = t),
                      number: p + 1,
                      color: _accentPrevent,
                      onRemove: () => _structural(() => prevent.removeAt(p)),
                    ),
                  if (pos.isNotEmpty) ...[
                    _sectionHeader(Icons.account_tree_outlined, 'POs / PSOs affected', _accentPo,
                        hint: 'Programme outcomes linked to this CO in the matrix.'),
                    for (int k = 0; k < pos.length; k++)
                      _box(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                          _pill('${pos[k]['po'] ?? ''}', AppColors.primary),
                          Text('correlation strength ${pos[k]['correlation'] ?? ''}',
                              style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
                        ]),
                        const SizedBox(height: 8),
                        _field('Impact', '${pos[k]['impact'] ?? ''}', '${id}_po$k', (t) => pos[k]['impact'] = t),
                        const SizedBox(height: 8),
                        _field('Measure', '${pos[k]['measure'] ?? ''}', '${id}_pm$k', (t) => pos[k]['measure'] = t),
                      ])),
                  ],
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(color: AppColors.primarySoft, borderRadius: BorderRadius.circular(10)),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      const Padding(
                        padding: EdgeInsets.only(top: 12, right: 10),
                        child: Icon(Icons.flag_outlined, size: 20, color: AppColors.primary),
                      ),
                      Expanded(
                        child: _field('Expected outcome by the next cycle', '${it['expected_outcome'] ?? ''}',
                            '${id}_eo', (t) => it['expected_outcome'] = t),
                      ),
                    ]),
                  ),
                ],
              ),
            ),
          ),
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
    final cos = widget.report.coAttainments.where((c) => c.hasDirectData).toList();
    final lowest = cos.isEmpty ? null : cos.map((c) => c.finalAttainment).reduce((a, b) => a < b ? a : b);
    final status = plan == null
        ? 'Not made yet'
        : !current
            ? 'Out of date'
            : reviewed
                ? 'Reviewed'
                : 'Draft';
    final statusColor = plan == null || !current
        ? AppColors.warning
        : reviewed
            ? AppColors.success
            : AppColors.info;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1100),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            // ── hero ──
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(color: AppColors.primary, borderRadius: BorderRadius.circular(16)),
              child: Wrap(spacing: 20, runSpacing: 14, alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center, children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Text('Action Plan',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 22, color: Colors.white)),
                    const SizedBox(height: 6),
                    const Text(
                        'Why each CO fell short and what will be done about it. Review and edit anything: '
                        'exactly this content is printed in the PDF and written to the Excel report.',
                        style: TextStyle(fontSize: 12.5, color: Colors.white70, height: 1.4)),
                  ]),
                ),
                FilledButton.icon(
                  key: const Key('plan_generate'),
                  style: FilledButton.styleFrom(backgroundColor: AppColors.secondary),
                  onPressed: _busy ? null : (plan == null ? _generate : _regenerate),
                  icon: _busy
                      ? const SizedBox(
                          width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.refresh_rounded, size: 18),
                  label: Text(_busy ? 'Preparing the plan...' : (plan == null ? 'Generate plan' : 'Generate again')),
                ),
              ]),
            ),
            const SizedBox(height: 14),
            // ── summary tiles ──
            Wrap(spacing: 12, runSpacing: 12, children: [
              _summaryTile(Icons.flag_outlined, 'Target attainment', _repo.config.targetBenchmark.toStringAsFixed(2),
                  AppColors.primary),
              _summaryTile(
                  notAttained == 0 ? Icons.verified_outlined : Icons.warning_amber_rounded,
                  'COs below target',
                  '$notAttained of ${cos.length}',
                  notAttained == 0 ? AppColors.success : AppColors.error),
              if (lowest != null)
                _summaryTile(Icons.trending_down, 'Lowest CO attainment', lowest.toStringAsFixed(2), AppColors.secondary),
              _summaryTile(Icons.fact_check_outlined, 'Plan status', status, statusColor),
            ]),
            if (notAttained == 0)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 14),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(color: AppColors.successLight, borderRadius: BorderRadius.circular(10)),
                child: const Row(children: [
                  Icon(Icons.check_circle, color: AppColors.success),
                  SizedBox(width: 10),
                  Expanded(
                      child: Text('Every CO with marks has reached the target, so no action plan is needed.',
                          style: TextStyle(fontSize: 13))),
                ]),
              ),
            if (_error != null)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 12),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: AppColors.errorLight, borderRadius: BorderRadius.circular(10)),
                child: Text(_error!, style: const TextStyle(color: AppColors.error, fontSize: 12.5)),
              ),
            if (plan != null && !current)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 12),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                    color: AppColors.warningLight,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppColors.warning)),
                child: const Text(
                    'The marks or the target changed after this plan was made, so it is NOT included in the PDF / Excel. '
                    'Press "Generate again" to update it.',
                    style: TextStyle(fontSize: 12.5)),
              ),
            if (plan != null) ...[
              const SizedBox(height: 14),
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                _pill(plan['generated_by'] == 'ai' ? 'Written with AI' : 'Built from marks data', AppColors.primary,
                    icon: plan['generated_by'] == 'ai' ? Icons.auto_awesome : Icons.calculate_outlined),
                const SizedBox(width: 10),
                Expanded(
                    child: Text('${plan['summary'] ?? ''}',
                        style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary))),
              ]),
              for (int i = 0; i < items.length; i++) _itemCard(i, items[i]),
              for (final n in (plan['notes'] is List ? plan['notes'] as List : const []))
                Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text('Note: $n', style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary))),
            ],
            const SizedBox(height: 20),
            // ── finish ──
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: AppColors.border),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Row(children: [
                  Icon(Icons.download_done_outlined, color: AppColors.primary),
                  SizedBox(width: 8),
                  Text('Finish and download', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                ]),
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
            const SizedBox(height: 30),
          ]),
        ),
      ),
    );
  }
}

class _PlanTextField extends StatefulWidget {
  final String label;
  final String initialValue;
  final int maxLines;
  final ValueChanged<String> onChanged;

  const _PlanTextField({
    super.key,
    required this.label,
    required this.initialValue,
    required this.maxLines,
    required this.onChanged,
  });

  @override
  State<_PlanTextField> createState() => _PlanTextFieldState();
}

class _PlanTextFieldState extends State<_PlanTextField> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
  }

  @override
  void didUpdateWidget(covariant _PlanTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialValue != widget.initialValue && _controller.text != widget.initialValue) {
      _controller.text = widget.initialValue;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _controller,
      minLines: 1,
      maxLines: widget.maxLines,
      style: const TextStyle(fontSize: 12.5),
      decoration: InputDecoration(
        labelText: widget.label,
        isDense: true,
        border: const OutlineInputBorder(),
      ),
      onChanged: widget.onChanged,
    );
  }
}

class _ExpandablePlanCard extends StatefulWidget {
  final bool initiallyExpanded;
  final Widget header;
  final Widget body;

  const _ExpandablePlanCard({
    required this.initiallyExpanded,
    required this.header,
    required this.body,
  });

  @override
  State<_ExpandablePlanCard> createState() => _ExpandablePlanCardState();
}

class _ExpandablePlanCardState extends State<_ExpandablePlanCard> {
  late bool _expanded;

  @override
  void initState() {
    super.initState();
    _expanded = widget.initiallyExpanded;
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          onTap: () => setState(() => _expanded = !_expanded),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: widget.header),
                const SizedBox(width: 8),
                Icon(
                  _expanded ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                  color: AppColors.textSecondary,
                ),
              ],
            ),
          ),
        ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
            child: widget.body,
          ),
      ],
    );
  }
}
