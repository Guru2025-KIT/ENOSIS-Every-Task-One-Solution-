import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/theme/app_colors.dart';
import '../../data/copo_repository.dart';

/// Question set-up table of an exam (MSE / ESE), shown BEFORE the marks sheet is uploaded.
///
/// 1. The faculty types the number of questions.
/// 2. A table appears: one row per question with a CO drop-down and the maximum marks.
/// 3. Like Excel, each CO / Marks cell has a small fill handle at its bottom-right corner. Drag it
///    down and the cell's value is copied into the cells it passes, so 2-3 similar questions are
///    filled in one move.
///
/// The widget edits [questions] in place and calls [onChanged] after every change.
class CopoQuestionSetupGrid extends StatefulWidget {
  final String examType;
  final List<QuestionConfig> questions;
  final List<String> coIds;
  final VoidCallback onChanged;
  final void Function(QuestionConfig q)? onEditText;

  const CopoQuestionSetupGrid({
    super.key,
    required this.examType,
    required this.questions,
    required this.coIds,
    required this.onChanged,
    this.onEditText,
  });

  /// True when every question has a CO and marks above zero.
  static bool isComplete(List<QuestionConfig> questions) =>
      questions.isNotEmpty && questions.every((q) => q.coTag.isNotEmpty && q.maxMarks > 0);

  /// Copies the CO ([marksColumn] false) or the max marks (true) of row [from] into the [count] rows
  /// below it (negative [count] fills upwards). Returns the number of rows changed.
  static int fillColumn(List<QuestionConfig> questions, int from, int count, {required bool marksColumn}) {
    if (from < 0 || from >= questions.length) return 0;
    final src = questions[from];
    int changed = 0;
    final step = count >= 0 ? 1 : -1;
    for (int i = from + step; step > 0 ? i <= from + count : i >= from + count; i += step) {
      if (i < 0 || i >= questions.length) break;
      if (marksColumn) {
        questions[i].maxMarks = src.maxMarks;
      } else {
        questions[i].coTag = src.coTag;
      }
      changed++;
    }
    return changed;
  }

  /// Makes the list exactly [n] long: new rows are empty (CO not chosen, marks 0), extra rows at
  /// the end are removed.
  static void resize(List<QuestionConfig> questions, int n) {
    while (questions.length > n) {
      questions.removeLast();
    }
    while (questions.length < n) {
      var k = questions.length + 1;
      while (questions.any((q) => q.questionId == 'Q$k')) {
        k++;
      }
      questions.add(QuestionConfig(questionId: 'Q$k', coTag: '', maxMarks: 0));
    }
  }

  @override
  State<CopoQuestionSetupGrid> createState() => _CopoQuestionSetupGridState();
}

class _CopoQuestionSetupGridState extends State<CopoQuestionSetupGrid> {
  static const double _rowH = 46;

  late final TextEditingController _countCtl =
      TextEditingController(text: '${widget.questions.length}');
  int _epoch = 0; // changes when values are filled so the text fields rebuild

  // drag state
  bool _dragging = false;
  int _dragRow = -1;
  bool _dragMarks = false;
  double _dy = 0;
  int _dragCount = 0;

  @override
  void didUpdateWidget(covariant CopoQuestionSetupGrid old) {
    super.didUpdateWidget(old);
    final text = '${widget.questions.length}';
    if (_countCtl.text != text && int.tryParse(_countCtl.text) != widget.questions.length) {
      _countCtl.text = text;
    }
  }

  @override
  void dispose() {
    _countCtl.dispose();
    super.dispose();
  }

