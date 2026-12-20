import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:universal_html/html.dart' as html;
import 'package:excel/excel.dart';
import 'package:file_picker/file_picker.dart';
import 'package:url_launcher/url_launcher.dart';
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

/// What the marks sheet says about one question column (taken from its heading or from
/// "Max Marks" / "CO" rows under the heading). Null = the sheet does not say.
class QuestionSheetInfo {
  final String? coTag; // e.g. "CO2"
  final double? maxMarks;
  const QuestionSheetInfo({this.coTag, this.maxMarks});
}

class ParsedSpreadsheetResult {
  final String fileName;
  final int totalRows;
  final List<ParsedStudentRow> rows;
  final List<String> detectedQuestions;

  /// CO / maximum marks of each question column, when the sheet states them.
  final Map<String, QuestionSheetInfo> questionInfo;

  /// College / department / faculty / year ... found in the lines above the table (may be empty).
  /// Keys: collegeName, department, facultyName, instructorName, hodName, expert1, expert2,
  /// academicYear, semester, className.
  final Map<String, String> details;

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
    this.questionInfo = const {},
    this.details = const {},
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

  /// Understands question headings such as `Q1`, `Q.2`, `Q3 (CO2 | Max 8)`, `Q4 [CO1] /10`,
  /// `Q5 - CO3 - 6 marks`. Returns (questionId, what the heading says) or null if it is not a question.
  static (String, QuestionSheetInfo)? _questionHeading(String raw) {
    final m = RegExp(r'^q\.?\s*([0-9]+[a-z]?)\b(.*)$', caseSensitive: false).firstMatch(raw.trim());
    String id;
    String rest;
    if (m != null) {
      id = 'Q${m.group(1)!.toUpperCase()}';
      rest = m.group(2) ?? '';
    } else {
      final old = RegExp(r'^(q[\w.\-]*)\s*(\(.*\))?$', caseSensitive: false).firstMatch(raw.trim());
      if (old == null) return null;
      id = old.group(1)!;
      rest = old.group(2) ?? '';
    }
    String? co;
    final cm = RegExp(r'CO\s*[-_]?\s*(\d+)', caseSensitive: false).firstMatch(rest);
    if (cm != null) co = 'CO${cm.group(1)}';
    final noCo = rest.replaceAll(RegExp(r'CO\s*[-_]?\s*\d+', caseSensitive: false), ' ');
    double? max;
    for (final pat in [
      r'max(?:imum)?(?:\s*marks?)?\s*[:=\-]?\s*(\d+(?:\.\d+)?)',
      r'out\s*of\s*(\d+(?:\.\d+)?)',
      r'/\s*(\d+(?:\.\d+)?)',
      r'(\d+(?:\.\d+)?)\s*marks?',
      r'\(\s*(\d+(?:\.\d+)?)\s*\)',
      r'[|,\-]\s*(\d+(?:\.\d+)?)\s*[\)\]]?\s*$',
    ]) {
      final mm = RegExp(pat, caseSensitive: false).firstMatch(noCo);
      if (mm != null) {
        final v = double.tryParse(mm.group(1)!);
        if (v != null && v > 0) {
          max = v;
          break;
        }
      }
    }
    return (id, QuestionSheetInfo(coTag: co, maxMarks: max));
  }

