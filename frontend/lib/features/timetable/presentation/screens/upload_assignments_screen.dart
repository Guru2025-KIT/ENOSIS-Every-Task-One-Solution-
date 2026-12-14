import 'dart:typed_data';
import 'package:universal_html/html.dart' as html;
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:excel/excel.dart' hide Border;
import 'package:provider/provider.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../data/timetable_repository.dart';
import '../../models/teaching_assignment.dart';
import '../../providers/timetable_provider.dart';

class _RawRowData {
  final String faculty, rawCode, rawName;
  final int theoryHours, pracHours;
  final List<String> classNames;
  _RawRowData(this.faculty, this.rawCode, this.rawName, this.theoryHours, this.pracHours, this.classNames);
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

  /// Clears everything of the previous department (screen, device copy, database) before a new one is uploaded.
  Future<void> _startNewDepartment() async {
    final provider = context.read<TimetableProvider>();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Start a new department?'),
        content: const Text(
            'This clears the workload, locks, constraints, rooms and labs, divisions and the published timetable of the '
            'previous department, so nothing of it mixes into the next one. Working days, periods and breaks are kept.\n\n'
            'Upload the new department\'s rooms and workload afterwards.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFB91C1C), foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Clear and start new'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final err = await provider.startNewDepartment();
    if (!mounted) return;
    setState(() => _errorMessage = '');
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(err ?? 'Previous department cleared. Upload the new rooms and workload.'),
      backgroundColor: err == null ? const Color(0xFF0F172A) : const Color(0xFFB91C1C),
    ));
  }

  Future<void> _downloadTemplate() async {
    // the structured template (Regular / Parallel Groups / Labs) comes from the backend
    try {
      final data = await TimetableRepository().downloadWorkloadTemplate();
      final blob = html.Blob([Uint8List.fromList(data)], 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet');
      final url = html.Url.createObjectUrlFromBlob(blob);
      final anchor = html.AnchorElement(href: url)..setAttribute('download', 'ENOSIS_Workload_Template.xlsx');
      html.document.body?.append(anchor);
      anchor.click();
      anchor.remove();
      html.Url.revokeObjectUrl(url);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Workload template downloaded! Sheets: Regular, Parallel Groups, Labs.'), backgroundColor: AppColors.success),
      );
      return;
    } catch (_) {
      // offline / older backend: fall back to the legacy template below
    }
    try {
      var excel = Excel.createExcel();
      Sheet sheet = excel['Sheet1']; 
      
      sheet.appendRow(['HOD MASTER WORKLOAD ALLOCATION TEMPLATE (AUTONOMOUS / AICTE / NEP CURRICULUM)']);
      sheet.appendRow(['INSTRUCTIONS & GUIDELINES:']);
      sheet.appendRow(['1. DO NOT change the order or spelling of the header columns below.']);
      sheet.appendRow(['2. CLASS / DIVISION: Enter exact class/division (e.g., TY-IT-A, TY-IT-B, SY-COMP-A, BTECH-AIML-A).']);
      sheet.appendRow(['   - For joint/shared lectures across divisions, enter joint format (e.g. TY-IT-A/B).']);
      sheet.appendRow(['3. PRACTICAL LABS: Lab slots are scheduled as continuous 2-hour blocks per student batch.']);
      sheet.appendRow(['   - Example: For a class with 2 batches (B1, B2), enter 4 in Practical Hours (2 batches x 2 hours).']);
      sheet.appendRow(['4. DEPARTMENT ELECTIVES (MDM / PE): Use standard prefix in Course Name (e.g. "PE-1: Cloud Computing" or "MDM-3: NLP").']);
      sheet.appendRow(['   - The solver will automatically synchronize all elective courses in the same basket across parallel rooms.']);
      sheet.appendRow(['5. OPEN ELECTIVES (OE) & HONORS: Use prefix "OE: <Course Name>" or "Honors: <Course Name>".']);
      sheet.appendRow(['6. FACULTY CONTINUITY: If multiple consecutive courses are taught by the same faculty, you may leave Faculty Name blank.']);
      sheet.appendRow(['']);

      sheet.appendRow(['Sr. No.', 'Faculty Name', 'Designation', 'Class / Division', 'Course Code', 'Course Name', 'Theory Hours', 'Practical Hours']);
      sheet.appendRow([1, 'Dr. Rajesh Sharma', 'Professor & HOD', 'TY-IT-A', 'IT501', 'Operating Systems', 3, 0]);
      sheet.appendRow(['', '', '', 'TY-IT-A', 'IT501L', 'Operating Systems Lab', 0, 4]);
      sheet.appendRow([2, 'Prof. Priya Verma', 'Associate Professor', 'TY-IT-A', 'IT502', 'Database Management Systems', 3, 0]);
      sheet.appendRow(['', '', '', 'TY-IT-A', 'IT502L', 'DBMS Lab', 0, 4]);
      sheet.appendRow([3, 'Prof. Amit Patel', 'Assistant Professor', 'TY-IT-A', 'IT503', 'PE-1: Cloud Computing', 3, 0]);
      sheet.appendRow([4, 'Prof. Sneha Deshmukh', 'Assistant Professor', 'TY-IT-A', 'IT504', 'PE-1: Big Data Analytics', 3, 0]);
      sheet.appendRow([5, 'Prof. Amit Patel', 'Assistant Professor', 'TY-IT-B', 'IT501', 'Operating Systems', 3, 0]);
      sheet.appendRow(['', '', '', 'TY-IT-B', 'IT501L', 'Operating Systems Lab', 0, 4]);
      sheet.appendRow([6, 'Prof. Priya Verma', 'Associate Professor', 'TY-IT-B', 'IT502', 'Database Management Systems', 3, 0]);
      sheet.appendRow(['', '', '', 'TY-IT-B', 'IT502L', 'DBMS Lab', 0, 4]);
      sheet.appendRow([7, 'Prof. Rakesh Gupta', 'Assistant Professor', 'TY-IT-A/B', 'OE501', 'OE: Cyber Law & Ethics', 3, 0]);
      sheet.appendRow([8, 'Dr. Rajesh Sharma', 'Professor & HOD', 'BTECH-IT-A', 'IT701', 'Honors: Generative AI & LLMs', 3, 0]);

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

  List<String> _extractClasses(String rawClass) {
    if (rawClass.isEmpty) return [];
    String c = rawClass.toUpperCase();

    c = c.replaceAll('/', ',');
    c = c.replaceAll('&', ',');
    c = c.replaceAll(' AND ', ',');
    c = c.replaceAll(RegExp(r'[^A-Z0-9,\s]'), ' ');
    c = c.replaceAll(RegExp(r'\s+'), ' ').trim();
    
    List<String> segments = c.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
    List<String> results = [];
    String? lastYear;
    String? lastDept;

    for (String seg in segments) {
      String year = '';
      if (RegExp(r'F\s*Y').hasMatch(seg)) year = 'FY';
      else if (RegExp(r'S\s*Y').hasMatch(seg)) year = 'SY';
      else if (RegExp(r'T\s*Y').hasMatch(seg)) year = 'TY';
      else if (RegExp(r'B\s*TECH').hasMatch(seg) || RegExp(r'FINAL\s*YEAR').hasMatch(seg)) year = 'BTECH';

      if (year.isEmpty && lastYear != null) {
        year = lastYear!;
      } else if (year.isNotEmpty) {
        lastYear = year;
      }

      if (year.isEmpty) continue;

      List<String> tokens = seg.split(' ');
      List<String> depts = [];
      List<String> divs = [];
      
      for (var t in tokens) {
        if (t == 'A' || t == 'B' || t == 'C' || t == 'D') {
          divs.add(t);
        } else if (t != year && t != 'Y' && t != 'YEAR' && t != 'TECH' && t != 'FINAL') {
          if (t.isNotEmpty) depts.add(t);
        }
      }

      if (depts.isEmpty && lastDept != null) {
        depts.add(lastDept!);
      } else if (depts.isNotEmpty) {
        lastDept = depts.join('-');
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

      // 1) structured template (Regular / Parallel Groups / Labs) - read by the backend, nothing is guessed
      try {
        final res = await TimetableRepository().parseWorkloadExcel(bytes, file.name);
        if (res['structured'] == true) {
          final list = (res['assignments'] as List)
              .map((e) => TeachingAssignment(
                    facultyName: e['facultyName'] as String,
                    subjectName: e['subjectName'] as String,
                    subjectCode: (e['subjectCode'] ?? '') as String,
                    className: e['className'] as String,
                    batch: (e['batch'] ?? '-') as String,
                    weeklyHours: (e['weeklyHours'] as num).toInt(),
                    type: e['type'] as String,
                    jointGroupId: (e['jointGroupId'] ?? '') as String,
                    blockSize: ((e['blockSize'] ?? 1) as num).toInt(),
                    parallelBatches: e['parallelBatches'] == true,
                  ))
              .toList();
          if (!mounted) return;
          if (list.isEmpty) {
            setState(() {
              _isLoading = false;
              _errorMessage = 'The workload sheet has no valid rows.';
            });
            return;
          }
          context.read<TimetableProvider>().setAssignments(list);
          final warnings = (res['warnings'] as List).map((w) => w.toString()).toList();
          setState(() {
            _selectedFileName = file.name;
            _isLoading = false;
            _errorMessage = warnings.isEmpty ? '' : 'Loaded with ${warnings.length} note(s): ${warnings.take(4).join(' | ')}';
          });
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Loaded ${list.length} assignments (Regular ${res['counts']['Regular']}, Parallel ${res['counts']['Parallel Groups']}, Labs ${res['counts']['Labs']}).'),
              backgroundColor: AppColors.success,
              behavior: SnackBarBehavior.floating,
            ),
          );
          return;
        }
      } catch (e) {
        debugPrint('structured workload parse skipped: $e');
      }

      // 2) legacy printed HOD sheet
      final excel = Excel.decodeBytes(bytes);
      List<_RawRowData> rawRows = [];

      for (final tableName in excel.tables.keys) {
        final sheet = excel.tables[tableName];
        if (sheet == null || sheet.rows.isEmpty) continue;

        final rows = sheet.rows;
        
        int headerRowIdx = 0;
        for (int i = 0; i < rows.length; i++) {
          if (_getCellValue(rows[i], 0).toLowerCase().contains('sr') && 
              _getCellValue(rows[i], 1).toLowerCase().contains('faculty')) {
            headerRowIdx = i;
            break;
          }
        }

        Map<String, int> colMap = {};
        for (int i = 0; i < rows[headerRowIdx].length; i++) {
          String header = _getCellValue(rows[headerRowIdx], i).toLowerCase();
          if (header.contains('faculty')) colMap['faculty'] = i;
          else if (header.contains('class') || header.contains('div')) colMap['class'] = i;
          else if (header.contains('code') && !header.contains('name')) colMap['code'] = i;
          else if (header.contains('course') || header.contains('name')) colMap['name'] = i;
          else if (header.contains('theory')) colMap['theory'] = i;
          else if (header.contains('pract')) colMap['prac'] = i;
        }

        int facultyCol = colMap['faculty'] ?? 1;
        int classCol = colMap['class'] ?? 3;
        int codeCol = colMap['code'] ?? 4;
        int nameCol = colMap['name'] ?? 5;
        int theoryCol = colMap['theory'] ?? 6;
        int pracCol = colMap['prac'] ?? 7;

        String lastFaculty = '';

        for (int i = headerRowIdx + 1; i < rows.length; i++) {
          final row = rows[i];
          
          String faculty = _getCellValue(row, facultyCol);
          if (faculty.isEmpty || faculty == '*' || faculty == 'x') {
            faculty = lastFaculty;
          } else {
            lastFaculty = faculty;
          }

          String rawClass = _getCellValue(row, classCol);
          String rawCode = _getCellValue(row, codeCol);
          String rawName = _getCellValue(row, nameCol);
          String theoryStr = _getCellValue(row, theoryCol);
          String pracStr = _getCellValue(row, pracCol);

          if (faculty.isEmpty && rawClass.isEmpty && rawName.isEmpty) continue;
          if (rawClass.toLowerCase().contains('total') || rawName.toLowerCase().contains('total')) continue;
          // Skip Project Phase as it cannot be scheduled as a regular lecture
          if (rawName.toLowerCase().contains('project phase')) continue;

          List<String> classNames = _extractClasses(rawClass);
          int pracHours = int.tryParse(pracStr) ?? 0;
          int theoryHours = int.tryParse(theoryStr) ?? 0;
          
          rawRows.add(_RawRowData(faculty, rawCode, rawName, theoryHours, pracHours, classNames));
        }
        break;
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

        for (String className in finalClassNames) {
          if (row.pracHours > 0) {
            // Determine number of batches (default 2)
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

            // In college timetables, lab sessions are typically 2 hours per batch.
            // If pracHours is 2, this assignment represents a full 2-hour lab session for a batch.
            // If pracHours >= 4, it represents multiple 2-hour batch sessions taken by this faculty.
            int blockSize = 2;
            int blocks = (row.pracHours >= blockSize) ? (row.pracHours ~/ blockSize) : 1;
            int hoursPerBlock = (row.pracHours >= blockSize) ? blockSize : row.pracHours;

            // Check how many batches for this subject and class already exist in parsedAssignments
            int existingBatches = parsedAssignments
                .where((a) => a.className == className && a.subjectName == row.rawName && a.type == 'Lab')
                .length;

            for (int b = 0; b < blocks; b++) {
              int batchNum = ((existingBatches + b) % numBatches) + 1;
              parsedAssignments.add(TeachingAssignment(
                facultyName: row.faculty,
                subjectName: row.rawName,
                subjectCode: row.rawCode,
                className: className,
                batch: 'Batch $batchNum',
                weeklyHours: hoursPerBlock,
                type: 'Lab',
              ));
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
        _isLoading = false;
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Loaded ${parsedAssignments.length} assignments dynamically!'),
          backgroundColor: AppColors.success,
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
                          labelText: 'Batch Info',
                          hintText: 'All / Batch 1',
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
                final assignment = TeachingAssignment(
                  facultyName: facCtrl.text.trim(),
                  subjectCode: codeCtrl.text.trim().isNotEmpty ? codeCtrl.text.trim() : subCtrl.text.trim().substring(0, subCtrl.text.trim().length.clamp(0, 6)).toUpperCase(),
                  subjectName: subCtrl.text.trim(),
                  className: classCtrl.text.trim().toUpperCase(),
                  type: selectedType,
                  weeklyHours: hrs,
                  batch: batchCtrl.text.trim().isNotEmpty ? batchCtrl.text.trim() : (selectedType == 'Lab' ? 'Batch 1' : 'All'),
                );

                context.read<TimetableProvider>().addAssignment(assignment);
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
            tooltip: 'New Department (clear previous data)',
            icon: const Icon(Icons.domain_add_outlined),
            onPressed: _startNewDepartment,
          ),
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