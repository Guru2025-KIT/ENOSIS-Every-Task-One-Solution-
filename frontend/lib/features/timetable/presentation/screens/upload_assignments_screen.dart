import 'dart:typed_data';
import 'package:universal_html/html.dart' as html;
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:excel/excel.dart' hide Border;
import 'package:provider/provider.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../models/teaching_assignment.dart';
import '../../providers/timetable_provider.dart';

class _RawRowData {
  final String faculty, rawCode, rawName, rawBatches;
  final int theoryHours, pracHours;
  final List<String> classNames;
  _RawRowData(this.faculty, this.rawCode, this.rawName, this.theoryHours, this.pracHours, this.classNames, this.rawBatches);
}

class UploadAssignmentsScreen extends StatefulWidget {
  const UploadAssignmentsScreen({super.key});

  @override
  State<UploadAssignmentsScreen> createState() => _UploadAssignmentsScreenState();
}

class _UploadAssignmentsScreenState extends State<UploadAssignmentsScreen> {
  String _searchQuery = '';
  bool _isLoading = false;
  String _errorMessage = '';
  List<String> _warnings = [];
  String? _selectedFileName;

  String _getCellValue(List<Data?> row, int index) {
    try {
      if (index < 0 || index >= row.length) return '';
      final cell = row[index];
      if (cell == null) return '';
      final val = cell.value;
      if (val == null) return '';
      return val.toString().trim();
    } catch (e) {
      return '';
    }
  }