  String _fmt(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : '$v';

  void _applyCount() {
    final n = int.tryParse(_countCtl.text.trim());
    if (n == null || n < 1 || n > 40) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Enter a number of questions between 1 and 40.'),
          behavior: SnackBarBehavior.floating));
      return;
    }
    setState(() {
      CopoQuestionSetupGrid.resize(widget.questions, n);
      _epoch++;
    });
    widget.onChanged();
  }

  void _dragStart(int row, bool marks) {
    _dragging = true;
    _dragRow = row;
    _dragMarks = marks;
    _dy = 0;
    _dragCount = 0;
  }

  void _dragUpdate(DragUpdateDetails d) {
    _dy += d.delta.dy;
    var n = (_dy / _rowH).round();
    final minN = -_dragRow;
    final maxN = widget.questions.length - 1 - _dragRow;
    n = n.clamp(minN, maxN);
    if (n != _dragCount) setState(() => _dragCount = n);
  }

  void _dragEnd([DragEndDetails? d]) {
    if (!_dragging) return;
    final row = _dragRow;
    final count = _dragCount;
    final marks = _dragMarks;
    _dragging = false;
    _dragCount = 0;
    _dragRow = -1;
    if (count != 0) {
      CopoQuestionSetupGrid.fillColumn(widget.questions, row, count, marksColumn: marks);
      setState(() => _epoch++);
      widget.onChanged();
    } else {
      setState(() {});
    }
  }

  bool _inPreview(int row, bool marks) {
    if (!_dragging || _dragCount == 0 || marks != _dragMarks) return false;
    final lo = _dragCount > 0 ? _dragRow : _dragRow + _dragCount;
    final hi = _dragCount > 0 ? _dragRow + _dragCount : _dragRow;
    return row >= lo && row <= hi && row != _dragRow;
  }

  Widget _handle(int row, bool marks) {
    return MouseRegion(
      cursor: SystemMouseCursors.precise,
      child: GestureDetector(
        key: Key('qsetup_handle_${marks ? 'marks' : 'co'}_$row'),
        behavior: HitTestBehavior.opaque,
        onPanStart: (_) => _dragStart(row, marks),
        onPanUpdate: _dragUpdate,
        onPanEnd: _dragEnd,
        onPanCancel: _dragEnd,
        child: Tooltip(
          message: 'Drag down to copy this value to the questions below',
          child: SizedBox(
            width: 22,
            height: 28,
            child: Align(
              alignment: Alignment.bottomRight,
              child: Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: AppColors.primary,
                  border: Border.all(color: Colors.white, width: 1.5),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _coCell(int i, QuestionConfig q, double w) {
    final preview = _inPreview(i, false);
    return Container(
      width: w,
      height: _rowH,
      padding: const EdgeInsets.only(left: 8),
      decoration: BoxDecoration(
        color: preview ? AppColors.primarySoft : null,
        border: Border.all(color: q.coTag.isEmpty ? AppColors.error : AppColors.border),
      ),
      child: Row(children: [
        Expanded(
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              key: Key('qsetup_co_${widget.examType}_$i'),
              value: widget.coIds.contains(q.coTag) ? q.coTag : null,
              isExpanded: true,
              isDense: true,
              hint: const Text('Select CO',
                  style: TextStyle(color: AppColors.error, fontSize: 12, fontWeight: FontWeight.bold)),
              style: const TextStyle(fontWeight: FontWeight.bold, color: AppColors.primary, fontSize: 13),
              items: [for (final co in widget.coIds) DropdownMenuItem(value: co, child: Text(co))],
              onChanged: (v) {
                if (v == null) return;
                setState(() => q.coTag = v);
                widget.onChanged();
              },
            ),
          ),
        ),
        _handle(i, false),
      ]),
    );
  }

  Widget _marksCell(int i, QuestionConfig q, double w) {
    final preview = _inPreview(i, true);
    return Container(
      width: w,
      height: _rowH,
      padding: const EdgeInsets.only(left: 8),
      decoration: BoxDecoration(
        color: preview ? AppColors.primarySoft : null,
        border: Border.all(color: q.maxMarks > 0 ? AppColors.border : AppColors.error),
      ),
      child: Row(children: [
        Expanded(
          child: TextFormField(
            key: ValueKey('qsetup_marks_${widget.examType}_${q.questionId}_$_epoch'),
            initialValue: q.maxMarks > 0 ? _fmt(q.maxMarks) : '',
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
            decoration: const InputDecoration(
                isDense: true, border: InputBorder.none, hintText: 'Marks'),
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
            onChanged: (t) {
              q.maxMarks = double.tryParse(t.trim()) ?? 0;
              widget.onChanged();
            },
          ),
        ),
        _handle(i, true),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final qs = widget.questions;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 10,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('Number of questions in ${widget.examType}',
                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
            SizedBox(
              width: 70,
              child: TextField(
                key: Key('qsetup_count_${widget.examType}'),
                controller: _countCtl,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(isDense: true, border: OutlineInputBorder()),
                onSubmitted: (_) => _applyCount(),
              ),
            ),
            FilledButton(
              key: Key('qsetup_apply_${widget.examType}'),
              onPressed: _applyCount,
              child: const Text('Generate Table'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        LayoutBuilder(builder: (context, constraints) {
          // The table uses the whole width of the card (never a narrow strip); below 520px it scrolls.
          final total = constraints.maxWidth.isFinite ? (constraints.maxWidth < 520 ? 520.0 : constraints.maxWidth) : 760.0;
          const textW = 52.0;
          final qW = total * 0.14;
          final coW = (total - qW - textW) / 2;
          final marksW = total - qW - textW - coW;
          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  _head('Question', qW),
                  _head('Course Outcome', coW),
                  _head('Max marks', marksW),
                  _head('', textW),
                ]),
                for (int i = 0; i < qs.length; i++)
                  Row(children: [
                    Container(
                      width: qW,
                      height: _rowH,
                      alignment: Alignment.centerLeft,
                      padding: const EdgeInsets.only(left: 10),
                      decoration: BoxDecoration(border: Border.all(color: AppColors.border)),
                      child: Text(qs[i].questionId,
                          style: const TextStyle(fontWeight: FontWeight.bold, color: AppColors.primary)),
                    ),
                    _coCell(i, qs[i], coW),
                    _marksCell(i, qs[i], marksW),
                    SizedBox(
                      width: textW,
                      child: widget.onEditText == null
                          ? null
                          : IconButton(
                              key: Key('qsetup_text_${widget.examType}_$i'),
                              tooltip: qs[i].text.isEmpty
                                  ? 'Add the question text (shown in the report)'
                                  : qs[i].text,
                              icon: Icon(Icons.notes,
                                  size: 18,
                                  color: qs[i].text.isEmpty ? AppColors.textTertiary : AppColors.primary),
                              onPressed: () => widget.onEditText!(qs[i]),
                            ),
                    ),
                  ]),
              ],
            ),
          );
        }),
        const SizedBox(height: 8),
        Text(
          'Total marks: ${_fmt(qs.fold<double>(0, (s, q) => s + q.maxMarks))}.  '
          'Tip: select the CO or marks of a question and drag the small blue square at the corner of the cell '
          'downwards to fill the next questions, like Excel.',
          style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
        ),
      ],
    );
  }

  Widget _head(String t, double w) => Container(
        width: w,
        height: 36,
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.only(left: 10),
        color: AppColors.primarySoft,
        child: Text(t, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
      );
}
