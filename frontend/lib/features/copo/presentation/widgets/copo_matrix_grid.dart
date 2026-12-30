import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/theme/app_colors.dart';

/// Excel-like CO-PO / PSO correlation grid.
///
/// * Tap a cell to select it and simply type 0, 1, 2 or 3 (0 / Delete / Backspace clears it).
/// * Or use the bar above the grid: the - / + buttons (and quick 0-3 chips) change the selected
///   cell by clicking. Tapping a cell that is already selected also adds 1 (3 wraps back to 0).
/// * Arrow keys, Enter and Tab move the selection.
/// * A small "+" handle sits at the bottom-right corner of the selected cell. Drag it down
///   (or up / left / right) and the selected cell's value is copied into every cell it passes,
///   exactly like the fill handle of a spreadsheet.
///
/// The widget edits [matrix] in place and calls [onChanged] after every change.
class CopoMatrixGrid extends StatefulWidget {
  final List<List<int>> matrix; // one row per CO, one column per PO/PSO
  final int coCount;
  final List<String> columnNames;
  final VoidCallback onChanged;

  const CopoMatrixGrid({
    super.key,
    required this.matrix,
    required this.coCount,
    required this.columnNames,
    required this.onChanged,
  });

  /// Copies [matrix] cell ([r], [c]) into the cells between it and ([toR], [toC]) (exclusive of the
  /// source). Only one direction is used: the axis with the bigger distance. Returns the cells changed.
  static List<(int, int)> fill(List<List<int>> matrix, int r, int c, int toR, int toC) {
    final value = matrix[r][c];
    final changed = <(int, int)>[];
    final vertical = (toR - r).abs() >= (toC - c).abs();
    if (vertical) {
      final step = toR >= r ? 1 : -1;
      for (int i = r + step; step > 0 ? i <= toR : i >= toR; i += step) {
        if (i < 0 || i >= matrix.length) break;
        matrix[i][c] = value;
        changed.add((i, c));
      }
    } else {
      final step = toC >= c ? 1 : -1;
      for (int j = c + step; step > 0 ? j <= toC : j >= toC; j += step) {
        if (j < 0 || j >= matrix[r].length) break;
        matrix[r][j] = value;
        changed.add((r, j));
      }
    }
    return changed;
  }

  @override
  State<CopoMatrixGrid> createState() => _CopoMatrixGridState();
}

class _CopoMatrixGridState extends State<CopoMatrixGrid> {
  static const double _labelW = 80;
  static const double _cellW = 54;
  static const double _cellH = 38;
  static const double _headH = 36;
  static const double _avgH = 34;

  int _selR = -1;
  int _selC = -1;

  // drag-fill state
  bool _dragging = false;
  double _dx = 0, _dy = 0;
  int _previewR = -1, _previewC = -1;

  final TextEditingController _ctl = TextEditingController();
  late final FocusNode _node = FocusNode(onKeyEvent: _onKey);

  int get _cols => widget.columnNames.length;

  @override
  void dispose() {
    _ctl.dispose();
    _node.dispose();
    super.dispose();
  }

  int _valueAt(int r, int c) => widget.matrix[r][c];

  void _select(int r, int c) {
    r = r.clamp(0, widget.coCount - 1);
    c = c.clamp(0, _cols - 1);
    setState(() {
      _selR = r;
      _selC = c;
      _syncText();
    });
    _node.requestFocus();
  }

  void _syncText() {
    final v = _valueAt(_selR, _selC);
    _ctl.value = TextEditingValue(
      text: v == 0 ? '' : '$v',
      selection: TextSelection(baseOffset: 0, extentOffset: v == 0 ? 0 : 1),
    );
  }

  void _set(int r, int c, int v) {
    widget.matrix[r][c] = v.clamp(0, 3);
    widget.onChanged();
  }

  /// Changes the selected cell by [delta] (clicking). With [wrap] 3 + 1 goes back to 0.
  void _step(int delta, {bool wrap = false}) {
    if (_selR < 0) return;
    var v = _valueAt(_selR, _selC) + delta;
    if (v > 3) v = wrap ? 0 : 3;
    if (v < 0) v = 0;
    _set(_selR, _selC, v);
    setState(_syncText);
    _node.requestFocus();
  }

  void _setValue(int v) {
    if (_selR < 0) return;
    _set(_selR, _selC, v);
    setState(_syncText);
    _node.requestFocus();
  }

