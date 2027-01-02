import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../../../core/theme/app_colors.dart';
import '../../data/copo_repository.dart';

/// Card where the faculty uploads the picture of the syllabus page (CO definitions + CO-PO matrix).
///
/// * The picture is stored exactly as uploaded and shown unchanged (tap it to enlarge).
/// * "Read CO & matrix from the picture" sends it to the server's AI reader. The faculty reviews the
///   Course Outcomes and the matrix in a dialog (statements are editable) before anything is applied.
/// * Without an AI key the picture is kept and the faculty types the values beside it.
class CopoScreenshotCard extends StatefulWidget {
  final CopoRepository repository;
  final List<String> columnNames;

  /// Called after the Course Outcomes / matrix were replaced (rebuild, recalculate, save).
  final VoidCallback onApplied;

  /// Called when only the stored picture changed (save).
  final VoidCallback onPictureChanged;

  const CopoScreenshotCard({
    super.key,
    required this.repository,
    required this.columnNames,
    required this.onApplied,
    required this.onPictureChanged,
  });

  @override
  State<CopoScreenshotCard> createState() => _CopoScreenshotCardState();
}

class _CopoScreenshotCardState extends State<CopoScreenshotCard> {
  bool _busy = false;
  String? _message;
  bool _messageIsError = false;

  CopoRepository get _repo => widget.repository;

  Uint8List? get _bytes {
    if (_repo.coScreenshotB64.isEmpty) return null;
    try {
      return base64Decode(_repo.coScreenshotB64);
    } catch (_) {
      return null;
    }
  }

  void _say(String m, {bool error = false}) {
    if (!mounted) return;
    setState(() {
      _message = m;
      _messageIsError = error;
    });
  }