  /// Reads report details (college, department, faculty, HOD, year, semester ...) from the lines
  /// that sit above the table heading of a marks / roll-call sheet. Anything not found is simply
  /// left out, so the faculty is asked for it later.
  static Map<String, String> extractDetails(List<List<String>> rows, int headerIdx) {
    final out = <String, String>{};
    final limit = headerIdx < 0 ? 0 : (headerIdx > 25 ? 25 : headerIdx);

    String clean(String v) => v.replaceAll(RegExp(r'^[\s:\-–|]+|[\s:\-–|]+$'), '').trim();

    void put(String key, String value) {
      final v = clean(value);
      if (v.isEmpty || out.containsKey(key)) return;
      out[key] = v;
    }

    // Value of "Label : value" or of the next filled cell after the label.
    String valueOf(List<String> cells, int i) {
      final t = cells[i];
      final colon = t.indexOf(':');
      if (colon != -1 && colon < t.length - 1) return t.substring(colon + 1);
      for (int j = i + 1; j < cells.length; j++) {
        if (cells[j].trim().isNotEmpty) return cells[j];
      }
      return '';
    }

    for (int r = 0; r < limit; r++) {
      final cells = rows[r].map((c) => c.trim()).where((c) => c.isNotEmpty).toList();
      for (int i = 0; i < cells.length; i++) {
        final t = cells[i];
        final low = t.toLowerCase();
        if (RegExp(r'^(department|dept)\b').hasMatch(low)) {
          put('department', t.contains(':') ? t.substring(t.indexOf(':') + 1) : t);
        } else if (RegExp(r'^course\s+expert\s*[-_]?\s*(1|i)\b').hasMatch(low)) {
          put('expert1', valueOf(cells, i));
        } else if (RegExp(r'^course\s+expert\s*[-_]?\s*(2|ii)\b').hasMatch(low)) {
          put('expert2', valueOf(cells, i));
        } else if (RegExp(r'\bhod\b|head of (the )?department').hasMatch(low) && low.length < 60) {
          put('hodName', valueOf(cells, i));
        } else if (RegExp(r'instructor').hasMatch(low) && low.length < 60) {
          put('instructorName', valueOf(cells, i));
        } else if (RegExp(r'faculty|teacher|in-?charge').hasMatch(low) && low.length < 60) {
          put('facultyName', valueOf(cells, i));
        } else if (RegExp(r'^(academic\s*year|a\.?\s?y\.?)\b').hasMatch(low)) {
          put('academicYear', valueOf(cells, i));
        } else if (RegExp(r'^sem(ester)?\b').hasMatch(low) && low.length < 30) {
          final v = t.contains(':') ? t.substring(t.indexOf(':') + 1) : t;
          // a bare label ("Semester") says nothing; the number is picked up below or in the next cell
          if (!RegExp(r'^sem(ester)?\s*[:\-]?$', caseSensitive: false).hasMatch(v.trim())) {
            put('semester', v);
          } else if (i + 1 < cells.length) {
            put('semester', cells[i + 1]);
          }
        } else if (RegExp(r'^class\b').hasMatch(low)) {
          put('className', valueOf(cells, i));
        } else if (!out.containsKey('collegeName') &&
            RegExp(r'college|institute|institution|university|polytechnic|school of').hasMatch(low) &&
            !low.contains(':') &&
            t.length >= 8) {
          put('collegeName', t);
        }
        // Year / semester written inside another line, e.g. "Course Attainment 2024-25 (Sem-V)".
        final y = RegExp(r'(20\d\d)\s*[-–/]\s*(20)?(\d{2})\b').firstMatch(t);
        if (y != null) put('academicYear', y.group(0)!);
        final sm = RegExp(r'\bsem(?:ester)?[\s.\-:]*([ivx]+|\d+)\b', caseSensitive: false).firstMatch(t);
        if (sm != null) put('semester', 'Semester ${sm.group(1)!.toUpperCase()}');
      }
    }
    return out;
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
    final Map<String, QuestionSheetInfo> qInfo = {};
    final helperRows = <int>{};

    for (int i = 0; i < rawRows.length && i < 8; i++) {
      int roll = -1, nm = -1, prn = -1, mk = -1;
      final qc = <String, int>{};
      final qi = <String, QuestionSheetInfo>{};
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
        } else if (_questionHeading(raw) != null) {
          final h = _questionHeading(raw)!;
          qc[h.$1] = c;
          qi[h.$1] = h.$2;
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
        qInfo.addAll(qi);
        break;
      }
    }

    if (headerIdx == -1) {
      return _failed(fileName,
          'Wrong file format: no "Roll No" column was found in the first rows. Please download the template from this page and keep its column headings.');
    }

    // Optional rows right under the heading, e.g. "Max Marks | 8 | 8 | 10" and "CO | CO1 | CO2 | CO3".
    for (int r = headerIdx + 1; r < rawRows.length && r <= headerIdx + 4; r++) {
      final row = rawRows[r];
      final label = row.firstWhere((c) => c.trim().isNotEmpty, orElse: () => '').trim().toLowerCase();
      final isMax = RegExp(r'^(max(imum)?(\s*marks?)?|out of|full marks)').hasMatch(label);
      final isCo = RegExp(r'^(co(\s*(mapping|tag|mapped))?|course outcome)$').hasMatch(label);
      if (!isMax && !isCo) continue;
      helperRows.add(r);
      for (final e in questionCols.entries) {
        if (e.value >= row.length) continue;
        final cell = row[e.value].trim();
        if (cell.isEmpty) continue;
        final old = qInfo[e.key];
        if (isMax) {
          final v = double.tryParse(cell);
          if (v != null && v > 0) qInfo[e.key] = QuestionSheetInfo(coTag: old?.coTag, maxMarks: v);
        } else {
          final m = RegExp(r'(\d+)').firstMatch(cell);
          if (m != null) qInfo[e.key] = QuestionSheetInfo(coTag: 'CO${m.group(1)}', maxMarks: old?.maxMarks);
        }
      }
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
      if (helperRows.contains(r)) continue;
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
      questionInfo: qInfo,
      details: extractDetails(rawRows, headerIdx),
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

  /// The marks sheet decides which questions exist (the screen creates / updates them from the
  /// sheet before this check), so only real problems are reported here.
  static List<String> checkQuestionMarks(ParsedSpreadsheetResult r,
      List<QuestionConfig> questions, List<StudentRosterItem> roster, String exam) {
    final out = <String>[...r.errors];
    if (r.rows.isNotEmpty && r.detectedQuestions.isEmpty) {
      out.add('Wrong file format: no question columns (Q1, Q2 …) were found. $exam needs one column per question.');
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
      html.AnchorElement(href: url)
        ..setAttribute('download', filename)
        ..click();
      html.Url.revokeObjectUrl(url);
    } else {
      // Android / desktop: hand the file to the system as a data link.
      launchUrl(
        Uri.dataFromString(content, mimeType: 'text/csv', encoding: utf8),
        mode: LaunchMode.externalApplication,
      ).catchError((_) => false);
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
    String fmt(double v) => v % 1 == 0 ? v.toStringAsFixed(0) : v.toString();
    // "Q1 (CO2 | Max 8)": the bracket is information for the faculty; the upload reads only "Q1".
    final qHeaders = qs
        .map((q) =>
            '${q.questionId} (${q.coTag.isEmpty ? 'CO not mapped' : q.coTag} | Max ${fmt(q.maxMarks)})')
        .join(',');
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