  Widget _stepperBar() {
    final has = _selR >= 0 && _selR < widget.coCount && _selC < _cols;
    final v = has ? _valueAt(_selR, _selC) : 0;
    final label = has ? 'CO${_selR + 1} × ${widget.columnNames[_selC]}' : 'Tap a cell to edit it';
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(label, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
          IconButton.outlined(
            key: const Key('matrix_minus'),
            tooltip: 'Decrease',
            visualDensity: VisualDensity.compact,
            onPressed: has && v > 0 ? () => _step(-1) : null,
            icon: const Icon(Icons.remove),
          ),
          Container(
            width: 40,
            alignment: Alignment.center,
            child: Text(has && v > 0 ? '$v' : '-',
                key: const Key('matrix_value'),
                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
          ),
          IconButton.filled(
            key: const Key('matrix_plus'),
            tooltip: 'Increase',
            visualDensity: VisualDensity.compact,
            onPressed: has && v < 3 ? () => _step(1) : null,
            icon: const Icon(Icons.add),
          ),
          for (final n in const [0, 1, 2, 3])
            ChoiceChip(
              key: Key('matrix_set_$n'),
              label: Text(n == 0 ? 'Clear' : '$n'),
              selected: has && v == n,
              onSelected: has ? (_) => _setValue(n) : null,
            ),
        ],
      ),
    );
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is KeyUpEvent || _selR < 0) return KeyEventResult.ignored;
    final k = e.logicalKey;
    if (k == LogicalKeyboardKey.arrowDown || k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) {
      _select(_selR + 1, _selC);
    } else if (k == LogicalKeyboardKey.arrowUp) {
      _select(_selR - 1, _selC);
    } else if (k == LogicalKeyboardKey.arrowRight || k == LogicalKeyboardKey.tab) {
      _select(_selR, _selC + 1);
    } else if (k == LogicalKeyboardKey.arrowLeft) {
      _select(_selR, _selC - 1);
    } else if (k == LogicalKeyboardKey.delete || k == LogicalKeyboardKey.backspace) {
      _set(_selR, _selC, 0);
      setState(_syncText);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  void _onTyped(String text) {
    if (_selR < 0) return;
    final t = text.trim();
    final v = t.isEmpty ? 0 : int.tryParse(t[t.length - 1]) ?? 0;
    _set(_selR, _selC, v);
    setState(_syncText);
  }

  // ── fill handle ────────────────────────────────────────────────────────────
  void _dragStart(DragStartDetails d) {
    _dragging = true;
    _dx = 0;
    _dy = 0;
    _previewR = _selR;
    _previewC = _selC;
  }

  void _dragUpdate(DragUpdateDetails d) {
    _dx += d.delta.dx;
    _dy += d.delta.dy;
    // the handle starts at the cell's corner, so half a cell of travel reaches the next cell
    final dr = (_dy / _cellH).round();
    final dc = (_dx / _cellW).round();
    int tr = _selR, tc = _selC;
    if (dr.abs() >= dc.abs()) {
      tr = (_selR + dr).clamp(0, widget.coCount - 1);
    } else {
      tc = (_selC + dc).clamp(0, _cols - 1);
    }
    if (tr != _previewR || tc != _previewC) {
      setState(() {
        _previewR = tr;
        _previewC = tc;
      });
    }
  }

  void _dragEnd([DragEndDetails? d]) {
    if (!_dragging) return;
    _dragging = false;
    if (_previewR != _selR || _previewC != _selC) {
      CopoMatrixGrid.fill(widget.matrix, _selR, _selC, _previewR, _previewC);
      widget.onChanged();
    }
    setState(() {
      _previewR = -1;
      _previewC = -1;
    });
  }

  bool _inPreview(int r, int c) {
    if (!_dragging || _previewR < 0) return false;
    if (r == _selR && c == _selC) return false;
    if ((_previewR - _selR).abs() >= (_previewC - _selC).abs() && _previewC == _selC) {
      final lo = _selR < _previewR ? _selR : _previewR;
      final hi = _selR < _previewR ? _previewR : _selR;
      return c == _selC && r >= lo && r <= hi;
    }
    final lo = _selC < _previewC ? _selC : _previewC;
    final hi = _selC < _previewC ? _previewC : _selC;
    return r == _selR && c >= lo && c <= hi;
  }

  static Color _fillFor(int v) {
    switch (v) {
      case 3:
        return const Color(0xFF15803D);
      case 2:
        return const Color(0xFF0284C7);
      case 1:
        return const Color(0xFFD97706);
      default:
        return Colors.transparent;
    }
  }

  /// Average of the numbers present in the column (sum / mapped cells); null when nothing is mapped.
  double? _avg(int c) {
    double s = 0;
    int mapped = 0;
    for (int r = 0; r < widget.coCount; r++) {
      final v = widget.matrix[r][c];
      if (v > 0) {
        s += v;
        mapped++;
      }
    }
    return mapped > 0 ? s / mapped : null;
  }

  @override
  Widget build(BuildContext context) {
    final n = widget.coCount;
    final width = _labelW + _cols * _cellW;
    final height = _headH + n * _cellH + _avgH;
    final handleLeft = _labelW + (_selC + 1) * _cellW - 7;
    final handleTop = _headH + (_selR + 1) * _cellH - 7;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _stepperBar(),
        SizedBox(
      width: width + 8,
      height: height + 8,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // grid
          Positioned(
            left: 0,
            top: 0,
            width: width,
            height: height,
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border.all(color: AppColors.border),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Column(children: [
                SizedBox(
                  height: _headH,
                  child: Container(
                    color: AppColors.primarySoft,
                    child: Row(children: [
                      const SizedBox(
                          width: _labelW,
                          child: Padding(
                              padding: EdgeInsets.only(left: 8),
                              child: Text('CO / PO',
                                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)))),
                      for (final po in widget.columnNames)
                        SizedBox(
                          width: _cellW,
                          child: Center(
                              child: Text(po,
                                  style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 11,
                                      color: po.startsWith('PSO') ? AppColors.secondary : AppColors.primary))),
                        ),
                    ]),
                  ),
                ),
                for (int r = 0; r < n; r++)
                  SizedBox(
                    height: _cellH,
                    child: Row(children: [
                      SizedBox(
                          width: _labelW,
                          child: Padding(
                              padding: const EdgeInsets.only(left: 8),
                              child: Text('CO${r + 1}',
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12)))),
                      for (int c = 0; c < _cols; c++) _cell(r, c),
                    ]),
                  ),
                SizedBox(
                  height: _avgH,
                  child: Row(children: [
                    const SizedBox(
                        width: _labelW,
                        child: Padding(
                            padding: EdgeInsets.only(left: 8),
                            child: Text('Avg',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 12, color: AppColors.primary)))),
                    for (int c = 0; c < _cols; c++)
                      SizedBox(
                          width: _cellW,
                          child: Center(
                              child: Text(_avg(c)?.toStringAsFixed(1) ?? '-',
                                  style: const TextStyle(
                                      fontWeight: FontWeight.bold, fontSize: 11, color: AppColors.primary)))),
                  ]),
                ),
              ]),
            ),
          ),
          // fill handle (a separate top layer so no neighbouring cell can paint over it)
          if (_selR >= 0 && _selR < n && _selC < _cols)
            Positioned(
              left: handleLeft,
              top: handleTop,
              child: MouseRegion(
                cursor: SystemMouseCursors.precise,
                child: GestureDetector(
                  key: const Key('matrix_fill_handle'),
                  behavior: HitTestBehavior.opaque,
                  onPanStart: _dragStart,
                  onPanUpdate: _dragUpdate,
                  onPanEnd: _dragEnd,
                  onPanCancel: _dragEnd,
                  child: SizedBox(
                    width: 22,
                    height: 22,
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: Container(
                        width: 14,
                        height: 14,
                        decoration: BoxDecoration(
                          color: AppColors.primary,
                          border: Border.all(color: Colors.white, width: 1.5),
                          borderRadius: BorderRadius.circular(2),
                        ),
                        child: const Icon(Icons.add, size: 10, color: Colors.white),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
        ),
      ],
    );
  }

  Widget _cell(int r, int c) {
    final v = _valueAt(r, c);
    final selected = r == _selR && c == _selC;
    final preview = _inPreview(r, c);
    final shownValue = preview ? _valueAt(_selR, _selC) : v;
    Widget content;
    if (selected) {
      content = IgnorePointer(child: TextField(
        controller: _ctl,
        focusNode: _node,
        autofocus: true,
        textAlign: TextAlign.center,
        keyboardType: TextInputType.number,
        showCursor: false,
        style: TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 14,
            color: v == 0 ? AppColors.textPrimary : Colors.white),
        decoration: const InputDecoration(border: InputBorder.none, isCollapsed: true, counterText: ''),
        inputFormatters: [
          FilteringTextInputFormatter.allow(RegExp('[0-3]')),
          LengthLimitingTextInputFormatter(2),
        ],
        onChanged: _onTyped,
      ));
    } else {
      content = Text(
        shownValue == 0 ? '-' : '$shownValue',
        style: TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 13,
            color: shownValue == 0 ? AppColors.textTertiary : Colors.white),
      );
    }
    return GestureDetector(
      key: Key('matrix_cell_${r}_$c'),
      behavior: HitTestBehavior.opaque,
      onTap: () {
        if (selected) {
          _step(1, wrap: true);
        } else {
          _select(r, c);
        }
      },
      child: Container(
        width: _cellW,
        height: _cellH,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: _fillFor(shownValue),
          border: Border.all(
              color: selected
                  ? AppColors.primary
                  : (preview ? AppColors.primary.withValues(alpha: 0.6) : AppColors.border),
              width: selected ? 2.4 : (preview ? 1.6 : 0.6)),
        ),
        child: content,
      ),
    );
  }
}
