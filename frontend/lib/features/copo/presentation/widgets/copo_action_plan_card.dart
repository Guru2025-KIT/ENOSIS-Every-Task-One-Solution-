import 'package:flutter/material.dart';

import '../../../../core/theme/app_colors.dart';
import '../../data/copo_repository.dart';

/// "Non-attainment analysis & action plan" card of the Attainment Report tab.
///
/// The faculty presses Generate; the server returns, for every CO that is not attained, the reasons
/// (with evidence, or marked as assumptions), corrective actions, preventive measures and the
/// affected POs / PSOs. The plan is shown here and is printed in the PDF and written to the Excel
/// report. A plan made before the marks changed is flagged as out of date.
class CopoActionPlanCard extends StatefulWidget {
  final CopoRepository repository;
  final CopoAttainmentReport report;
  final VoidCallback onChanged;

  const CopoActionPlanCard({
    super.key,
    required this.repository,
    required this.report,
    required this.onChanged,
  });

  @override
  State<CopoActionPlanCard> createState() => _CopoActionPlanCardState();
}

class _CopoActionPlanCardState extends State<CopoActionPlanCard> {
  bool _busy = false;
  String? _error;

  CopoRepository get _repo => widget.repository;

  int get _notAttained => widget.report.coAttainments
      .where((c) => c.hasDirectData && c.finalAttainment < _repo.config.targetBenchmark)
      .length;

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
    });
    if (err == null) widget.onChanged();
  }

  List<Map<String, dynamic>> _maps(dynamic v) =>
      (v is List ? v : const []).whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList();

  String _n(dynamic v) => v is num ? v.toStringAsFixed(2) : '-';

  Widget _list(String title, List<Widget> children) => Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
          const SizedBox(height: 4),
          ...children,
        ]),
      );

  Widget _bullet(String text, {String? sub}) => Padding(
        padding: const EdgeInsets.only(bottom: 4, left: 4),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('•  '),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(text, style: const TextStyle(fontSize: 12.5)),
              if (sub != null && sub.isNotEmpty)
                Text(sub, style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
            ]),
          ),
        ]),
      );

  Widget _item(Map<String, dynamic> it) {
    final reasons = _maps(it['reasons']);
    final actions = _maps(it['corrective_actions']);
    final pos = _maps(it['affected_pos']);
    final prevent = (it['preventive_measures'] is List) ? [for (final p in it['preventive_measures']) '$p'] : <String>[];
    final statement = '${it['statement'] ?? ''}';
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surfaceVariant,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('${it['co']}  ·  Final ${_n(it['final'])} vs target ${_n(it['target'])}',
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: AppColors.primary)),
        if (statement.isNotEmpty)
          Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(statement, style: const TextStyle(fontSize: 12, color: AppColors.textSecondary))),
        _list('Reasons and evidence', [
          for (final r in reasons)
            _bullet('${r['text'] ?? ''}${r['basis'] == 'assumption' ? '  (assumption - verify)' : ''}',
                sub: (r['evidence'] ?? '').toString().isEmpty ? null : 'Evidence: ${r['evidence']}'),
        ]),
        _list('Corrective actions', [
          for (final a in actions)
            _bullet('${a['action'] ?? ''}',
                sub: 'Responsible: ${a['responsible'] ?? ''} · Timeline: ${a['timeline'] ?? ''}\n'
                    'Expected: ${a['measurable_outcome'] ?? ''}'),
        ]),
        if (prevent.isNotEmpty) _list('Preventive measures', [for (final p in prevent) _bullet(p)]),
        if (pos.isNotEmpty)
          _list('POs / PSOs affected', [
            for (final p in pos)
              _bullet('${p['po'] ?? ''} (strength ${p['correlation'] ?? ''}): ${p['impact'] ?? ''}',
                  sub: '${p['measure'] ?? ''}'),
          ]),
        if ((it['expected_outcome'] ?? '').toString().isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text('Expected measurable outcome (next cycle): ${it['expected_outcome']}',
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
          ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final plan = _repo.actionPlan;
    final current = _repo.actionPlanIsCurrent;
    final items = plan == null ? <Map<String, dynamic>>[] : _maps(plan['items']);
    final notAttained = _notAttained;
    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Non-attainment analysis & action plan (CQI)',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
          const SizedBox(height: 4),
          const Text(
              'For every CO that is not attained: the reasons (with evidence), corrective actions with responsible '
              'person, timeline and measurable outcome, preventive measures and the POs / PSOs affected. '
              'The plan is included in the PDF and Excel reports.',
              style: TextStyle(fontSize: 12, color: AppColors.textSecondary)),
          const SizedBox(height: 12),
          Wrap(spacing: 10, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
            FilledButton.icon(
              key: const Key('plan_generate'),
              onPressed: _busy ? null : _generate,
              icon: _busy
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.fact_check_outlined, size: 18),
              label: Text(_busy ? 'Analysing...' : (plan == null ? 'Generate analysis' : 'Regenerate analysis')),
            ),
            Text(
                notAttained == 0
                    ? 'All COs with data are attained right now.'
                    : '$notAttained CO(s) not attained right now.',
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
                  'Press Regenerate analysis to update it.',
                  style: TextStyle(fontSize: 12.5)),
            ),
          if (plan != null) ...[
            const SizedBox(height: 10),
            Text(
                '${plan['generated_by'] == 'ai' ? 'Written with AI from the marks data. ' : 'Built from the marks data (AI is not switched on). '}'
                '${plan['summary'] ?? ''}',
                style: const TextStyle(fontSize: 12.5)),
            for (final it in items) _item(it),
            for (final n in (plan['notes'] is List ? plan['notes'] as List : const []))
              Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text('Note: $n', style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary))),
            if (_maps(plan['sources']).isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                    'Sources: ${_maps(plan['sources']).map((s) => '${s['title'] ?? s['url']}').join('; ')}',
                    style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
              ),
          ],
        ]),
      ),
    );
  }
}
