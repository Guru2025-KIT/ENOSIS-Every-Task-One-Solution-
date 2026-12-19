import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:universal_html/html.dart' as html;
import 'package:excel/excel.dart';
import 'package:file_picker/file_picker.dart';
import 'copo_repository.dart';

class ParsedStudentRow {
  final String rollNo;
  final String name;
  final String? prn;
  final double? singleMark;
  final Map<String, double?> questionMarks;
  final int sheetRow; // 1-based row number in the file (for error messages)

  ParsedStudentRow({
    required this.rollNo,
    required this.name,
    this.prn,
    this.singleMark,
    required this.questionMarks,
    this.sheetRow = 0,
  });
}

class ParsedSpreadsheetResult {
  final String fileName;
  final int totalRows;
  final List<ParsedStudentRow> rows;
  final List<String> detectedQuestions;

  /// Problems that make the file unusable. When not empty the data must NOT be applied.
  final List<String> errors;

  /// Cells that are not numbers, e.g. "Row 5, Q2: 'abc'". These are reported as errors too.
  final List<String> invalidCells;
  final bool hasMarkColumn;

  ParsedSpreadsheetResult({
    required this.fileName,
    required this.totalRows,
    required this.rows,
    required this.detectedQuestions,
    this.errors = const [],
    this.invalidCells = const [],
    this.hasMarkColumn = false,
  });

  bool get ok => errors.isEmpty && invalidCells.isEmpty && rows.isNotEmpty;
}