  Future<void> _pick() async {
    try {
      final file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['png', 'jpg', 'jpeg', 'webp'],
      );
      if (file == null) return;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) {
        _say('The picture is empty or could not be read.', error: true);
        return;
      }
      if (bytes.length > 8 * 1024 * 1024) {
        _say('The picture is larger than 8 MB. Use a smaller screenshot.', error: true);
        return;
      }
      setState(() {
        _repo.setScreenshot(bytes, file.name);
        _message = null;
      });
      widget.onPictureChanged();
    } catch (e) {
      _say('The picture could not be opened: $e', error: true);
    }
  }

  Future<void> _read() async {
    final bytes = _bytes;
    if (bytes == null) return;
    if (_repo.coFromPicture) {
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Read the picture again?'),
          content: const Text(
              'The Course Outcomes and the matrix were already loaded from this picture and are saved with the course. '
              'Reading again uses the AI and lets you replace them. Your current table stays until you confirm the new one.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep current table')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Read again')),
          ],
        ),
      );
      if (go != true || !mounted) return;
    }
    setState(() {
      _busy = true;
      _message = null;
    });
    final (result, error) = await _repo.readScreenshot(bytes, _repo.coScreenshotName);
    if (!mounted) return;
    setState(() => _busy = false);
    if (result == null) {
      _say('${error ?? 'The picture could not be read.'} '
          'Your picture is saved - you can type the Course Outcomes and the matrix below it.',
          error: true);
      return;
    }
    final cos = (result['cos'] is List) ? (result['cos'] as List).whereType<Map>().toList() : <Map>[];
    final matrixRaw = (result['matrix'] is List) ? result['matrix'] as List : const [];
    final rows = [
      for (final r in matrixRaw)
        [for (final v in (r is List ? r : const [])) v is num ? v.toInt() : 0]
    ];
    final warnings = (result['warnings'] is List) ? [for (final w in result['warnings']) '$w'] : <String>[];
    if (cos.isEmpty) {
      _say('No Course Outcomes were found in the picture. Try a clearer or larger screenshot.', error: true);
      return;
    }
    final statements = [for (final c in cos) '${c['statement'] ?? ''}'];
    final applied = await _review(statements, rows, warnings);
    if (applied == null) return;
    final ok = _repo.applyCoTable(applied.$1, applied.$2);
    if (!ok) {
      _say('The Course Outcomes could not be applied (1 to 10 outcomes are allowed).', error: true);
      return;
    }
    _repo.coFromPicture = true;
    widget.onApplied();
    _say('${applied.$1.length} Course Outcomes and the CO-PO matrix were created from the picture. '
        'Check them below.');
  }

  Future<(List<String>, List<List<int>>)?> _review(
      List<String> statements, List<List<int>> rows, List<String> warnings) {
    final ctls = [for (final s in statements) TextEditingController(text: s)];
    return showDialog<(List<String>, List<List<int>>)>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Check what was read from the picture'),
        content: SizedBox(
          width: 820,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (warnings.isNotEmpty)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 12),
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
                const Text('Course Outcomes (you can correct the text)',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                const SizedBox(height: 8),
                for (int i = 0; i < ctls.length; i++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: TextField(
                      key: Key('shot_co_$i'),
                      controller: ctls[i],
                      minLines: 1,
                      maxLines: 4,
                      decoration: InputDecoration(
                          labelText: 'CO${i + 1}', border: const OutlineInputBorder(), isDense: true),
                    ),
                  ),
                const SizedBox(height: 8),
                const Text('CO-PO matrix as read (- means 0)', style: TextStyle(fontWeight: FontWeight.bold)),
                const SizedBox(height: 8),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: DataTable(
                    columnSpacing: 14,
                    headingRowHeight: 34,
                    dataRowMinHeight: 30,
                    dataRowMaxHeight: 34,
                    headingRowColor: WidgetStateProperty.all(AppColors.primarySoft),
                    columns: [
                      const DataColumn(label: Text('CO')),
                      for (final c in widget.columnNames) DataColumn(label: Text(c, style: const TextStyle(fontSize: 11))),
                    ],
                    rows: [
                      for (int i = 0; i < ctls.length; i++)
                        DataRow(cells: [
                          DataCell(Text('CO${i + 1}', style: const TextStyle(fontWeight: FontWeight.bold))),
                          for (int c = 0; c < widget.columnNames.length; c++)
                            DataCell(Text(() {
                              final v = (i < rows.length && c < rows[i].length) ? rows[i][c] : 0;
                              return v > 0 ? '$v' : '-';
                            }())),
                        ]),
                    ],
                  ),
                ),
                const SizedBox(height: 6),
                const Text('Compare with your picture. Wrong cells can be changed in the matrix after applying.',
                    style: TextStyle(fontSize: 12, color: AppColors.textSecondary)),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            key: const Key('shot_apply'),
            onPressed: () => Navigator.pop(ctx, ([for (final c in ctls) c.text.trim()], rows)),
            child: const Text('Create CO table and matrix'),
          ),
        ],
      ),
    );
  }

  Widget _readButton() {
    final icon = _busy
        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
        : const Icon(Icons.table_chart_outlined, size: 18);
    final again = _repo.coFromPicture;
    final label = Text(_busy
        ? 'Reading the picture...'
        : again
            ? 'Read the picture again (AI)'
            : 'Read CO & matrix from the picture');
    return again
        ? OutlinedButton.icon(key: const Key('shot_read'), onPressed: _busy ? null : _read, icon: icon, label: label)
        : FilledButton.icon(key: const Key('shot_read'), onPressed: _busy ? null : _read, icon: icon, label: label);
  }

  void _enlarge() {
    final bytes = _bytes;
    if (bytes == null) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        child: Stack(children: [
          InteractiveViewer(minScale: 0.5, maxScale: 5, child: Image.memory(bytes)),
          Positioned(
            right: 4,
            top: 4,
            child: IconButton.filled(onPressed: () => Navigator.pop(ctx), icon: const Icon(Icons.close)),
          ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Course Outcomes & CO-PO matrix picture',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            const SizedBox(height: 4),
            const Text(
                'Upload the screenshot of the syllabus page that lists the Course Outcomes and the CO-PO / PSO matrix. '
                'The picture is kept exactly as uploaded. The CO table and the matrix can be created from it automatically.',
                style: TextStyle(fontSize: 12, color: AppColors.textSecondary)),
            if (_repo.coFromPicture) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                    color: AppColors.successLight, borderRadius: BorderRadius.circular(8)),
                child: const Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Icon(Icons.check_circle, size: 18, color: AppColors.success),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                        'The Course Outcomes and the CO-PO matrix below were loaded from this picture and are saved '
                        'with the course. Nothing is read again automatically; just check them and edit if needed.',
                        style: TextStyle(fontSize: 12.5)),
                  ),
                ]),
              ),
            ],
            const SizedBox(height: 12),
            Wrap(spacing: 10, runSpacing: 8, children: [
              OutlinedButton.icon(
                key: const Key('shot_pick'),
                onPressed: _busy ? null : _pick,
                icon: const Icon(Icons.image_outlined, size: 18),
                label: Text(bytes == null ? 'Upload picture' : 'Replace picture'),
              ),
              if (bytes != null) _readButton(),
              if (bytes != null)
                TextButton.icon(
                  key: const Key('shot_remove'),
                  onPressed: _busy
                      ? null
                      : () {
                          setState(_repo.clearScreenshot);
                          widget.onPictureChanged();
                        },
                  icon: const Icon(Icons.delete_outline, size: 18),
                  label: const Text('Remove picture'),
                ),
            ]),
            if (_message != null) ...[
              const SizedBox(height: 10),
              Text(_message!,
                  style: TextStyle(
                      fontSize: 12.5, color: _messageIsError ? AppColors.error : const Color(0xFF15803D))),
            ],
            if (bytes != null) ...[
              const SizedBox(height: 12),
              Text(_repo.coScreenshotName, style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
              const SizedBox(height: 6),
              GestureDetector(
                onTap: _enlarge,
                child: Container(
                  constraints: const BoxConstraints(maxHeight: 360),
                  decoration: BoxDecoration(border: Border.all(color: AppColors.border)),
                  child: Image.memory(bytes, fit: BoxFit.contain, alignment: Alignment.topLeft),
                ),
              ),
              const Text('Tap the picture to enlarge it.',
                  style: TextStyle(fontSize: 11, color: AppColors.textTertiary)),
            ],
          ],
        ),
      ),
    );
  }
}