  Future<void> _downloadTemplate() async {
    try {
      var excel = Excel.createExcel();
      Sheet sheet = excel['Sheet1']; 
      
      sheet.appendRow(['HOD MASTER WORKLOAD ALLOCATION TEMPLATE (AUTONOMOUS / AICTE / NEP CURRICULUM)']);
      sheet.appendRow(['INSTRUCTIONS & GUIDELINES:']);
      sheet.appendRow(['1. DO NOT change the order or spelling of the header columns below.']);
      sheet.appendRow(['2. CLASS / DIVISION: Enter exact class/division (e.g., TY-IT-A, TY-IT-B, SY-COMP-A, BTECH-AIML-A).']);
      sheet.appendRow(['   - For joint/shared lectures across divisions, enter joint format (e.g. TY-IT-A/B).']);
      sheet.appendRow(['3. PRACTICAL LABS & BATCHES: Enter collective working hours for the teacher in Practical Hours, and list their assigned batches separated by semicolon ";" in the Batches column.']);
      sheet.appendRow(['   - Batch names are used EXACTLY as written (commas inside a batch name are kept, e.g. "a1,12; a3; batch3,batch4").']);
      sheet.appendRow(['   - Example: Teacher A takes 3 batches ("a1,12; a3; batch3,batch4") for 2 hrs each -> Practical Hours = 6, Batches = a1,12; a3; batch3,batch4.']);
      sheet.appendRow(['   - Example: Teacher B takes only "batch3" -> Practical Hours = 2, Batches = batch3.']);
      sheet.appendRow(['4. DEPARTMENT ELECTIVES (MDM / PE): Use standard prefix in Course Name (e.g. "PE-1: Cloud Computing" or "MDM-3: NLP").']);
      sheet.appendRow(['   - The solver will automatically synchronize all elective courses in the same basket across parallel rooms.']);
      sheet.appendRow(['5. OPEN ELECTIVES (OE) & HONORS: Use prefix "OE: <Course Name>" or "Honors: <Course Name>".']);
      sheet.appendRow(['6. FACULTY CONTINUITY: If multiple consecutive courses are taught by the same faculty, you may leave Faculty Name blank.']);
      sheet.appendRow(['']);

      sheet.appendRow(['Sr. No.', 'Faculty Name', 'Designation', 'Class / Division', 'Course Code', 'Course Name', 'Theory Hours', 'Practical Hours', 'Batches']);
      sheet.appendRow([1, 'Dr. Rajesh Sharma', 'Professor & HOD', 'TY-IT-A', 'IT501', 'Operating Systems', 3, 0, '-']);
      sheet.appendRow(['', '', '', 'TY-IT-A', 'IT501L', 'Operating Systems Lab', 0, 6, 'a1,12; a3; batch3,batch4']);
      sheet.appendRow([2, 'Prof. Priya Verma', 'Associate Professor', 'TY-IT-A', 'IT502', 'Database Management Systems', 3, 0, '-']);
      sheet.appendRow(['', '', '', 'TY-IT-A', 'IT502L', 'DBMS Lab', 0, 4, 'a1,12; a3']);
      sheet.appendRow([3, 'Prof. Vikram Joshi', 'Assistant Professor', 'TY-IT-A', 'IT502L', 'DBMS Lab', 0, 2, 'batch3,batch4']);
      sheet.appendRow([4, 'Prof. Amit Patel', 'Assistant Professor', 'TY-IT-A', 'IT503', 'PE-1: Cloud Computing', 3, 0, '-']);
      sheet.appendRow([5, 'Prof. Sneha Deshmukh', 'Assistant Professor', 'TY-IT-A', 'IT504', 'PE-1: Big Data Analytics', 3, 0, '-']);
      sheet.appendRow([6, 'Prof. Amit Patel', 'Assistant Professor', 'TY-IT-B', 'IT501', 'Operating Systems', 3, 0, '-']);
      sheet.appendRow(['', '', '', 'TY-IT-B', 'IT501L', 'Operating Systems Lab', 0, 4, 'Batch 1; Batch 2']);
      sheet.appendRow([7, 'Prof. Priya Verma', 'Associate Professor', 'TY-IT-B', 'IT502', 'Database Management Systems', 3, 0, '-']);
      sheet.appendRow(['', '', '', 'TY-IT-B', 'IT502L', 'DBMS Lab', 0, 4, 'Batch 1; Batch 2']);
      sheet.appendRow([8, 'Prof. Rakesh Gupta', 'Assistant Professor', 'TY-IT-A/B', 'OE501', 'OE: Cyber Law & Ethics', 3, 0, '-']);
      sheet.appendRow([9, 'Dr. Rajesh Sharma', 'Professor & HOD', 'BTECH-IT-A', 'IT701', 'Honors: Generative AI & LLMs', 3, 0, '-']);

      var bytes = excel.encode();
      if (bytes == null) throw Exception("Failed to encode Excel");

      Uint8List uint8bytes = Uint8List.fromList(bytes);
      final blob = html.Blob([uint8bytes], 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet');
      final url = html.Url.createObjectUrlFromBlob(blob);
      final anchor = html.AnchorElement(href: url)..setAttribute('download', 'HOD_Workload_Template.xlsx');
      
      html.document.body?.append(anchor);
      anchor.click();
      anchor.remove();
      html.Url.revokeObjectUrl(url);
      
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Comprehensive template downloaded! Check your Downloads folder.'), backgroundColor: AppColors.success),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Download failed: $e'), backgroundColor: Colors.red),
      );
    }
  }

  int _parseHours(String raw) {
    final cleaned = raw.trim();
    if (cleaned.isEmpty) return 0;
    final d = double.tryParse(cleaned);
    if (d != null) return d.round();
    final m = RegExp(r'\d+(?:\.\d+)?').firstMatch(cleaned);
    if (m != null) {
      return (double.tryParse(m.group(0)!) ?? 0).round();
    }
    return 0;
  }

  bool _isLabSubjectHint(String name, String code) {
    final lo = name.toLowerCase();
    final clo = code.toLowerCase().trim();
    if (RegExp(r'\b(lab|laboratory|practical|workshop)\b').hasMatch(lo)) {
      return true;
    }
    if (RegExp(r'[a-z]+\d+[lp]$').hasMatch(clo) || clo.endsWith('pr')) {
      return true;
    }
    return false;
  }

  List<String> _extractClasses(String rawClass) {
    if (rawClass.trim().isEmpty) return [];
    String c = rawClass.toUpperCase();

    c = c.replaceAll('/', ',');
    c = c.replaceAll('&', ',');
    c = c.replaceAll(' AND ', ',');
    c = c.replaceAll(RegExp(r'[^A-Z0-9,\s\-]'), ' ');
    c = c.replaceAll(RegExp(r'\s+'), ' ').trim();

    List<String> segments = c.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
    List<String> results = [];
    String? lastYear;
    String? lastDept;

    for (String seg in segments) {
      String year = '';
      if (RegExp(r'\b(F\s*Y|F\s*E|1ST\s*YEAR|FIRST\s*YEAR)\b').hasMatch(seg) || seg.startsWith('FY') || seg.startsWith('FE')) {
        year = 'FY';
      } else if (RegExp(r'\b(S\s*Y|S\s*E|2ND\s*YEAR|SECOND\s*YEAR)\b').hasMatch(seg) || seg.startsWith('SY') || seg.startsWith('SE')) {
        year = 'SY';
      } else if (RegExp(r'\b(T\s*Y|T\s*E|3RD\s*YEAR|THIRD\s*YEAR)\b').hasMatch(seg) || seg.startsWith('TY') || seg.startsWith('TE')) {
        year = 'TY';
      } else if (RegExp(r'\b(B\s*TECH|B\s*E|FINAL\s*YEAR|4TH\s*YEAR|FOURTH\s*YEAR)\b').hasMatch(seg) || seg.startsWith('BTECH') || seg.startsWith('BE')) {
        year = 'BTECH';
      } else if (RegExp(r'\b(M\s*TECH|M\s*E|MCA|BCA)\b').hasMatch(seg)) {
        year = RegExp(r'\b(M\s*TECH|M\s*E|MCA|BCA)\b').firstMatch(seg)!.group(1)!.replaceAll(' ', '');
      }

      if (year.isEmpty && lastYear != null) {
        year = lastYear!;
      } else if (year.isNotEmpty) {
        lastYear = year;
      }

      final normalizedSeg = seg.replaceAll('-', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
      List<String> tokens = normalizedSeg.split(' ');
      List<String> depts = [];
      List<String> divs = [];

      const yearTokens = {'FY', 'FE', 'SY', 'SE', 'TY', 'TE', 'BE', 'BTECH', 'MTECH', 'ME', 'MCA', 'BCA', 'Y', 'YEAR', 'TECH', 'FINAL', '1ST', '2ND', '3RD', '4TH', 'FIRST', 'SECOND', 'THIRD', 'FOURTH', 'DIV', 'DIVISION'};
      for (var t in tokens) {
        if (t.isEmpty || yearTokens.contains(t) || t == year) continue;
        if (t.length == 1 && RegExp(r'^[A-Z]$').hasMatch(t) && t != 'Y') {
          divs.add(t);
        } else {
          depts.add(t);
        }
      }

      if (depts.isEmpty && lastDept != null) {
        depts.add(lastDept!);
      } else if (depts.isNotEmpty) {
        lastDept = depts.join('-');
      }

      if (year.isEmpty) {
        // Never drop a row without a standard FY/SY/TY/BTECH prefix — preserve cleaned segment
        if (depts.isNotEmpty && divs.isNotEmpty) {
          for (final d in divs) {
            results.add('${depts.join("-")}-$d');
          }
        } else {
          results.add(normalizedSeg.replaceAll(' ', '-'));
        }
        continue;
      }

      if (depts.isEmpty) depts.add('CORE');

      for (String dept in depts) {
        String baseName = '$year-$dept';
        if (divs.isNotEmpty) {
          for (String d in divs) {
            results.add('$baseName-$d');
          }
        } else {
          results.add(baseName);
        }
      }
    }

    return results.toSet().toList();
  }

  Future<void> _pickAndReadExcel() async {
    setState(() {
      _isLoading = true;
      _errorMessage = '';
      _warnings = [];
    });

    try {
      // FIX: Using FilePicker.pickFile as used in manage_rooms_screen.dart
      final file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['xlsx'],
      );

      if (file == null) {
        if (mounted) setState(() => _isLoading = false);
        return;
      }

      final bytes = await file.readAsBytes();

      if (bytes.isEmpty) {
        if (mounted) {
          setState(() {
            _isLoading = false;
            _errorMessage = 'Could not read file data. Please try again.';
          });
        }
        return;
      }

      final excel = Excel.decodeBytes(bytes);
      List<_RawRowData> rawRows = [];
      final List<String> parserNotices = [];

      for (final tableName in excel.tables.keys) {
        final sheet = excel.tables[tableName];
        if (sheet == null || sheet.rows.isEmpty) continue;

        final rows = sheet.rows;

        // Locate header row flexibly across columns (not bound only to Sr. No. + Faculty)
        int headerRowIdx = -1;
        for (int i = 0; i < rows.length; i++) {
          final cells = List.generate(rows[i].length, (c) => _getCellValue(rows[i], c).toLowerCase());
          final hasFac = cells.any((h) => h.contains('faculty') || h.contains('teacher') || h.contains('staff'));
          final hasCourse = cells.any((h) => h.contains('course') || h.contains('subject'));
          final hasClass = cells.any((h) => h.contains('class') || h.contains('div'));
          final hasHours = cells.any((h) => h.contains('theory') || h.contains('pract') || h.contains('lab') || h.contains('hour'));
          if ((hasFac && (hasCourse || hasClass)) || (hasCourse && hasClass && hasHours)) {
            headerRowIdx = i;
            break;
          }
        }
        if (headerRowIdx == -1) continue;

        Map<String, int> colMap = {};
        for (int i = 0; i < rows[headerRowIdx].length; i++) {
          String header = _getCellValue(rows[headerRowIdx], i).toLowerCase();
          if (header.contains('faculty') || header.contains('teacher') || header.contains('staff')) colMap['faculty'] = i;
          else if (header.contains('class') || header.contains('div')) colMap['class'] = i;
          else if ((header.contains('code') || header == 'id') && !header.contains('name')) colMap['code'] = i;
          else if (header.contains('course') || header.contains('subject') || header.contains('title')) colMap['name'] = i;
          else if (header.contains('theory') || header == 'th' || header == 'l' || header.contains('lecture')) colMap['theory'] = i;
          else if (header.contains('tut') || header == 't') colMap['tutorial'] = i;
          else if (header.contains('pract') || header.contains('lab') || header == 'pr' || header == 'p') colMap['prac'] = i;
          else if (header.contains('batch')) colMap['batches'] = i;
        }

        int facultyCol = colMap['faculty'] ?? 1;
        int classCol = colMap['class'] ?? 3;
        int codeCol = colMap['code'] ?? 4;
        int nameCol = colMap['name'] ?? 5;
        int theoryCol = colMap['theory'] ?? 6;
        int? tutorialCol = colMap['tutorial'];
        int pracCol = colMap['prac'] ?? 7;
        int? batchesCol = colMap['batches'];

        String lastFaculty = '';
        String lastRawClass = '';

        for (int i = headerRowIdx + 1; i < rows.length; i++) {
          final row = rows[i];

          String faculty = _getCellValue(row, facultyCol);
          if (faculty.isEmpty || faculty == '*' || faculty == 'x' || faculty == '"') {
            faculty = lastFaculty;
          } else {
            lastFaculty = faculty;
          }

          String rawClass = _getCellValue(row, classCol);
          String rawCode = _getCellValue(row, codeCol);
          String rawName = _getCellValue(row, nameCol);
          String theoryStr = _getCellValue(row, theoryCol);
          String tutStr = tutorialCol != null ? _getCellValue(row, tutorialCol) : '';
          String pracStr = _getCellValue(row, pracCol);
          String rawBatches = batchesCol != null ? _getCellValue(row, batchesCol) : '';

          if (rawClass.isEmpty && rawName.isEmpty && theoryStr.isEmpty && pracStr.isEmpty) continue;

          // Only skip genuine summary/total rows (never skip subjects like "Total Quality Management")
          final clsLo = rawClass.toLowerCase().trim();
          final nameLo = rawName.toLowerCase().trim();
          final facLo = faculty.toLowerCase().trim();
          final isTotalRow = clsLo == 'total' ||
              clsLo.startsWith('total ') ||
              clsLo.contains('grand total') ||
              nameLo == 'total' ||
              nameLo.startsWith('total ') ||
              nameLo.contains('total load') ||
              nameLo.contains('total hours') ||
              facLo == 'total' ||
              facLo.startsWith('total ');
          if (isTotalRow) continue;

          // Skip Project Phase only if it has 0 hours
          int pracHours = _parseHours(pracStr);
          int theoryHours = _parseHours(theoryStr) + _parseHours(tutStr);
          if (nameLo.contains('project phase') && pracHours == 0 && theoryHours == 0) continue;

          // Carry forward merged Class / Division if continuation row has a course name & hours
          if (rawClass.isEmpty && rawName.isNotEmpty && (pracHours > 0 || theoryHours > 0) && lastRawClass.isNotEmpty) {
            rawClass = lastRawClass;
          } else if (rawClass.isNotEmpty) {
            lastRawClass = rawClass;
          }

          if (rawName.isEmpty) continue;

          // Reclassify clearly marked Lab rows if hours were entered in Theory column instead of Practical column
          final bool hasExplicitBatch = rawBatches.trim().isNotEmpty &&
              rawBatches.trim() != '-' &&
              rawBatches.trim().toLowerCase() != 'none' &&
              rawBatches.trim().toLowerCase() != 'all';
          if (pracHours == 0 && theoryHours > 0 && (hasExplicitBatch || _isLabSubjectHint(rawName, rawCode))) {
            pracHours = theoryHours;
            theoryHours = 0;
          }

          if (pracHours == 0 && theoryHours == 0) {
            parserNotices.add('Row ${i + 1} ($rawName): skipped because both Theory and Practical hours are 0.');
            continue;
          }

          List<String> classNames = _extractClasses(rawClass);
          if (classNames.isEmpty) {
            parserNotices.add('Row ${i + 1} ($rawName): missing Class / Division.');
            continue;
          }

          rawRows.add(_RawRowData(faculty, rawCode, rawName, theoryHours, pracHours, classNames, rawBatches));
        }
        if (rawRows.isNotEmpty) break;
      }

      // PASS 2: Build dynamic division map and expand combined classes
      Map<String, Set<String>> deptDivisions = {};
      for (var row in rawRows) {
        for (var cName in row.classNames) {
          List<String> parts = cName.split('-');
          if (parts.length == 3) {
            String base = '${parts[0]}-${parts[1]}';
            deptDivisions.putIfAbsent(base, () => <String>{}).add(parts[2]);
          }
        }
      }

      if (!mounted) return;
      final List<TeachingAssignment> parsedAssignments = [];
      final List<String> uploadWarnings = List<String>.from(parserNotices);
      final Set<String> seenLabBatchKeys = {};
      final provider = context.read<TimetableProvider>();

      for (var row in rawRows) {
        List<String> finalClassNames = [];
        
        for (var cName in row.classNames) {
          if (cName.split('-').length == 3) {
            finalClassNames.add(cName);
          } else if (deptDivisions.containsKey(cName)) {
            for (var div in deptDivisions[cName]!) {
              finalClassNames.add('$cName-$div');
            }
          } else {
            finalClassNames.add(cName);
          }
        }

        // Divisions are independent classes; never merge into joint theory unless explicitly tagged
        String jointId = '';

        // Parse explicit semicolon-separated batches (preserving commas/exact text inside each batch label)
        final rawB = row.rawBatches.trim();
        final List<String> explicitBatches = (rawB.isNotEmpty && rawB != '-' && rawB.toLowerCase() != 'none' && rawB.toLowerCase() != 'all')
            ? rawB.split(';').map((s) => s.trim()).where((s) => s.isNotEmpty).toList()
            : <String>[];

        for (String className in finalClassNames) {
          if (row.pracHours > 0) {
            if (explicitBatches.isNotEmpty) {
              // Collective hours across explicit batches for this teacher/class row
              // e.g. 6 collective hrs across "a1,12; a3; batch3,batch4" (3 batches) -> 2 hrs per batch
              final int count = explicitBatches.length;
              final int baseHours = row.pracHours ~/ count;
              final int rem = row.pracHours % count;

              if (baseHours == 0 || rem != 0) {
                uploadWarnings.add(
                  '${row.faculty} · ${row.rawName} ($className): ${row.pracHours}h across $count batches (${explicitBatches.join("; ")}) does not divide evenly.',
                );
              }

              for (int b = 0; b < count; b++) {
                final String batchName = explicitBatches[b];
                final int hrsForBatch = baseHours == 0 ? row.pracHours : (baseHours + (b < rem ? 1 : 0));
                final String dupKey = '${className.toLowerCase()}||${row.rawName.toLowerCase()}||${batchName.toLowerCase()}';
                if (seenLabBatchKeys.contains(dupKey)) {
                  uploadWarnings.add(
                    'Duplicate batch skipped: $className · ${row.rawName} · "$batchName" (already assigned earlier).',
                  );
                  continue;
                }
                seenLabBatchKeys.add(dupKey);

                parsedAssignments.add(TeachingAssignment(
                  facultyName: row.faculty,
                  subjectName: row.rawName,
                  subjectCode: row.rawCode,
                  className: className,
                  batch: batchName,
                  weeklyHours: hrsForBatch,
                  type: 'Lab',
                ));
              }
            } else {
              // Fallback when Batches column is blank / omitted
              int numBatches = 2;
              try {
                var parts = className.split('-');
                if (parts.length >= 3) {
                  String year = parts[0];
                  String div = parts[2];
                  var divInfo = provider.divisionStructure[year]?.firstWhere((d) => d['division'] == div);
                  if (divInfo != null) {
                    numBatches = divInfo['batches'] as int;
                  }
                }
              } catch (_) {}

              int blockSize = 2;
              int blocks = (row.pracHours >= blockSize) ? (row.pracHours ~/ blockSize) : 1;
              int hoursPerBlock = (row.pracHours >= blockSize) ? blockSize : row.pracHours;

              int existingBatches = parsedAssignments
                  .where((a) => a.className == className && a.subjectName == row.rawName && a.type == 'Lab')
                  .length;

              for (int b = 0; b < blocks; b++) {
                int batchNum = ((existingBatches + b) % numBatches) + 1;
                final String batchName = 'Batch $batchNum';
                final String dupKey = '${className.toLowerCase()}||${row.rawName.toLowerCase()}||${batchName.toLowerCase()}';
                if (seenLabBatchKeys.contains(dupKey)) {
                  uploadWarnings.add(
                    'Duplicate fallback batch skipped: $className · ${row.rawName} · "$batchName". Add a Batches column for explicit mapping.',
                  );
                  continue;
                }
                seenLabBatchKeys.add(dupKey);

                parsedAssignments.add(TeachingAssignment(
                  facultyName: row.faculty,
                  subjectName: row.rawName,
                  subjectCode: row.rawCode,
                  className: className,
                  batch: batchName,
                  weeklyHours: hoursPerBlock,
                  type: 'Lab',
                ));
              }
            }
          }

          if (row.theoryHours > 0) {
            parsedAssignments.add(TeachingAssignment(
              facultyName: row.faculty,
              subjectName: row.rawName,
              subjectCode: row.rawCode,
              className: className,
              batch: '-',
              weeklyHours: row.theoryHours,
              type: 'Theory',
              jointGroupId: jointId,
            ));
          }
        }
      }

      if (!mounted) return;

      if (parsedAssignments.isEmpty) {
        setState(() {
          _isLoading = false;
          _errorMessage = 'No valid rows found. Please download and use the template.';
        });
        return;
      }

      context.read<TimetableProvider>().setAssignments(parsedAssignments);

      setState(() {
        _selectedFileName = file.name;
        _warnings = uploadWarnings;
        _isLoading = false;
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            uploadWarnings.isEmpty
                ? 'Loaded ${parsedAssignments.length} assignments dynamically!'
                : 'Loaded ${parsedAssignments.length} assignments with ${uploadWarnings.length} batch warning(s). Check banner above.',
          ),
          backgroundColor: uploadWarnings.isEmpty ? AppColors.success : Colors.orange.shade800,
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _errorMessage = 'Error reading file: $e';
        });
      }
    }
  }
  void _showManualAddAssignmentDialog() {
    final facCtrl = TextEditingController();
    final subCtrl = TextEditingController();
    final codeCtrl = TextEditingController();
    final classCtrl = TextEditingController();
    final hoursCtrl = TextEditingController(text: '3');
    final batchCtrl = TextEditingController(text: 'All');
    String selectedType = 'Theory';

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.add_task, color: AppColors.primary),
              SizedBox(width: 8),
              Text('Add Class / Lab Assignment', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_warnings.isNotEmpty)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 12.0),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.orange.shade50,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.orange.shade300),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.warning_amber_rounded, size: 18, color: Colors.orange.shade800),
                          const SizedBox(width: 6),
                          Text(
                            'Batch Parsing Notices (${_warnings.length})',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Colors.orange.shade900),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ..._warnings.take(6).map((w) => Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: Text('• $w', style: TextStyle(fontSize: 11.5, color: Colors.orange.shade900)),
                          )),
                      if (_warnings.length > 6)
                        Text('...and ${_warnings.length - 6} more.', style: TextStyle(fontSize: 11, color: Colors.orange.shade800)),
                    ],
                  ),
                ),
              TextField(
                  controller: facCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Faculty Name',
                    hintText: 'e.g. Dr. John Doe',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 12),
                if (_warnings.isNotEmpty)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 12.0),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.orange.shade50,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.orange.shade300),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.warning_amber_rounded, size: 18, color: Colors.orange.shade800),
                          const SizedBox(width: 6),
                          Text(
                            'Batch Parsing Notices (${_warnings.length})',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Colors.orange.shade900),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ..._warnings.take(6).map((w) => Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: Text('• $w', style: TextStyle(fontSize: 11.5, color: Colors.orange.shade900)),
                          )),
                      if (_warnings.length > 6)
                        Text('...and ${_warnings.length - 6} more.', style: TextStyle(fontSize: 11, color: Colors.orange.shade800)),
                    ],
                  ),
                ),
              TextField(
                  controller: subCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Course / Subject Name',
                    hintText: 'e.g. Machine Learning',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 12),
                if (_warnings.isNotEmpty)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 12.0),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.orange.shade50,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.orange.shade300),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.warning_amber_rounded, size: 18, color: Colors.orange.shade800),
                          const SizedBox(width: 6),
                          Text(
                            'Batch Parsing Notices (${_warnings.length})',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Colors.orange.shade900),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ..._warnings.take(6).map((w) => Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: Text('• $w', style: TextStyle(fontSize: 11.5, color: Colors.orange.shade900)),
                          )),
                      if (_warnings.length > 6)
                        Text('...and ${_warnings.length - 6} more.', style: TextStyle(fontSize: 11, color: Colors.orange.shade800)),
                    ],
                  ),
                ),
              TextField(
                  controller: codeCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Course Code (Optional)',
                    hintText: 'e.g. IT501',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 12),
                if (_warnings.isNotEmpty)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 12.0),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.orange.shade50,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.orange.shade300),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.warning_amber_rounded, size: 18, color: Colors.orange.shade800),
                          const SizedBox(width: 6),
                          Text(
                            'Batch Parsing Notices (${_warnings.length})',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Colors.orange.shade900),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ..._warnings.take(6).map((w) => Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: Text('• $w', style: TextStyle(fontSize: 11.5, color: Colors.orange.shade900)),
                          )),
                      if (_warnings.length > 6)
                        Text('...and ${_warnings.length - 6} more.', style: TextStyle(fontSize: 11, color: Colors.orange.shade800)),
                    ],
                  ),
                ),
              TextField(
                  controller: classCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Class / Division',
                    hintText: 'e.g. TY-IT-A or SY-AIML-B',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: selectedType,
                  decoration: const InputDecoration(
                    labelText: 'Session Type',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  items: ['Theory', 'Lab', 'Tutorial'].map((t) => DropdownMenuItem(value: t, child: Text(t))).toList(),
                  onChanged: (val) {
                    if (val != null) {
                      setDialogState(() {
                        selectedType = val;
                        if (selectedType == 'Lab') {
                          hoursCtrl.text = '4';
                          batchCtrl.text = 'Batch 1';
                        } else {
                          hoursCtrl.text = '3';
                          batchCtrl.text = 'All';
                        }
                      });
                    }
                  },
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: hoursCtrl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'Weekly Hours',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: batchCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Batch(es) (; separated)',
                          hintText: 'All / a1,12; a3',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.primary,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: () {
                if (facCtrl.text.trim().isEmpty || subCtrl.text.trim().isEmpty || classCtrl.text.trim().isEmpty) {
                  return;
                }
                final hrs = int.tryParse(hoursCtrl.text.trim()) ?? (selectedType == 'Lab' ? 4 : 3);
                final rawBatches = batchCtrl.text.trim();
                final List<String> splitBatches = (selectedType == 'Lab' && rawBatches.isNotEmpty && rawBatches != 'All' && rawBatches != '-')
                    ? rawBatches.split(';').map((s) => s.trim()).where((s) => s.isNotEmpty).toList()
                    : <String>[];

                final prov = context.read<TimetableProvider>();
                if (splitBatches.length > 1) {
                  final baseH = hrs ~/ splitBatches.length;
                  final rem = hrs % splitBatches.length;
                  for (int b = 0; b < splitBatches.length; b++) {
                    final hBatch = baseH == 0 ? hrs : (baseH + (b < rem ? 1 : 0));
                    prov.addAssignment(TeachingAssignment(
                      facultyName: facCtrl.text.trim(),
                      subjectCode: codeCtrl.text.trim().isNotEmpty ? codeCtrl.text.trim() : subCtrl.text.trim().substring(0, subCtrl.text.trim().length.clamp(0, 6)).toUpperCase(),
                      subjectName: subCtrl.text.trim(),
                      className: classCtrl.text.trim().toUpperCase(),
                      type: selectedType,
                      weeklyHours: hBatch,
                      batch: splitBatches[b],
                    ));
                  }
                } else {
                  final singleBatch = splitBatches.isNotEmpty
                      ? splitBatches.first
                      : (rawBatches.isNotEmpty ? rawBatches : (selectedType == 'Lab' ? 'Batch 1' : 'All'));
                  prov.addAssignment(TeachingAssignment(
                    facultyName: facCtrl.text.trim(),
                    subjectCode: codeCtrl.text.trim().isNotEmpty ? codeCtrl.text.trim() : subCtrl.text.trim().substring(0, subCtrl.text.trim().length.clamp(0, 6)).toUpperCase(),
                    subjectName: subCtrl.text.trim(),
                    className: classCtrl.text.trim().toUpperCase(),
                    type: selectedType,
                    weeklyHours: hrs,
                    batch: singleBatch,
                  ));
                }
                Navigator.pop(ctx);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Assignment added successfully!'),
                    backgroundColor: AppColors.success,
                    behavior: SnackBarBehavior.floating,
                  ),
                );
              },
              child: const Text('Save Assignment'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final _assignments = context.watch<TimetableProvider>().assignments;

    List<TeachingAssignment> filteredAssignments = _assignments;
    if (_searchQuery.trim().isNotEmpty) {
      final q = _searchQuery.toLowerCase().trim();
      filteredAssignments = _assignments.where((a) {
        return a.facultyName.toLowerCase().contains(q) ||
            a.subjectName.toLowerCase().contains(q) ||
            a.className.toLowerCase().contains(q);
      }).toList();
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        title: const Text('Faculty & Class Workload', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18, color: Colors.white)),
        backgroundColor: const Color(0xFF0F172A),
        foregroundColor: Colors.white,
        elevation: 0,
        actions: [
          IconButton(
            tooltip: 'Add Assignment Manually',
            icon: const Icon(Icons.add_task),
            onPressed: _showManualAddAssignmentDialog,
          ),
          if (_assignments.isNotEmpty)
            IconButton(
              tooltip: 'Re-upload Excel',
              icon: const Icon(Icons.upload_file),
              onPressed: _pickAndReadExcel,
            ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _showManualAddAssignmentDialog,
        backgroundColor: const Color(0xFF4F46E5),
        icon: const Icon(Icons.add, color: Colors.white),
        label: const Text('Add Assignment', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
      ),
      body: Column(
        children: [
          // ── STEP 2 GUIDANCE BANNER ───────────────────────────────────────
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: isDark ? const Color(0xFF1E293B) : const Color(0xFFEEF2FF),
              border: Border(
                bottom: BorderSide(
                  color: isDark ? const Color(0xFF334155) : const Color(0xFFC7D2FE),
                ),
              ),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: const Color(0xFF4F46E5),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: const Text(
                    'Step 2',
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 11),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Upload your master department workload Excel or manually configure faculty teaching assignments and weekly hours.',
                    style: TextStyle(
                      fontSize: 12,
                      color: isDark ? const Color(0xFF94A3B8) : const Color(0xFF3730A3),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                TextButton.icon(
                  icon: const Icon(Icons.download, size: 16, color: Color(0xFF4F46E5)),
                  label: const Text('Template', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF4F46E5))),
                  onPressed: _downloadTemplate,
                ),
              ],
            ),
          ),
          Expanded(
            child: _isLoading
                ? const Center(child: CircularProgressIndicator(color: Color(0xFF4F46E5)))
                : _assignments.isEmpty
                    ? _buildEmptyState()
                    : _buildLoadedState(filteredAssignments),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: AppColors.border),
            ),
            child: Column(
              children: [
                const Icon(Icons.table_view_rounded, size: 48, color: AppColors.primary),
                const SizedBox(height: 16),
                Text('Universal Workload Sheet', style: AppTypography.h3),
                const SizedBox(height: 8),
                Text('To ensure perfect reading for ANY department, please download the template, fill it, and upload it back.', textAlign: TextAlign.center, style: AppTypography.bodySecondary),
                const SizedBox(height: 24),
                
                OutlinedButton.icon(
                  onPressed: _downloadTemplate,
                  icon: const Icon(Icons.download, color: AppColors.primary),
                  label: const Text('Download Excel Template', style: TextStyle(color: AppColors.primary, fontWeight: FontWeight.bold)),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 24),
                    side: const BorderSide(color: AppColors.primary),
                  ),
                ),
                const SizedBox(height: 16),
                
                ElevatedButton.icon(
                  onPressed: _pickAndReadExcel,
                  icon: const Icon(Icons.upload_file_rounded, color: Colors.white),
                  label: const Text('Choose .xlsx File', style: TextStyle(color: Colors.white)),
                  style: ElevatedButton.styleFrom(backgroundColor: AppColors.primary),
                ),
              ],
            ),
          ),
          if (_errorMessage.isNotEmpty) ...[
            const SizedBox(height: 24),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: AppColors.errorLight,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.error.withOpacity(0.4)),
              ),
              child: Text(_errorMessage, style: TextStyle(color: AppColors.error)),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildLoadedState(List<TeachingAssignment> filteredAssignments) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            children: [
              if (_selectedFileName != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12.0),
                  child: Row(
                    children: [
                      const Icon(Icons.check_circle, size: 16, color: AppColors.success),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Loaded File: $_selectedFileName',
                          style: AppTypography.captionBold.copyWith(color: AppColors.textPrimary),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              if (_warnings.isNotEmpty)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 12.0),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.orange.shade50,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.orange.shade300),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.warning_amber_rounded, size: 18, color: Colors.orange.shade800),
                          const SizedBox(width: 6),
                          Text(
                            'Batch Parsing Notices (${_warnings.length})',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5, color: Colors.orange.shade900),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ..._warnings.take(6).map((w) => Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: Text('• $w', style: TextStyle(fontSize: 11.5, color: Colors.orange.shade900)),
                          )),
                      if (_warnings.length > 6)
                        Text('...and ${_warnings.length - 6} more.', style: TextStyle(fontSize: 11, color: Colors.orange.shade800)),
                    ],
                  ),
                ),
              TextField(
                decoration: InputDecoration(
                  hintText: 'Search faculty, subject, or class...',
                  prefixIcon: const Icon(Icons.search),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onChanged: (val) => setState(() => _searchQuery = val),
              ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.vertical,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: DataTable(
                columnSpacing: 20.0,
                columns: const [
                  DataColumn(label: Text('Faculty', style: TextStyle(fontWeight: FontWeight.bold))),
                  DataColumn(label: Text('Subject', style: TextStyle(fontWeight: FontWeight.bold))),
                  DataColumn(label: Text('Class', style: TextStyle(fontWeight: FontWeight.bold))),
                  DataColumn(label: Text('Batch Info', style: TextStyle(fontWeight: FontWeight.bold))),
                  DataColumn(label: Text('Type / Hours', style: TextStyle(fontWeight: FontWeight.bold))),
                ],
                rows: filteredAssignments.map((item) {
                  final isLab = item.type == 'Lab';
                  return DataRow(cells: [
                    DataCell(Text(item.facultyName, style: const TextStyle(fontSize: 13))),
                    DataCell(Text(item.subjectName, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500))),
                    DataCell(Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: AppColors.primary.withOpacity(0.1),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(item.className, style: const TextStyle(fontSize: 12, color: AppColors.primary, fontWeight: FontWeight.bold))
                    )),
                    DataCell(
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: isLab ? Colors.purple.withOpacity(0.1) : Colors.grey.withOpacity(0.1),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(item.batch, style: TextStyle(fontSize: 12, color: isLab ? Colors.purple : Colors.grey, fontWeight: FontWeight.bold)),
                      )
                    ),
                    DataCell(
                      Text('${item.type} (${item.weeklyHours}h)', style: TextStyle(fontSize: 13, color: isLab ? Colors.purple : AppColors.primary, fontWeight: FontWeight.bold))
                    ),
                  ]);
                }).toList(),
              ),
            ),
          ),
        ),
      ],
    );
  }
}