class CopoSpreadsheetService {
  /// Picks a file from the faculty's device and reads it. Returns null only when the faculty
  /// cancelled the picker; every other problem comes back inside [ParsedSpreadsheetResult.errors].
  static Future<ParsedSpreadsheetResult?> pickAndParseMarksSheet() async {
    try {
      final file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['xlsx', 'xls', 'csv'],
      );
      if (file == null) return null;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) {
        return _failed(file.name, 'The file "${file.name}" is empty or could not be read.');
      }
      return parseFileBytes(bytes, file.name);
    } catch (e) {
      return _failed('(no file)', 'The file could not be opened: $e');
    }
  }

  static ParsedSpreadsheetResult _failed(String name, String message) =>
      ParsedSpreadsheetResult(
          fileName: name, totalRows: 0, rows: [], detectedQuestions: [], errors: [message]);

  /// Parses bytes from either CSV or Excel format. Never throws: a wrong or damaged file
  /// is reported through `errors`.
  static ParsedSpreadsheetResult parseFileBytes(
      Uint8List bytes, String fileName) {
    final lower = fileName.toLowerCase();
    final List<List<String>> rawRows = [];

    try {
      if (lower.endsWith('.csv')) {
        final text = utf8.decode(bytes, allowMalformed: true);
        for (final line in const LineSplitter().convert(text)) {
          if (line.trim().isEmpty) {
            rawRows.add(<String>[]);
            continue;
          }
          rawRows.add(line
              .split(',')
              .map((cell) => cell.trim().replaceAll('"', ''))
              .toList());
        }
      } else if (lower.endsWith('.xlsx') || lower.endsWith('.xls')) {
        final excel = Excel.decodeBytes(bytes);
        for (final table in excel.tables.keys) {
          final sheet = excel.tables[table];
          if (sheet != null) {
            for (final row in sheet.rows) {
              rawRows.add(row
                  .map((cell) => cell?.value?.toString().trim() ?? '')
                  .toList());
            }
            break; // first sheet only
          }
        }
      } else {
        return _failed(fileName,
            'Unsupported file type. Please upload an Excel (.xlsx, .xls) or CSV (.csv) file.');
      }
    } catch (e) {
      return _failed(fileName,
          'This file could not be opened. It may be damaged or not a real Excel/CSV file. Please download the template and try again.');
    }

    if (!rawRows.any((r) => r.any((c) => c.isNotEmpty))) {
      return _failed(fileName, 'The file is empty. Please use the template and fill in the marks.');
    }

    // Locate the header row (must contain a Roll No column)
    int headerIdx = -1;
    int rollCol = -1, nameCol = -1, prnCol = -1, markCol = -1;
    final Map<String, int> questionCols = {};

    for (int i = 0; i < rawRows.length && i < 8; i++) {
      int roll = -1, nm = -1, prn = -1, mk = -1;
      final qc = <String, int>{};
      for (int c = 0; c < rawRows[i].length; c++) {
        final raw = rawRows[i][c].trim();
        final val = raw.toLowerCase();
        if (val.isEmpty) continue;
        if (val.contains('roll') || val.contains('r.no') || val.contains('rollno')) {
          roll = c;
        } else if (val.contains('prn') || val.contains('p.r.n') || val.contains('reg')) {
          prn = c;
        } else if (val.contains('name') || val.contains('student')) {
          nm = c;
        } else if (RegExp(r'^q\s*\d+[a-z]?(\s*\(.*\))?$').hasMatch(val)) {
          qc[raw.contains('(') ? raw.split('(')[0].trim() : raw] = c;
        } else if (val.contains('mark') || val.contains('total') || val.contains('score')) {
          mk = c;
        }
      }
      if (roll != -1) {
        headerIdx = i;
        rollCol = roll;
        nameCol = nm;
        prnCol = prn;
        markCol = mk;
        questionCols.addAll(qc);
        break;
      }
    }

    if (headerIdx == -1) {
      return _failed(fileName,
          'Wrong file format: no "Roll No" column was found in the first rows. Please download the template from this page and keep its column headings.');
    }

    final rows = <ParsedStudentRow>[];
    final bad = <String>[];
    final seen = <String>{};
    final dup = <String>[];

    double? readNum(String text, String where, int sheetRow) {
      final t = text.trim();
      if (t.isEmpty) return null;
      final v = double.tryParse(t);
      if (v == null || v.isNaN || v.isInfinite) {
        bad.add('Row $sheetRow, $where: "$t" is not a number');
        return null;
      }
      return v;
    }

    for (int r = headerIdx + 1; r < rawRows.length; r++) {
      final row = rawRows[r];
      if (row.every((c) => c.isEmpty)) continue;
      if (rollCol >= row.length) continue;
      final roll = row[rollCol].trim();
      if (roll.isEmpty ||
          ['roll no', 'prn', 'sr.no', 'total', 'average'].contains(roll.toLowerCase())) {
        continue;
      }
      if (!seen.add(roll.toLowerCase())) dup.add(roll);

      final name = (nameCol != -1 && nameCol < row.length) ? row[nameCol].trim() : '';
      final prn = (prnCol != -1 && prnCol < row.length) ? row[prnCol].trim() : null;

      double? single;
      if (markCol != -1 && markCol < row.length) {
        single = readNum(row[markCol], 'Marks', r + 1);
      }
      final q = <String, double?>{};
      for (final e in questionCols.entries) {
        q[e.key] = e.value < row.length ? readNum(row[e.value], e.key, r + 1) : null;
      }
      rows.add(ParsedStudentRow(
        rollNo: roll,
        name: name,
        prn: (prn == null || prn.isEmpty) ? null : prn,
        singleMark: single,
        questionMarks: q,
        sheetRow: r + 1,
      ));
    }

    final errors = <String>[];
    if (rows.isEmpty) errors.add('No student rows were found under the heading row.');
    if (dup.isNotEmpty) {
      errors.add('Duplicate roll numbers in the file: ${dup.take(5).join(', ')}${dup.length > 5 ? '…' : ''}.');
    }

    return ParsedSpreadsheetResult(
      fileName: fileName,
      totalRows: rows.length,
      rows: rows,
      detectedQuestions: questionCols.keys.toList(),
      errors: errors,
      invalidCells: bad,
      hasMarkColumn: markCol != -1,
    );
  }

  // ─── Checks against the course (return plain-language problems; empty = fine) ───

  static List<String> checkRoster(ParsedSpreadsheetResult r) {
    final out = <String>[...r.errors, ..._limited(r.invalidCells)];
    if (r.rows.any((x) => x.name.isEmpty)) {
      out.add('Every student needs a name. Add a "Student Name" column with a name on every row.');
    }
    return out;
  }

  static List<String> checkSingleMarks(
      ParsedSpreadsheetResult r, List<StudentRosterItem> roster, double maxMarks, String exam) {
    final out = <String>[...r.errors];
    if (r.rows.isNotEmpty && !r.hasMarkColumn) {
      out.add('Wrong file format: no "Marks" column was found. $exam needs one marks column (e.g. "Marks (Out of ${maxMarks.toStringAsFixed(0)})").');
    }
    out.addAll(_limited(r.invalidCells));
    final known = {for (final s in roster) s.rollNo.trim().toLowerCase()};
    if (roster.isNotEmpty) {
      final unknown = r.rows.where((x) => !known.contains(x.rollNo.trim().toLowerCase())).map((x) => x.rollNo).toList();
      if (unknown.isNotEmpty) {
        out.add('These roll numbers are not in Roll Call: ${unknown.take(6).join(', ')}${unknown.length > 6 ? ' … (${unknown.length} in total)' : ''}. Fix them or update Roll Call first.');
      }
    }
    final over = r.rows.where((x) => x.singleMark != null && (x.singleMark! > maxMarks || x.singleMark! < 0)).toList();
    for (final x in over.take(6)) {
      out.add('Row ${x.sheetRow} (${x.rollNo}): marks ${x.singleMark} are outside 0–${maxMarks.toStringAsFixed(0)}.');
    }
    return out;
  }

  static List<String> checkQuestionMarks(ParsedSpreadsheetResult r,
      List<QuestionConfig> questions, List<StudentRosterItem> roster, String exam) {
    final out = <String>[...r.errors];
    final want = questions.map((q) => q.questionId).toList();
    final missing = want.where((q) => !r.detectedQuestions.contains(q)).toList();
    if (r.rows.isNotEmpty && r.detectedQuestions.isEmpty) {
      out.add('Wrong file format: no question columns (Q1, Q2 …) were found. $exam needs one column per question.');
    } else if (missing.isNotEmpty) {
      out.add('Question column(s) missing: ${missing.join(', ')}. The sheet must have exactly the questions set for $exam (${want.join(', ')}).');
    }
    final extra = r.detectedQuestions.where((q) => !want.contains(q)).toList();
    if (extra.isNotEmpty) {
      out.add('The file has question(s) that are not set up for $exam: ${extra.join(', ')}. Add them in "Add question" first.');
    }
    out.addAll(_limited(r.invalidCells));
    final known = {for (final s in roster) s.rollNo.trim().toLowerCase()};
    if (roster.isNotEmpty) {
      final unknown = r.rows.where((x) => !known.contains(x.rollNo.trim().toLowerCase())).map((x) => x.rollNo).toList();
      if (unknown.isNotEmpty) {
        out.add('These roll numbers are not in Roll Call: ${unknown.take(6).join(', ')}${unknown.length > 6 ? ' … (${unknown.length} in total)' : ''}.');
      }
    }
    final maxOf = {for (final q in questions) q.questionId: q.maxMarks};
    var shown = 0;
    for (final x in r.rows) {
      for (final e in x.questionMarks.entries) {
        final mx = maxOf[e.key];
        final v = e.value;
        if (mx != null && v != null && (v > mx || v < 0) && shown < 6) {
          out.add('Row ${x.sheetRow} (${x.rollNo}), ${e.key}: marks $v are outside 0–${mx.toStringAsFixed(0)}.');
          shown++;
        }
      }
    }
    return out;
  }

  static List<String> _limited(List<String> items) {
    if (items.length <= 6) return items;
    return [...items.take(6), '… and ${items.length - 6} more cells that are not numbers'];
  }

  /// Download trigger helper for Web and Desktop
  static void downloadCsvFile(String filename, String content) {
    if (kIsWeb) {
      final bytes = utf8.encode(content);
      final blob = html.Blob([bytes], 'text/csv');
      final url = html.Url.createObjectUrlFromBlob(blob);
      final anchor = html.AnchorElement(href: url)
        ..setAttribute('download', filename)
        ..click();
      html.Url.revokeObjectUrl(url);
    }
  }

  /// Saves binary data (e.g. the Excel report) from the browser.
  static void downloadBytes(String filename, List<int> bytes, String mime) {
    if (kIsWeb) {
      final blob = html.Blob([Uint8List.fromList(bytes)], mime);
      final url = html.Url.createObjectUrlFromBlob(blob);
      html.AnchorElement(href: url)
        ..setAttribute('download', filename)
        ..click();
      html.Url.revokeObjectUrl(url);
    }
  }

  /// Template CSV generation strings for download
  static String getRollCallCsvTemplate() {
    return 'Sr.No,Roll No,Student Name,PRN\n'
        '1,CS001,Student One,20240101\n'
        '2,CS002,Student Two,20240102\n'
        '3,CS003,Student Three,20240103\n';
  }

  static String getIseCsvTemplate(
      String examType, List<StudentRosterItem> roster,
      [double maxMarks = 10]) {
    final buffer = StringBuffer();
    buffer.writeln('Sr.No,Roll No,Student Name,PRN,Marks (Out of ${maxMarks.toStringAsFixed(0)})');
    for (final s in roster) {
      buffer.writeln('${s.srNo},${s.rollNo},${s.name},${s.prn ?? ''},');
    }
    return buffer.toString();
  }

  static String getIse1MarksCsvTemplate() => getIseCsvTemplate('ISE1', []);
  static String getIse2MarksCsvTemplate() => getIseCsvTemplate('ISE2', []);

  /// Marks cells are left blank on purpose: the template never contains made-up marks.
  static String getQuestionWiseCsvTemplate(
      List<QuestionConfig> questions, List<StudentRosterItem> roster) {
    final buffer = StringBuffer();
    final qs = questions.isNotEmpty
        ? questions
        : [QuestionConfig(questionId: 'Q1', coTag: '', maxMarks: 10)];
    final qHeaders = qs.map((q) => q.questionId).join(',');
    buffer.writeln('Sr.No,Roll No,Student Name,PRN,$qHeaders');
    for (final s in roster) {
      buffer.writeln('${s.srNo},${s.rollNo},${s.name},${s.prn ?? ''},${List.filled(qs.length, '').join(',')}');
    }
    return buffer.toString();
  }

  static String getMseMarksCsvTemplate() => getQuestionWiseCsvTemplate([
        QuestionConfig(questionId: 'Q1', coTag: '', maxMarks: 5.0),
        QuestionConfig(questionId: 'Q2', coTag: '', maxMarks: 5.0),
        QuestionConfig(questionId: 'Q3', coTag: '', maxMarks: 10.0),
        QuestionConfig(questionId: 'Q4', coTag: '', maxMarks: 10.0),
      ], []);

  static String getEseMarksCsvTemplate() => getQuestionWiseCsvTemplate([
        QuestionConfig(questionId: 'Q1', coTag: '', maxMarks: 10.0),
        QuestionConfig(questionId: 'Q2', coTag: '', maxMarks: 10.0),
        QuestionConfig(questionId: 'Q3', coTag: '', maxMarks: 10.0),
        QuestionConfig(questionId: 'Q4', coTag: '', maxMarks: 10.0),
        QuestionConfig(questionId: 'Q5', coTag: '', maxMarks: 20.0),
      ], []);
}
