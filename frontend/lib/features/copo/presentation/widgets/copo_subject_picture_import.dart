import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../../../core/theme/app_colors.dart';
import '../../data/copo_repository.dart';

/// What was read from the picture of the syllabus page.
class SubjectPictureResult {
  final List<String> statements;
  final List<List<int>> matrix;
  final String courseCode;
  final String courseTitle;
  final Uint8List bytes;
  final String fileName;
  final String method; // ocr | ai | ocr-partial
  final List<String> warnings;

  SubjectPictureResult({
    required this.statements,
    required this.matrix,
    required this.courseCode,
    required this.courseTitle,
    required this.bytes,
    required this.fileName,
    required this.method,
    required this.warnings,
  });
}

/// Section of the "Add a subject" dialog: upload a picture of the Course Outcomes + CO-PO matrix.
///
/// The server tries OCR first and falls back to the AI vision model when OCR cannot read the whole page.
/// The faculty then reviews the result: the CO texts are edited in the dialog's CO fields and the matrix
/// shown here can be corrected by tapping a cell (0 -> 1 -> 2 -> 3 -> 0).
class CopoSubjectPictureImport extends StatefulWidget {
  final CopoRepository repository;
  final List<String> columnNames;

  /// The matrix read from the picture (edited in place); null before a picture is read.
  final List<List<int>>? matrix;
  final String? fileName;
  final ValueChanged<SubjectPictureResult> onRead;
  final VoidCallback onCleared;
  final VoidCallback onMatrixEdited;

  const CopoSubjectPictureImport({
    super.key,
    required this.repository,
    required this.columnNames,
    required this.matrix,
    required this.fileName,
    required this.onRead,
    required this.onCleared,
    required this.onMatrixEdited,
  });

  @override
  State<CopoSubjectPictureImport> createState() => _CopoSubjectPictureImportState();
}

class _CopoSubjectPictureImportState extends State<CopoSubjectPictureImport> {
  bool _busy = false;
  String? _message;
  bool _isError = false;
  List<String> _warnings = const [];

  Future<void> _pick() async {
    try {
      final file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['png', 'jpg', 'jpeg', 'webp'],
      );
      if (file == null) return;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) {
        setState(() {
          _message = 'The picture is empty or could not be read.';
          _isError = true;
        });
        return;
      }
      if (bytes.length > 8 * 1024 * 1024) {
        setState(() {
          _message = 'The picture is larger than 8 MB. Use a smaller screenshot.';
          _isError = true;
        });
        return;
      }
      setState(() {
        _busy = true;
        _message = null;
      });
      final (result, error) = await widget.repository.readScreenshot(bytes, file.name);
      if (!mounted) return;
      if (result == null) {
        setState(() {
          _busy = false;
          _message = '${error ?? 'The picture could not be read.'} You can type the course outcomes below.';
          _isError = true;
        });
        return;
      }
      final cos = (result['cos'] is List) ? (result['cos'] as List).whereType<Map>().toList() : <Map>[];
      final rows = <List<int>>[
        for (final r in (result['matrix'] is List ? result['matrix'] as List : const []))
          [for (final v in (r is List ? r : const [])) v is num ? v.toInt() : 0]
      ];
      final warnings = (result['warnings'] is List) ? [for (final w in result['warnings']) '$w'] : <String>[];
      if (cos.isEmpty) {
        setState(() {
          _busy = false;
          _message = 'No course outcomes were found in the picture. Try a clearer screenshot.';
          _isError = true;
        });
        return;
      }
      final method = '${result['method'] ?? 'ai'}';
      setState(() {
        _busy = false;
        _warnings = warnings;
        _isError = false;
        _message = method == 'ocr'
            ? 'Read with text recognition (OCR). Please check every value.'
            : method == 'ocr-partial'
                ? 'Only part of the picture could be read automatically. Please complete the missing values.'
                : 'Text recognition could not read the page reliably, so the AI reader was used. Please check every value.';
      });
      widget.onRead(SubjectPictureResult(
        statements: [for (final c in cos) '${c['statement'] ?? ''}'],
        matrix: [for (int i = 0; i < cos.length; i++) List<int>.generate(14, (c) => (i < rows.length && c < rows[i].length) ? rows[i][c] : 0)],
        courseCode: '${result['course_code'] ?? ''}',
        courseTitle: '${result['course_title'] ?? ''}',
        bytes: bytes,
        fileName: file.name,
        method: method,
        warnings: warnings,
      ));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _message = 'The picture could not be opened.';
        _isError = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final matrix = widget.matrix;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.surfaceVariant,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Import from a picture (optional)', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
          const SizedBox(height: 2),
          const Text(
              'Upload a screenshot of the Course Outcomes and the CO-PO matrix. It is read with text recognition '
              'first and with AI when needed. You can correct everything before the subject is added.',
              style: TextStyle(fontSize: 12, color: AppColors.textSecondary)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
            OutlinedButton.icon(
              key: const Key('subject_picture_pick'),
              onPressed: _busy ? null : _pick,
              icon: _busy
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.image_outlined, size: 18),
              label: Text(_busy ? 'Reading the picture...' : (matrix == null ? 'Upload picture' : 'Use another picture')),
            ),
            if (matrix != null && !_busy)
              TextButton(
                  onPressed: () {
                    setState(() {
                      _message = null;
                      _warnings = const [];
                    });
                    widget.onCleared();
                  },
                  child: const Text('Remove')),
            if (widget.fileName != null)
              Text(widget.fileName!, style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
          ]),
          if (_message != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_message!,
                  style: TextStyle(fontSize: 12.5, color: _isError ? AppColors.error : const Color(0xFF15803D))),
            ),
          for (final w in _warnings)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text('• $w', style: const TextStyle(fontSize: 11.5, color: Color(0xFF9A3412))),
            ),
          if (matrix != null) ...[
            const SizedBox(height: 10),
            const Text('CO-PO matrix as read (tap a cell to change it)',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
            const SizedBox(height: 6),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Table(
                defaultColumnWidth: const FixedColumnWidth(40),
                columnWidths: const {0: FixedColumnWidth(48)},
                border: TableBorder.all(color: AppColors.border),
                children: [
                  TableRow(decoration: const BoxDecoration(color: AppColors.primarySoft), children: [
                    const _Cell('CO', bold: true),
                    for (final c in widget.columnNames) _Cell(c, bold: true, small: true),
                  ]),
                  for (int r = 0; r < matrix.length; r++)
                    TableRow(children: [
                      _Cell('CO${r + 1}', bold: true),
                      for (int c = 0; c < widget.columnNames.length; c++)
                        InkWell(
                          key: Key('subject_matrix_${r}_$c'),
                          onTap: () {
                            setState(() => matrix[r][c] = (matrix[r][c] + 1) % 4);
                            widget.onMatrixEdited();
                          },
                          child: _Cell(matrix[r][c] == 0 ? '-' : '${matrix[r][c]}'),
                        ),
                    ]),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _Cell extends StatelessWidget {
  final String text;
  final bool bold;
  final bool small;
  const _Cell(this.text, {this.bold = false, this.small = false});

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 30,
        child: Center(
          child: Text(text,
              style: TextStyle(fontWeight: bold ? FontWeight.bold : FontWeight.normal, fontSize: small ? 10.5 : 12)),
        ),
      );
}
