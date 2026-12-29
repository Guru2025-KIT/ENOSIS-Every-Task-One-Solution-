import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../../../core/auth/auth_session.dart';
import '../../../../core/institution/institution_info.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../core/utils/responsive.dart';
import '../../data/copo_pdf_service.dart';
import '../../data/copo_number_format.dart';
import '../../data/copo_repository.dart';
import '../../data/copo_spreadsheet_service.dart';
import '../widgets/copo_matrix_grid.dart';

class CopoWorkbenchScreen extends StatefulWidget {
  final bool initialMappingStarted;

  const CopoWorkbenchScreen({
    super.key,
    this.initialMappingStarted = true,
  });

  @override
  State<CopoWorkbenchScreen> createState() => _CopoWorkbenchScreenState();
}

class _CopoWorkbenchScreenState extends State<CopoWorkbenchScreen>
    with SingleTickerProviderStateMixin {
  final _repository = CopoRepository();
  late TabController _tabController;

  int _selectedIseIndex = 0; // 0 for ISE1, 1 for ISE2
  int _selectedExamIndex = 0; // 0 for MSE, 1 for ESE
  bool _isProcessing = false;
  CopoAttainmentReport? _cachedReport;

  // Year, Semester & Course Selection State
  late bool _hasStartedMapping;
  String _selectedSemester = '';
  CourseInfo _selectedCourse = const CourseInfo(
      code: '', name: 'No subject selected', year: '', semester: '');
  List<CourseInfo> _facultyAssignedCourses = [];
  CourseCatalog? _catalog;
  Map<String, double> _progressByCode = {};
  bool _isLoadingCourses = true;
  bool _isOpening = false;
  // Setup (rules) form, validation and manual-entry state
  Map<String, TextEditingController>? _sc;
  Map<String, bool> _sOn = {};
  String? _setupError;
  int _lastTabIndex = 0;
  bool _reverting = false;
  bool _alertOpen = false;
  int _marksEpoch = 0; // bumps whenever marks change from outside the text boxes
  final Map<String, String> _surveyErrors = {};
  final Set<String> _cellErrors = {};

  static const List<String> _romanOrder = [
    'I', 'II', 'III', 'IV', 'V', 'VI', 'VII', 'VIII'
  ];

  static int _semesterNo(String sem) {
    final last = sem.trim().split(' ').last.toUpperCase();
    final idx = _romanOrder.indexOf(last);
    if (idx >= 0) return idx + 1;
    return int.tryParse(last) ?? 99;
  }

  /// Semesters that really have subjects (from the workload), in order.
  List<String> get _availableSemesters {
    final sems = _facultyAssignedCourses.map((c) => c.semester).toSet().toList();
    sems.sort((a, b) => _semesterNo(a).compareTo(_semesterNo(b)));
    return sems;
  }

  List<CourseInfo> get _availableCourses => _facultyAssignedCourses
      .where((c) => c.semester == _selectedSemester)
      .toList();

  String get _departmentLine {
    final d = _repository.master.department.trim();
    return d.isNotEmpty ? d : _repository.defaultDepartment.trim();
  }

  /// Picks a subject on the course-selection page (nothing is opened yet).
  void _onPortalSemester(String sem) {
    setState(() {
      _selectedSemester = sem;
      if (_selectedCourse.semester != sem) {
        final list = _availableCourses;
        _selectedCourse = list.isNotEmpty
            ? list.first
            : const CourseInfo(
                code: '', name: 'No subject selected', year: '', semester: '');
      }
    });
  }

  void _onPortalCourse(CourseInfo c) => setState(() => _selectedCourse = c);

  /// Opens [course]: saves the previous one, loads what was saved earlier for this one.
  Future<void> _switchToCourse(CourseInfo course) async {
    setState(() {
      _selectedCourse = course;
      _selectedSemester = course.semester;
      _repository.selectCourse(course);
      _refreshReport();
    });
    _sc = null;
    _surveyErrors.clear();
    _cellErrors.clear();
    final loaded = await _repository.loadSaved();
    if (!mounted) return;
    _sc = null;
    _marksEpoch++;
    if (loaded) {
      setState(_refreshReport);
      _toast('Opened your saved work for ${course.code}.');
    }
    _loadProgress();
  }

  void _onSemesterChanged(String newSem) {
    final list =
        _facultyAssignedCourses.where((c) => c.semester == newSem).toList();
    if (list.isEmpty) return;
    _switchToCourse(list.first);
  }

  void _onCourseChanged(CourseInfo newCourse) => _switchToCourse(newCourse);

  void _toast(String msg, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: error ? AppColors.error : AppColors.success,
      behavior: SnackBarBehavior.floating,
    ));
  }

  static const List<String> _stepNames = [
    'Master Matrix',
    'Roll Call',
    'ISE 1',
    'MSE',
    'ISE 2',
    'ESE',
    'Exit Survey',
    'Attainment Report',
  ];

  void _goToTab(int index) {
    if (index >= 0 && index < 8) {
      _tabController.animateTo(index);
    }
  }

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 8, vsync: this);
    _tabController.addListener(_onTabChanged);
    _repository.ensureInitialized();
    final active = _repository.activeCourse;
    _hasStartedMapping = widget.initialMappingStarted && active != null;
    if (active != null) {
      _selectedCourse = active;
      _selectedSemester = active.semester;
    }
    _cachedReport = _repository.calculateLocalReport();
    _loadCatalog();
  }

  void _resetTabs() {
    _reverting = true;
    _lastTabIndex = 0;
    if (_tabController.index != 0) _tabController.index = 0;
    WidgetsBinding.instance.addPostFrameCallback((_) => _reverting = false);
  }

  void _onTabChanged() {
    if (!mounted) return;
    if (_reverting) {
      setState(() {});
      return;
    }
    _flushRecalc();
    final idx = _tabController.index;
    if (idx > _lastTabIndex && _hasStartedMapping && _repository.setupLocked) {
      for (int step = _lastTabIndex; step < idx; step++) {
        final problem = _stepProblem(step);
        if (problem != null) {
          _reverting = true;
          _tabController.index = step;
          _lastTabIndex = step;
          WidgetsBinding.instance
              .addPostFrameCallback((_) => _reverting = false);
          setState(() {});
          _showAlert(problem.$1, problem.$2);
          return;
        }
      }
    }
    _lastTabIndex = idx;
    setState(() {});
  }

  Future<void> _loadCatalog() async {
    // Show the last known list at once; the fresh one replaces it when it arrives.
    final cached = CopoRepository.cachedCatalog;
    if (cached != null && _isLoadingCourses) {
      setState(() {
        _catalog = cached;
        _facultyAssignedCourses = cached.courses;
        _isLoadingCourses = false;
        final sems = _availableSemesters;
        if (!sems.contains(_selectedSemester)) {
          _selectedSemester = sems.isNotEmpty ? sems.first : '';
        }
      });
    }
    final catalog = await _repository.fetchCourseCatalog();
    if (!mounted) return;
    setState(() {
      _catalog = catalog;
      _facultyAssignedCourses = catalog.courses;
      _isLoadingCourses = false;
      final sems = _availableSemesters;
      if (!sems.contains(_selectedSemester)) {
        _selectedSemester = sems.isNotEmpty ? sems.first : '';
      }
      if (_selectedCourse.code.isEmpty) {
        final list = _availableCourses;
        if (list.isNotEmpty) _selectedCourse = list.first;
      }
    });
    _loadProgress();
  }

  Future<void> _loadProgress() async {
    final list = await _repository.fetchCourseProgress();
    if (!mounted) return;
    setState(() {
      _progressByCode = {for (final p in list) p.courseCode: p.progress};
    });
  }

  @override
  void dispose() {
    _recalcTimer?.cancel();
    _repository.saveNow(); // flush anything not yet saved
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    super.dispose();
  }

  /// Recalculate the report only (nothing changed that needs saving).
  void _refreshReport() {
    setState(() {
      _repository.syncRosterWithExams();
      _cachedReport = _repository.calculateLocalReport();
    });
  }

  /// Recalculate after the faculty changed something, and save it.
  void _recalculate() {
    _recalcTimer?.cancel();
    _recalcTimer = null;
    _refreshReport();
    _repository.scheduleSave();
  }

  Timer? _recalcTimer;

  /// For typing: the marks are stored at once, but the whole report is rebuilt only when the
  /// faculty pauses (so typing in a 244-student sheet stays smooth).
  void _recalculateSoon() {
    _repository.scheduleSave();
    _recalcTimer?.cancel();
    _recalcTimer = Timer(const Duration(milliseconds: 500), () {
      _recalcTimer = null;
      if (mounted) _recalculate();
    });
  }

  /// Makes sure a pending (typing) recalculation has happened before the report is used.
  void _flushRecalc() {
    if (_recalcTimer != null) _recalculate();
  }

  void _resetToSample() {
    setState(() {
      _repository.initializeWithSampleData();
      _recalculate();
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content:
            Text('Loaded standard DBE sample course dataset with 30 students.'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _syncSliIndirectData() async {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Syncing Indirect CO Attainment from SLI Module...'),
        duration: Duration(seconds: 1),
      ),
    );
    await _repository.fetchSliIndirectAttainment(_selectedCourse.code);
    setState(() {
      _recalculate();
    });
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'Successfully synced SLI student responses into COPO Indirect Attainment!'),
          backgroundColor: AppColors.success,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  // ─── FILE PICKER & EXTRACTION HANDLERS ──────────────────────────────────────

  Future<void> _showUploadErrors(String fileName, List<String> problems) {
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(children: [
          Icon(Icons.error_outline, color: AppColors.error),
          SizedBox(width: 8),
          Expanded(child: Text('This file cannot be used')),
        ]),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(fileName,
                    style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        color: AppColors.textSecondary,
                        fontSize: 12)),
                const SizedBox(height: 10),
                for (final p in problems)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('• '),
                        Expanded(child: Text(p)),
                      ],
                    ),
                  ),
                const SizedBox(height: 8),
                const Text(
                    'Nothing was imported. Fix the file (or download the template from this page) and upload again.',
                    style: TextStyle(
                        fontSize: 12.5, color: AppColors.textSecondary)),
              ],
            ),
          ),
        ),
        actions: [
          ElevatedButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('OK')),
        ],
      ),
    );
  }

  Future<void> _handleUploadIseMarks(IseExamData exam) async {
    if (_repository.roster.isEmpty) {
      await _showAlert('Add students first',
          'Add the students in Roll Call before uploading marks, so the marks can be matched to roll numbers.');
      return;
    }
    setState(() => _isProcessing = true);
    try {
      final result = await CopoSpreadsheetService.pickAndParseMarksSheet();
      if (result == null) return; // cancelled
      final problems = CopoSpreadsheetService.checkSingleMarks(
          result, _repository.roster, exam.maxMarks, _examLabel(exam.examType));
      if (problems.isNotEmpty) {
        if (mounted) await _showUploadErrors(result.fileName, problems);
        return;
      }
      _repository.absorbSheetDetails(result.details);
      int matched = 0;
      for (final parsed in result.rows) {
        final idx = exam.scores.indexWhere((s) =>
            s.rollNo.trim().toLowerCase() == parsed.rollNo.trim().toLowerCase());
        if (idx != -1) {
          exam.scores[idx].marks = parsed.singleMark;
          matched++;
        }
      }
      _cellErrors.removeWhere((k) => k.startsWith('${exam.examType}|'));
      _marksEpoch++;
      _recalculate();
      final blanks = exam.scores.where((s) => s.marks == null).length;
      _toast(blanks == 0
          ? 'Marks of $matched students added to ${_examLabel(exam.examType)}.'
          : 'Marks of $matched students added. $blanks student(s) have no marks yet (treated as absent).');
    } catch (e) {
      _toast('Could not read the file: $e', error: true);
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  /// Makes the exam's question list match the uploaded sheet: adds the questions the sheet has,
  /// takes each question's maximum marks and CO from the sheet when it states them, and drops
  /// default questions that the sheet does not have (only when no marks were typed for them).
  /// Returns short notes for the faculty.
  List<String> _syncQuestionsWithSheet(QuestionWiseExamData exam, ParsedSpreadsheetResult sheet) {
    final notes = <String>[];
    final added = <String>[];
    final needCo = <String>[];
    final coIds = _repository.coIds;

    double observedMax(String qid) {
      double m = 0;
      for (final r in sheet.rows) {
        final v = r.questionMarks[qid];
        if (v != null && v > m) m = v;
      }
      return m;
    }

    final updated = <QuestionConfig>[];
    for (final qid in sheet.detectedQuestions) {
      final info = sheet.questionInfo[qid];
      final existing = exam.questions.where((q) => q.questionId == qid).toList();
      final q = existing.isNotEmpty
          ? existing.first
          : QuestionConfig(questionId: qid, coTag: '', maxMarks: 0);
      if (existing.isEmpty) added.add(qid);
      // CO from the sheet (only if the course really has that CO)
      if (info?.coTag != null && coIds.contains(info!.coTag)) {
        q.coTag = info.coTag!;
      } else if (info?.coTag != null) {
        notes.add('${info!.coTag} (for $qid) does not exist in this course.');
      }
      // Maximum marks from the sheet, else keep the set value, else the highest mark seen
      if (info?.maxMarks != null) {
        q.maxMarks = info!.maxMarks!;
      } else if (existing.isEmpty || q.maxMarks <= 0) {
        final seen = observedMax(qid);
        q.maxMarks = seen > 0 ? seen.ceilToDouble() : 10;
        notes.add('The sheet does not give the maximum marks of $qid; ${_fmtNum(q.maxMarks)} was used (change it if needed).');
      }
      if (q.coTag.isEmpty) needCo.add(qid);
      updated.add(q);
    }
    // default questions that are not in the sheet
    for (final q in exam.questions) {
      if (sheet.detectedQuestions.contains(q.questionId)) continue;
      final hasMarks = exam.studentScores.any((s) => s.scores[q.questionId] != null);
      if (hasMarks) {
        updated.add(q);
      }
    }
    final before = exam.questions.length;
    exam.questions
      ..clear()
      ..addAll(updated);
    if (added.isNotEmpty) {
      notes.insert(0, '${added.length} new question(s) created from the sheet: ${added.join(', ')}.');
    } else if (before != updated.length) {
      notes.insert(0, 'Questions now match the sheet (${updated.length}).');
    }
    if (needCo.isNotEmpty) {
      notes.add('Map the CO for ${needCo.join(', ')}.');
    }
    return notes;
  }

  Future<void> _handleUploadQuestionWiseMarks(QuestionWiseExamData exam) async {
    if (_repository.roster.isEmpty) {
      await _showAlert('Add students first',
          'Add the students in Roll Call before uploading marks, so the marks can be matched to roll numbers.');
      return;
    }
    setState(() => _isProcessing = true);
    try {
      final result = await CopoSpreadsheetService.pickAndParseMarksSheet();
      if (result == null) return;
      // The sheet is read first; the questions, their maximum marks and COs follow the sheet.
      // Nothing is changed when the sheet itself is unusable.
      final pre = CopoSpreadsheetService.checkQuestionMarks(
          result, exam.questions, _repository.roster, _examLabel(exam.examType));
      if (pre.isNotEmpty) {
        if (mounted) await _showUploadErrors(result.fileName, pre);
        return;
      }
      final snapshot = [
        for (final q in exam.questions)
          QuestionConfig(questionId: q.questionId, coTag: q.coTag, maxMarks: q.maxMarks, text: q.text)
      ];
      final notes = _syncQuestionsWithSheet(exam, result);
      final problems = CopoSpreadsheetService.checkQuestionMarks(
          result, exam.questions, _repository.roster, _examLabel(exam.examType));
      if (problems.isNotEmpty) {
        exam.questions
          ..clear()
          ..addAll(snapshot); // the sheet is rejected, so the question list stays as it was
        if (mounted) await _showUploadErrors(result.fileName, problems);
        return;
      }
      _repository.absorbSheetDetails(result.details);
      int matched = 0;
      for (final parsed in result.rows) {
        final sc = _scoreFor(exam, parsed.rollNo);
        for (final q in exam.questions) {
          if (parsed.questionMarks.containsKey(q.questionId)) {
            sc.scores[q.questionId] = parsed.questionMarks[q.questionId];
          }
        }
        matched++;
      }
      _cellErrors.removeWhere((k) => k.startsWith('${exam.examType}|'));
      _marksEpoch++;
      _recalculate();
      _toast('Question marks of $matched students added to ${_examLabel(exam.examType)}.${notes.isEmpty ? '' : ' ${notes.join(' ')}'}');
    } catch (e) {
      _toast('Could not read the file: $e', error: true);
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  Future<void> _handleUploadRoster() async {
    setState(() => _isProcessing = true);
    try {
      final result = await CopoSpreadsheetService.pickAndParseMarksSheet();
      if (result == null) return;
      final problems = CopoSpreadsheetService.checkRoster(result);
      if (problems.isNotEmpty) {
        if (mounted) await _showUploadErrors(result.fileName, problems);
        return;
      }
      _repository.absorbSheetDetails(result.details);
      final newRoster = <StudentRosterItem>[];
      for (int i = 0; i < result.rows.length; i++) {
        final row = result.rows[i];
        newRoster.add(StudentRosterItem(
          srNo: i + 1,
          rollNo: row.rollNo,
          name: row.name,
          prn: row.prn,
        ));
      }
      setState(() {
        _repository.roster = newRoster;
        _marksEpoch++;
        _recalculate();
      });
      _toast('Imported ${newRoster.length} students into Roll Call.');
    } catch (e) {
      _toast('Roster import error: $e', error: true);
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  // ─── VALIDATION: what must be done before the next step ─────────────────────

  static String _examLabel(String e) =>
      e == 'ISE1' ? 'ISE 1' : (e == 'ISE2' ? 'ISE 2' : e);

  Future<void> _showAlert(String title, String message) async {
    if (!mounted || _alertOpen) return;
    _alertOpen = true;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(children: [
          const Icon(Icons.warning_amber_rounded, color: AppColors.warning),
          const SizedBox(width: 8),
          Expanded(child: Text(title)),
        ]),
        content: SizedBox(width: 420, child: Text(message)),
        actions: [
          ElevatedButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('OK')),
        ],
      ),
    );
    _alertOpen = false;
  }

  /// Returns (title, message) when [step] is not complete, otherwise null.
  (String, String)? _stepProblem(int step) {
    final r = _repository;
    switch (step) {
      case 0:
        if (!r.matrix.any((row) => row.any((v) => v > 0))) {
          return (
            'Fill the CO-PO matrix',
            'Enter at least one CO-PO/PSO correlation (1, 2 or 3) before moving on.'
          );
        }
        return null;
      case 1:
        if (r.roster.isEmpty) {
          return (
            'Add the students',
            'Add the students of this class in Roll Call (type them or upload the list) before entering marks.'
          );
        }
        return null;
      case 2:
        return _iseProblem(r.ise1);
      case 3:
        return _questionProblem(r.mse);
      case 4:
        return _iseProblem(r.ise2);
      case 5:
        return _questionProblem(r.ese);
      case 6:
        return _surveyProblem();
    }
    return null;
  }

  (String, String)? _iseProblem(IseExamData e) {
    final r = _repository;
    if (!r.isExamConducted(e.examType)) return null;
    final label = _examLabel(e.examType);
    if (e.mappedCos.isEmpty) {
      return (
        'Map the CO',
        'Map the CO: choose which Course Outcome(s) $label tests before you continue.'
      );
    }
    if (_cellErrors.any((k) => k.startsWith('${e.examType}|'))) {
      return (
        'Check the marks',
        'Some marks of $label are not valid (marked in red). Correct them first.'
      );
    }
    if (!e.scores.any((s) => s.marks != null)) {
      return (
        'Marks of $label are missing',
        'No marks have been added for $label. Type the marks next to each student or upload the sheet.\n\nIf $label was not conducted, open Rules and use "Reset setup" to switch it off.'
      );
    }
    return null;
  }

  (String, String)? _questionProblem(QuestionWiseExamData e) {
    final r = _repository;
    if (!r.isExamConducted(e.examType)) return null;
    final label = _examLabel(e.examType);
    if (e.questions.isEmpty) {
      return ('Add questions', 'Add the questions of $label and map each one to a CO.');
    }
    final unmapped =
        e.questions.where((q) => q.coTag.isEmpty).map((q) => q.questionId).toList();
    if (unmapped.isNotEmpty) {
      return (
        'Map the CO',
        'Map the CO for ${unmapped.join(', ')} of $label before you continue. Every question must belong to a Course Outcome.'
      );
    }
    if (_cellErrors.any((k) => k.startsWith('${e.examType}|'))) {
      return (
        'Check the marks',
        'Some marks of $label are not valid (marked in red). Correct them first.'
      );
    }
    final noMarks = e.questions.where((q) {
      return !e.studentScores
          .any((s) => s.scores[q.questionId] != null);
    }).map((q) => q.questionId).toList();
    if (noMarks.length == e.questions.length) {
      return (
        'Marks of $label are missing',
        'No marks have been added for $label. Type the marks next to each student or upload the sheet.\n\nIf $label was not conducted, open Rules and use "Reset setup" to switch it off.'
      );
    }
    if (noMarks.isNotEmpty) {
      return (
        'Marks missing for ${noMarks.join(', ')}',
        'No student has marks for ${noMarks.join(', ')} in $label. Add the marks, or remove the question if it was not asked.'
      );
    }
    return null;
  }

  (String, String)? _surveyProblem() {
    final r = _repository;
    if (r.config.indirectWeightPercent <= 0) return null;
    if (_surveyErrors.isNotEmpty) {
      return (
        'Check the survey numbers',
        'Some survey numbers (in red) are more than the number of students. Correct them first.'
      );
    }
    final empty = r.surveyResponses
        .where((x) => x.stronglyAgree3 + x.agree2 + x.neutral1 == 0)
        .map((x) => x.coId)
        .toList();
    if (empty.isNotEmpty) {
      return (
        'Exit survey is incomplete',
        'Enter the exit-survey numbers for ${empty.join(', ')}.\n\nIf you did not take a survey, open Rules and use "Reset setup" to set the Indirect weight to 0%.'
      );
    }
    return null;
  }

  // ─── FACULTY COURSE SELECTION PORTAL (STEP 1: YEAR -> STEP 2: SEMESTER -> STEP 3: COURSE) ───

  Widget _buildCourseSelectionPortal() {
    final semesters = _availableSemesters;
    final courses = _availableCourses;
    final catalog = _catalog;
    final dept = _repository.defaultDepartment.trim();
    final isMobile = Responsive.isMobile(context);

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        // Shown as a tab inside the main shell (a Scaffold already exists above) -> the shell header covers the status bar.
        primary: Scaffold.maybeOf(context) == null,
        backgroundColor: AppColors.primary,
        foregroundColor: Colors.white,
        elevation: 1,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('CO-PO Attainment',
                style: AppTypography.h3.copyWith(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 16)),
            if (dept.isNotEmpty)
              Text(dept,
                  style: AppTypography.caption.copyWith(
                      color: Colors.white.withValues(alpha: 0.85),
                      fontSize: 11.5),
                  overflow: TextOverflow.ellipsis),
          ],
        ),
        actions: [
          TextButton.icon(
            style: TextButton.styleFrom(foregroundColor: Colors.white),
            icon: const Icon(Icons.add, size: 18),
            label: Text(isMobile ? 'Add' : 'Add subject'),
            onPressed: _showAddSubjectDialog,
          ),
          IconButton(
            tooltip: 'Reload subjects from the workload',
            icon: const Icon(Icons.refresh, size: 20),
            onPressed: () {
              setState(() => _isLoadingCourses = true);
              _loadCatalog();
            },
          ),
          PopupMenuButton<String>(
            tooltip: 'More',
            icon: const Icon(Icons.more_vert, size: 20),
            onSelected: (v) {
              if (v == 'demo') {
                _resetToSample();
                setState(() {
                  _selectedCourse = const CourseInfo(
                      code: 'CS201',
                      name: 'Data Structures & Algorithms (demo)',
                      year: 'S.Y. B.Tech',
                      semester: 'Semester IV');
                  _hasStartedMapping = true;
                });
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                  value: 'demo', child: Text('Try with demo marks (not saved)')),
            ],
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: SafeArea(
        child: _isLoadingCourses
            ? const Center(
                child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(),
                      SizedBox(height: 14),
                      Text('Loading your subjects…'),
                    ]))
            : SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1000),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Choose a subject',
                            style: AppTypography.h2
                                .copyWith(fontWeight: FontWeight.bold)),
                        const SizedBox(height: 6),
                        Text(
                          catalog != null && catalog.isAdmin
                              ? 'All subjects in the workload, grouped by semester.'
                              : 'Your subjects from the workload sheet, grouped by semester. Your work is saved automatically and opens again where you left it.',
                          style: AppTypography.bodySecondary,
                        ),
                        const SizedBox(height: 16),
                        if (catalog != null && catalog.offline)
                          _buildNotice(
                            icon: Icons.cloud_off_outlined,
                            text:
                                'Could not reach the server, so this is the built-in subject list and nothing can be saved right now. Check your connection and press reload.',
                          ),
                        if (courses.isEmpty && semesters.isEmpty)
                          _buildEmptyCourses()
                        else ...[
                          _buildSemesterChips(semesters),
                          const SizedBox(height: 20),
                          _buildSubjectCards(courses),
                          const SizedBox(height: 24),
                          _buildStartMappingCard(),
                        ],
                        const SizedBox(height: 40),
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }

  Widget _buildNotice({required IconData icon, required String text}) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.warningLight,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.warning.withValues(alpha: 0.5)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: AppColors.textSecondary),
          const SizedBox(width: 10),
          Expanded(
              child: Text(text,
                  style: const TextStyle(
                      fontSize: 12.5, color: AppColors.textPrimary))),
        ],
      ),
    );
  }

  Widget _buildEmptyCourses() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(28),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        children: [
          const Icon(Icons.menu_book_outlined,
              size: 40, color: AppColors.textTertiary),
          const SizedBox(height: 12),
          Text('No subjects in your workload yet',
              style: AppTypography.h3.copyWith(fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          const Text(
            'Subjects appear here once the workload sheet is uploaded and assigned to you. You can also add a subject yourself and start right away.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
          ),
          const SizedBox(height: 16),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.secondary,
                foregroundColor: Colors.white),
            icon: const Icon(Icons.add, size: 18),
            label: const Text('Add a subject'),
            onPressed: _showAddSubjectDialog,
          ),
        ],
      ),
    );
  }

  Widget _buildSemesterChips(List<String> semesters) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Semester',
            style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: AppColors.textPrimary)),
        const SizedBox(height: 8),
        Wrap(
          spacing: 10,
          runSpacing: 8,
          children: semesters.map((sem) {
            final isSelected = _selectedSemester == sem;
            final inSem =
                _facultyAssignedCourses.where((c) => c.semester == sem).toList();
            final yearName = inSem.isNotEmpty ? inSem.first.year : '';
            return ChoiceChip(
              label: Text(
                '$sem${yearName.isNotEmpty ? ' · $yearName' : ''} (${inSem.length})',
                style: TextStyle(
                  fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                  color: isSelected ? Colors.white : AppColors.textPrimary,
                ),
              ),
              selected: isSelected,
              selectedColor: AppColors.primary,
              backgroundColor: AppColors.surface,
              side: BorderSide(
                  color: isSelected ? AppColors.primary : AppColors.border),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              onSelected: (_) => _onPortalSemester(sem),
            );
          }).toList(),
        ),
      ],
    );
  }

  Widget _buildSubjectCards(List<CourseInfo> courses) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Subjects in $_selectedSemester (${courses.length})',
          style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.bold,
              color: AppColors.textPrimary),
        ),
        const SizedBox(height: 8),
        LayoutBuilder(
          builder: (context, constraints) {
            final cardWidth = constraints.maxWidth > 700
                ? (constraints.maxWidth - 12) / 2
                : constraints.maxWidth;
            return Wrap(
              spacing: 12,
              runSpacing: 12,
              children: courses.map((course) {
                final isSelected = _selectedCourse.code == course.code &&
                    _selectedCourse.semester == course.semester;
                final progress = _progressByCode[course.code];
                return SizedBox(
                  width: cardWidth,
                  child: InkWell(
                    onTap: () => _onPortalCourse(course),
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: isSelected
                            ? AppColors.secondary.withValues(alpha: 0.06)
                            : AppColors.surface,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color:
                              isSelected ? AppColors.secondary : AppColors.border,
                          width: isSelected ? 2 : 1,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? AppColors.secondary
                                      : AppColors.primarySoft,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(course.code,
                                    style: TextStyle(
                                      color: isSelected
                                          ? Colors.white
                                          : AppColors.primary,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 11,
                                    )),
                              ),
                              if (course.isCustom) ...[
                                const SizedBox(width: 8),
                                const Text('Added by you',
                                    style: TextStyle(
                                        fontSize: 11,
                                        color: AppColors.textSecondary)),
                              ],
                              const Spacer(),
                              if (course.isCustom && course.id != null)
                                IconButton(
                                  tooltip: 'Remove this subject',
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.delete_outline,
                                      size: 18, color: AppColors.textSecondary),
                                  onPressed: () => _confirmDeleteCustom(course),
                                ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Text(course.name,
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 14.5,
                                color: isSelected
                                    ? AppColors.primary
                                    : AppColors.textPrimary,
                              )),
                          const SizedBox(height: 4),
                          Text(
                            [
                              if (course.divisions.isNotEmpty)
                                'Classes: ${course.divisions.join(', ')}',
                              '${course.cos.length} course outcomes',
                            ].join(' · '),
                            style: const TextStyle(
                                fontSize: 11.5, color: AppColors.textSecondary),
                          ),
                          if (progress != null) ...[
                            const SizedBox(height: 8),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(3),
                              child: LinearProgressIndicator(
                                value: progress.clamp(0.0, 1.0),
                                minHeight: 5,
                                backgroundColor: AppColors.surfaceVariant,
                                color: AppColors.success,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Saved work · ${(progress * 100).round()}% filled in',
                              style: const TextStyle(
                                  fontSize: 11, color: AppColors.textSecondary),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                );
              }).toList(),
            );
          },
        ),
      ],
    );
  }

  Future<void> _confirmDeleteCustom(CourseInfo course) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove this subject?'),
        content: Text(
            '${course.name} will be removed from your list. Marks you already saved for it stay on the server.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Remove')),
        ],
      ),
    );
    if (ok != true || course.id == null) return;
    final err = await _repository.deleteCustomCourse(course.id!);
    if (!mounted) return;
    if (err != null) {
      _toast(err, error: true);
      return;
    }
    setState(() {
      _facultyAssignedCourses =
          _facultyAssignedCourses.where((c) => c.id != course.id).toList();
      if (_selectedCourse.id == course.id) {
        final list = _availableCourses;
        _selectedCourse = list.isNotEmpty
            ? list.first
            : const CourseInfo(
                code: '', name: 'No subject selected', year: '', semester: '');
      }
    });
  }

  Widget _buildStartMappingCard() {
    final c = _selectedCourse;
    final hasCourse = c.code.isNotEmpty;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(hasCourse ? '${c.code} · ${c.name}' : 'Pick a subject above',
              style: AppTypography.h3.copyWith(fontWeight: FontWeight.bold)),
          if (hasCourse) ...[
            const SizedBox(height: 2),
            Text('${c.year} · ${c.semester}',
                style: const TextStyle(
                    color: AppColors.textSecondary, fontSize: 12.5)),
            const SizedBox(height: 12),
            const Text('Course outcomes',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5)),
            const SizedBox(height: 6),
            ...c.cos.map((co) => Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(co,
                      style: const TextStyle(
                          fontSize: 12, color: AppColors.textSecondary)),
                )),
            const SizedBox(height: 4),
            const Text(
              'You can add, remove or reword course outcomes in Step 1.',
              style: TextStyle(fontSize: 11.5, color: AppColors.textTertiary),
            ),
          ],
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            height: 48,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.secondary,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10)),
              ),
              icon: _isOpening
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white))
                  : const Icon(Icons.arrow_forward_rounded, size: 20),
              label: Text(
                hasCourse ? 'Open ${c.code}' : 'Open',
                style:
                    const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
              ),
              onPressed: (!hasCourse || _isOpening)
                  ? null
                  : () async {
                      setState(() => _isOpening = true);
                      await _switchToCourse(_selectedCourse);
                      if (!mounted) return;
                      setState(() {
                        _isOpening = false;
                        _hasStartedMapping = true;
                        _tabController.index = 0;
                      });
                    },
            ),
          ),
        ],
      ),
    );
  }

  // ─── ADD A SUBJECT (not in the workload) ────────────────────────────────────

  Future<void> _showAddSubjectDialog() async {
    const years = ['F.Y. B.Tech', 'S.Y. B.Tech', 'T.Y. B.Tech', 'Final Year B.Tech'];
    const categories = [
      'Program Core', 'Basic Sciences', 'Engineering Science',
      'Elective', 'Lab', 'Project'
    ];
    final nameCtl = TextEditingController();
    final codeCtl = TextEditingController();
    final coCtls = <TextEditingController>[
      for (int i = 0; i < 5; i++) TextEditingController()
    ];
    int year = 2;
    int sem = 3;
    String category = 'Program Core';
    int credits = 3;
    String? error;
    bool saving = false;

    final added = await showDialog<CourseInfo>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) {
          return AlertDialog(
            title: const Text('Add a subject'),
            content: SizedBox(
              width: 540,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Use this for a subject that is not in your workload sheet. It is added to your own list only.',
                      style: TextStyle(
                          fontSize: 12.5, color: AppColors.textSecondary),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: nameCtl,
                      decoration: const InputDecoration(
                          labelText: 'Subject name',
                          border: OutlineInputBorder()),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: codeCtl,
                      decoration: const InputDecoration(
                          labelText: 'Course code (optional)',
                          border: OutlineInputBorder()),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: DropdownButtonFormField<int>(
                            value: year,
                            decoration: const InputDecoration(
                                labelText: 'Year', border: OutlineInputBorder()),
                            items: [
                              for (int i = 1; i <= 4; i++)
                                DropdownMenuItem(
                                    value: i, child: Text(years[i - 1])),
                            ],
                            onChanged: (v) {
                              if (v == null) return;
                              setDlg(() {
                                year = v;
                                sem = v * 2 - 1;
                              });
                            },
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: DropdownButtonFormField<int>(
                            value: sem,
                            decoration: const InputDecoration(
                                labelText: 'Semester',
                                border: OutlineInputBorder()),
                            items: [
                              for (final n in [year * 2 - 1, year * 2])
                                DropdownMenuItem(
                                    value: n,
                                    child: Text('Semester ${_romanOrder[n - 1]}')),
                            ],
                            onChanged: (v) {
                              if (v != null) setDlg(() => sem = v);
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: DropdownButtonFormField<String>(
                            value: category,
                            decoration: const InputDecoration(
                                labelText: 'Category',
                                border: OutlineInputBorder()),
                            items: categories
                                .map((c) =>
                                    DropdownMenuItem(value: c, child: Text(c)))
                                .toList(),
                            onChanged: (v) {
                              if (v != null) setDlg(() => category = v);
                            },
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: DropdownButtonFormField<int>(
                            value: credits,
                            decoration: const InputDecoration(
                                labelText: 'Credits',
                                border: OutlineInputBorder()),
                            items: [
                              for (int i = 0; i <= 6; i++)
                                DropdownMenuItem(value: i, child: Text('$i')),
                            ],
                            onChanged: (v) {
                              if (v != null) setDlg(() => credits = v);
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Course outcomes (${coCtls.length})',
                            style: const TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 13),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Remove last outcome',
                          icon: const Icon(Icons.remove_circle_outline),
                          onPressed: coCtls.length <= 1
                              ? null
                              : () => setDlg(() => coCtls.removeLast()),
                        ),
                        IconButton(
                          tooltip: 'Add an outcome',
                          icon: const Icon(Icons.add_circle_outline),
                          onPressed: coCtls.length >= 10
                              ? null
                              : () => setDlg(
                                  () => coCtls.add(TextEditingController())),
                        ),
                      ],
                    ),
                    for (int i = 0; i < coCtls.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: TextField(
                          controller: coCtls[i],
                          decoration: InputDecoration(
                            labelText: 'CO${i + 1}',
                            hintText: 'e.g. Apply the concept to solve problems',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                    if (error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(error!,
                            style: const TextStyle(
                                color: AppColors.error, fontSize: 12.5)),
                      ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: saving ? null : () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.secondary,
                    foregroundColor: Colors.white),
                onPressed: saving
                    ? null
                    : () async {
                        final name = nameCtl.text.trim();
                        final cos = <String>[];
                        for (int i = 0; i < coCtls.length; i++) {
                          final t = coCtls[i].text.trim();
                          if (t.isNotEmpty) cos.add('CO${cos.length + 1}: $t');
                        }
                        if (name.length < 2) {
                          setDlg(() => error = 'Enter the subject name.');
                          return;
                        }
                        if (cos.isEmpty) {
                          setDlg(() =>
                              error = 'Write at least one course outcome.');
                          return;
                        }
                        setDlg(() {
                          error = null;
                          saving = true;
                        });
                        final (course, err) = await _repository.addCustomCourse(
                          name: name,
                          code: codeCtl.text,
                          year: year,
                          semesterNumber: sem,
                          category: category,
                          credits: credits,
                          coDescriptions: cos,
                        );
                        if (!ctx.mounted) return;
                        if (course == null) {
                          setDlg(() {
                            error = err;
                            saving = false;
                          });
                          return;
                        }
                        Navigator.pop(ctx, course);
                      },
                child: Text(saving ? 'Adding…' : 'Add subject'),
              ),
            ],
          );
        },
      ),
    );

    if (added != null && mounted) {
      setState(() {
        _facultyAssignedCourses = [..._facultyAssignedCourses, added];
        _selectedSemester = added.semester;
        _selectedCourse = added;
      });
      _toast('${added.name} added. Press Open to start.');
    }
  }

  // ─── EXAM WEIGHTS (asked when the report is calculated) ─────────────────────

  String _weightsSummary(CopoAttainmentReport report) {
    final w = report.examWeightsUsed;
    final total = w.values.fold<double>(0.0, (a, b) => a + b);
    if (total <= 0) return 'no exam is switched on';
    final parts = <String>[];
    for (final e in const ['ISE1', 'ISE2', 'MSE', 'ESE']) {
      final v = w[e] ?? 0.0;
      if (v > 0) {
        parts.add(e.replaceFirst('ISE', 'ISE '));
      }
    }
    return parts.join(' · ');
  }

  // (exam weights are now part of the one-time course setup below)

  String _fmtNum(double v) =>
      v == v.roundToDouble() ? v.toInt().toString() : v.toString();

  Widget _buildSaveStatusChip() {
    return ValueListenableBuilder<String>(
      valueListenable: _repository.saveStatus,
      builder: (context, status, _) {
        if (status.isEmpty) return const SizedBox.shrink();
        final bad = status.startsWith('Not saved') ||
            status.startsWith('Offline') ||
            status.startsWith('Sign in');
        return InkWell(
          onTap: bad ? () => _repository.saveNow() : null,
          borderRadius: BorderRadius.circular(6),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: bad ? AppColors.warningLight : AppColors.successLight,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  bad ? Icons.cloud_off_outlined : Icons.cloud_done_outlined,
                  size: 14,
                  color: bad ? AppColors.textSecondary : AppColors.success,
                ),
                const SizedBox(width: 5),
                Text(bad ? '$status · tap to retry' : status,
                    style: const TextStyle(
                        fontSize: 11, fontWeight: FontWeight.w600)),
              ],
            ),
          ),
        );
      },
    );
  }

  DataColumn _examHeaderCol(String exam) {
    final r = _repository;
    final String sub;
    if (!r.isExamConducted(exam)) {
      sub = 'not conducted';
    } else {
      sub = 'averaged';
    }
    return DataColumn(
      label: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_examLabel(exam),
              style: const TextStyle(fontWeight: FontWeight.bold)),
          Text(sub,
              style: const TextStyle(
                  fontSize: 10.5, color: AppColors.textSecondary)),
        ],
      ),
    );
  }

  String _examCell(String exam, double? level) {
    if (!_repository.isExamConducted(exam)) return 'Not conducted';
    return level == null ? '–' : level.fixed2;
  }

  Widget _buildReportNotes(CopoAttainmentReport report) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: report.warnings.isEmpty
            ? AppColors.surface
            : AppColors.warningLight,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
            color: report.warnings.isEmpty
                ? AppColors.border
                : AppColors.warning.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('Direct = average of: ${_weightsSummary(report)}',
                    style: const TextStyle(
                        fontWeight: FontWeight.w600, fontSize: 12.5)),
              ),
              TextButton.icon(
                icon: const Icon(Icons.balance_outlined, size: 16),
                label: const Text('View rules'),
                onPressed: _showAttainmentConfigDialog,
              ),
            ],
          ),
          if (report.warnings.isNotEmpty) ...[
            const SizedBox(height: 6),
            const Text('Things to check',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5)),
            const SizedBox(height: 4),
            for (final w in report.warnings)
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('• ', style: TextStyle(fontSize: 12.5)),
                    Expanded(
                        child: Text(w, style: const TextStyle(fontSize: 12.5))),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_hasStartedMapping) {
      return _buildCourseSelectionPortal();
    }
    if (!_repository.setupLocked) {
      return _buildSetupGate();
    }

    final report = _cachedReport ?? _repository.calculateLocalReport();

    final screenWidth = MediaQuery.of(context).size.width;
    final isDesktop = screenWidth >= 720;

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        // Shown as a tab inside the main shell (a Scaffold already exists above) -> the shell header covers the status bar.
        primary: Scaffold.maybeOf(context) == null,
        // Inside the main shell the module name is already in the navigation bar, so only the
        // course is shown (one clean line, nothing to clip under the shell header).
        toolbarHeight: Scaffold.maybeOf(context) != null ? 52 : kToolbarHeight + 8,
        titleSpacing: 16,
        title: Scaffold.maybeOf(context) != null
            ? Text(
                '${_repository.master.courseCode} · ${_repository.master.courseName}',
                style: AppTypography.h3.copyWith(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: isDesktop ? 16 : 14,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'CO-PO Attainment Workbench',
                    style: AppTypography.h3.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: isDesktop ? 16 : 14,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    '${_repository.master.courseCode} · ${_repository.master.courseName}',
                    style: AppTypography.caption.copyWith(
                      color: Colors.white.withValues(alpha: 0.85),
                      fontSize: 11,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
        backgroundColor: AppColors.primary,
        elevation: 1,
        actions: [
          if (isDesktop) ...[
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.secondary,
                foregroundColor: Colors.white,
                elevation: 0,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              icon: const Icon(Icons.tune_rounded, size: 14),
              label: Text(
                'Rules (${_repository.config.directWeightPercent.toInt()}/${_repository.config.indirectWeightPercent.toInt()})',
                style:
                    const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
              ),
              onPressed: _showAttainmentConfigDialog,
            ),
            const SizedBox(width: 6),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.white.withValues(alpha: 0.18),
                foregroundColor: Colors.white,
                elevation: 0,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              icon: const Icon(Icons.picture_as_pdf_outlined, size: 14),
              label: const Text('Export PDF',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
              onPressed: () => _exportPdfReport(report),
            ),
            const SizedBox(width: 6),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.white,
                side: const BorderSide(color: Colors.white60),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              ),
              icon: const Icon(Icons.swap_horiz_rounded, size: 14),
              label: const Text('Switch Course / Year',
                  style: TextStyle(fontSize: 11)),
              onPressed: () {
                setState(() {
                  _hasStartedMapping = false;
                });
              },
            ),
            const SizedBox(width: 4),
          ] else if (screenWidth < 520) ...[
            IconButton(
              icon: const Icon(Icons.refresh, color: Colors.white, size: 20),
              tooltip: 'Recalculate Attainment',
              onPressed: _recalculate,
            ),
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_vert, color: Colors.white, size: 20),
              tooltip: 'More Actions',
              onSelected: (val) {
                switch (val) {
                  case 'rules':
                    _showAttainmentConfigDialog();
                    break;
                  case 'pdf':
                    _exportPdfReport(report);
                    break;
                  case 'switch':
                    setState(() => _hasStartedMapping = false);
                    break;
                  case 'formulas':
                    _showFormulaGuideDialog();
                    break;
                }
              },
              itemBuilder: (context) => [
                const PopupMenuItem(
                  value: 'rules',
                  child: Row(
                    children: [
                      Icon(Icons.tune_rounded,
                          size: 18, color: AppColors.primary),
                      SizedBox(width: 10),
                      Text('Attainment Rules & %'),
                    ],
                  ),
                ),
                const PopupMenuItem(
                  value: 'pdf',
                  child: Row(
                    children: [
                      Icon(Icons.picture_as_pdf_outlined,
                          size: 18, color: AppColors.primary),
                      SizedBox(width: 10),
                      Text('Export PDF Report'),
                    ],
                  ),
                ),
                const PopupMenuItem(
                  value: 'switch',
                  child: Row(
                    children: [
                      Icon(Icons.swap_horiz_rounded,
                          size: 18, color: AppColors.primary),
                      SizedBox(width: 10),
                      Text('Switch Course / Year'),
                    ],
                  ),
                ),
                const PopupMenuItem(
                  value: 'formulas',
                  child: Row(
                    children: [
                      Icon(Icons.functions_rounded,
                          size: 18, color: AppColors.primary),
                      SizedBox(width: 10),
                      Text('View Formulas'),
                    ],
                  ),
                ),
              ],
            ),
          ] else ...[
            IconButton(
              icon:
                  const Icon(Icons.tune_rounded, color: Colors.white, size: 20),
              tooltip: 'Attainment Rules & Calculation %',
              onPressed: _showAttainmentConfigDialog,
            ),
            IconButton(
              icon: const Icon(Icons.picture_as_pdf_outlined,
                  color: Colors.white, size: 20),
              tooltip: 'Export PDF Report',
              onPressed: () => _exportPdfReport(report),
            ),
            IconButton(
              icon: const Icon(Icons.swap_horiz_rounded,
                  color: Colors.white, size: 20),
              tooltip: 'Switch Course / Year',
              onPressed: () {
                setState(() {
                  _hasStartedMapping = false;
                });
              },
            ),
            IconButton(
              icon: const Icon(Icons.functions_rounded,
                  color: Colors.white, size: 20),
              tooltip: 'View Formulas',
              onPressed: _showFormulaGuideDialog,
            ),
            IconButton(
              icon: const Icon(Icons.refresh, color: Colors.white, size: 20),
              tooltip: 'Recalculate Attainment',
              onPressed: _recalculate,
            ),
          ],
          const SizedBox(width: 4),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(46),
          child: Container(
            color: AppColors.primary.withValues(alpha: 0.95),
            child: TabBar(
              controller: _tabController,
              isScrollable: true,
              tabAlignment: TabAlignment.start,
              padding: EdgeInsets.zero,
              labelColor: Colors.white,
              unselectedLabelColor: Colors.white.withValues(alpha: 0.65),
              indicatorColor: AppColors.secondary,
              indicatorWeight: 3,
              labelStyle:
                  const TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5),
              tabs: const [
                Tab(
                    icon: Icon(Icons.grid_on, size: 15),
                    text: '1. Master & Matrix'),
                Tab(
                    icon: Icon(Icons.people_outline, size: 15),
                    text: '2. Roll Call'),
                Tab(
                    icon: Icon(Icons.assignment_outlined, size: 15),
                    text: '3. ISE 1'),
                Tab(icon: Icon(Icons.quiz_outlined, size: 15), text: '4. MSE'),
                Tab(
                    icon: Icon(Icons.assignment_turned_in_outlined, size: 15),
                    text: '5. ISE 2'),
                Tab(
                    icon: Icon(Icons.school_outlined, size: 15),
                    text: '6. ESE'),
                Tab(
                    icon: Icon(Icons.rate_review_outlined, size: 15),
                    text: '7. Exit Survey'),
                Tab(
                    icon: Icon(Icons.analytics_outlined, size: 15),
                    text: '8. Attainment Report'),
              ],
            ),
          ),
        ),
      ),
      bottomNavigationBar: _buildWorkbenchBottomBar(report),
      body: SafeArea(
        child: Column(
          children: [
            // Top Attainment Status Banner
            _buildAttainmentHeroBanner(report),
            // Tab contents
            Expanded(
              child: TabBarView(
                controller: _tabController,
                // Each tab is built only when it is on screen (Builder), not on every rebuild.
                children: [
                  Builder(builder: (_) => _buildMasterMatrixTab()),
                  Builder(builder: (_) => _buildRollCallTab()),
                  Builder(builder: (_) => _buildSingleIseTab(
                      report, _repository.ise1, report.ise1Stats, 2)),
                  Builder(builder: (_) => _buildSingleQuestionWiseTab(report, _repository.mse,
                      report.mseQuestionStats, report.mseCoLevels, 3)),
                  Builder(builder: (_) => _buildSingleIseTab(
                      report, _repository.ise2, report.ise2Stats, 4)),
                  Builder(builder: (_) => _buildSingleQuestionWiseTab(report, _repository.ese,
                      report.eseQuestionStats, report.eseCoLevels, 5)),
                  Builder(builder: (_) => _buildExitSurveyTab(report)),
                  Builder(builder: (_) => _buildAttainmentReportTab(report)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCategorizedCategoryBar() {
    final currentIdx = _tabController.index;
    final activeCat = currentIdx <= 5 ? 0 : (currentIdx == 6 ? 1 : 2);

    return Container(
      width: double.infinity,
      color: AppColors.primary,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isWide = constraints.maxWidth > 750;
          return Row(
            children: [
              Expanded(
                child: _buildCategoryChip(
                  title: '1. Direct Attainment',
                  subtitle: isWide
                      ? 'ISE1, MSE, ISE2, ESE & Matrix'
                      : '6 Assessment Steps',
                  icon: Icons.assignment_turned_in_rounded,
                  isSelected: activeCat == 0,
                  onTap: () {
                    if (currentIdx > 5) _goToTab(0);
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _buildCategoryChip(
                  title: '2. Indirect Attainment',
                  subtitle:
                      isWide ? 'Course Exit Survey Feedback' : 'Student Survey',
                  icon: Icons.rate_review_rounded,
                  isSelected: activeCat == 1,
                  onTap: () => _goToTab(6),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _buildCategoryChip(
                  title: '3. Overall Summary',
                  subtitle: isWide
                      ? 'Direct + Indirect Attainment & Reports'
                      : 'Final Audit & Chart',
                  icon: Icons.analytics_rounded,
                  isSelected: activeCat == 2,
                  onTap: () => _goToTab(7),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCategoryChip({
    required String title,
    required String subtitle,
    required IconData icon,
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? Colors.white : Colors.white.withOpacity(0.12),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: isSelected ? AppColors.secondary : Colors.white24,
            width: isSelected ? 2 : 1,
          ),
          boxShadow: isSelected
              ? [
                  BoxShadow(
                      color: Colors.black.withOpacity(0.12),
                      blurRadius: 4,
                      offset: const Offset(0, 2))
                ]
              : null,
        ),
        child: Row(
          children: [
            Icon(
              icon,
              size: 18,
              color: isSelected ? AppColors.primary : Colors.white70,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 12.5,
                      color: isSelected ? AppColors.primary : Colors.white,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 10,
                      color:
                          isSelected ? AppColors.textSecondary : Colors.white70,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAttainmentHeroBanner(CopoAttainmentReport report) {
    final target = report.master.targetAttainment;
    final overall = report.overallCourseAttainment;
    final isOverallAttained = overall >= target;
    final courses = _availableCourses;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        border:
            const Border(bottom: BorderSide(color: AppColors.border, width: 1)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.02),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Row 1: Academic Year & Semester Selectors
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: AppColors.primary,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    _repository.reportDetails['collegeName']?.trim().isNotEmpty == true
                        ? _repository.reportDetails['collegeName']!
                        : (InstitutionInfo.collegeName),
                    style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 10.5),
                  ),
                ),
                const SizedBox(width: 12),
                const Text('Semester: ',
                    style:
                        TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                const SizedBox(width: 6),
                Builder(
                  builder: (context) {
                    final sems = _availableSemesters;
                    if (sems.isEmpty) return const SizedBox.shrink();
                    final safeSem = sems.contains(_selectedSemester)
                        ? _selectedSemester
                        : sems.first;
                    return DropdownButton<String>(
                      value: safeSem,
                      isDense: true,
                      underline: const SizedBox(),
                      style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          color: AppColors.primary,
                          fontSize: 12.5),
                      items: sems
                          .map(
                              (s) => DropdownMenuItem(value: s, child: Text(s)))
                          .toList(),
                      onChanged: (s) {
                        if (s != null) _onSemesterChanged(s);
                      },
                    );
                  },
                ),
                const SizedBox(width: 18),
                const Text('Subject: ',
                    style:
                        TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                const SizedBox(width: 6),
                Builder(
                  builder: (context) {
                    final courseList = courses;
                    if (courseList.isEmpty) return const SizedBox.shrink();
                    final courseCodes = courseList.map((c) => c.code).toSet();
                    final safeCourseCode =
                        courseCodes.contains(_selectedCourse.code)
                            ? _selectedCourse.code
                            : courseList.first.code;
                    return DropdownButton<String>(
                      value: safeCourseCode,
                      isDense: true,
                      underline: const SizedBox(),
                      style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          color: AppColors.secondary,
                          fontSize: 12.5),
                      items: courseList.map((c) {
                        return DropdownMenuItem(
                          value: c.code,
                          child: Text(
                            '${c.code} · ${c.name}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        );
                      }).toList(),
                      onChanged: (code) {
                        if (code != null) {
                          final chosen = courseList.firstWhere(
                            (c) => c.code == code,
                            orElse: () => courseList.first,
                          );
                          _onCourseChanged(chosen);
                        }
                      },
                    );
                  },
                ),
                const SizedBox(width: 18),
                Text('Year: ${_repository.master.academicYear}',
                    style: const TextStyle(
                        fontSize: 12, color: AppColors.textSecondary)),
                const SizedBox(width: 14),
                _buildSaveStatusChip(),
              ],
            ),
          ),
          const SizedBox(height: 10),
          const Divider(height: 1),
          const SizedBox(height: 10),

          // Row 2: Active Mapping Course Status Banner
          LayoutBuilder(
            builder: (context, bannerConstraints) {
              final isNarrow = bannerConstraints.maxWidth < 720;
              final codeBadge = Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: AppColors.primarySoft,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                      color: AppColors.primary.withValues(alpha: 0.3)),
                ),
                child: Text(
                  _selectedCourse.code,
                  style: const TextStyle(
                    color: AppColors.primary,
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                  ),
                ),
              );

              final courseDetails = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _selectedCourse.name,
                    style: AppTypography.bodyMedium.copyWith(
                      fontWeight: FontWeight.bold,
                      color: AppColors.textPrimary,
                    ),
                    softWrap: true,
                    maxLines: isNarrow ? 2 : 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    [if (_departmentLine.isNotEmpty) _departmentLine, _selectedCourse.semester, if (_repository.master.academicYear.isNotEmpty) _repository.master.academicYear].join(' · '),
                    style: AppTypography.caption
                        .copyWith(color: AppColors.textSecondary, fontSize: 11),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              );

              final attainmentBadge = Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: isOverallAttained
                      ? AppColors.success.withValues(alpha: 0.15)
                      : AppColors.error.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color:
                        isOverallAttained ? AppColors.success : AppColors.error,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      isOverallAttained
                          ? Icons.check_circle
                          : Icons.warning_amber_rounded,
                      size: 14,
                      color: isOverallAttained
                          ? AppColors.success
                          : AppColors.error,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      isOverallAttained ? 'ATTAINED' : 'NOT ATTAINED',
                      style: AppTypography.captionBold.copyWith(
                        color: isOverallAttained
                            ? AppColors.success
                            : AppColors.error,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              );

              final overallScore = Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Overall Attainment:',
                    style: TextStyle(
                        fontSize: 10.5,
                        color: AppColors.textSecondary,
                        fontWeight: FontWeight.w500),
                  ),
                  Text(
                    '${overall.fixed2} / 3.00',
                    style: AppTypography.h3.copyWith(
                        fontWeight: FontWeight.bold, color: AppColors.primary),
                  ),
                ],
              );

              if (isNarrow) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        codeBadge,
                        const SizedBox(width: 10),
                        Expanded(child: courseDetails),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        attainmentBadge,
                        overallScore,
                      ],
                    ),
                  ],
                );
              } else {
                return Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          codeBadge,
                          const SizedBox(width: 10),
                          Expanded(child: courseDetails),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        attainmentBadge,
                        const SizedBox(width: 10),
                        overallScore,
                      ],
                    ),
                  ],
                );
              }
            },
          ),
        ],
      ),
    );
  }

  // ─── TAB 1: MASTER SHEET & 5x14 MATRIX ──────────────────────────────────────

  Widget _buildMasterMatrixTab() {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ─── STEP 1A: COURSE OUTCOME DEFINITIONS (CO1 - CO5) ────────────────
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 12,
                    runSpacing: 10,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 600),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Step 1: Course Outcomes (CO1 - CO${_repository.coCount}) Entry',
                              style: AppTypography.h3
                                  .copyWith(fontWeight: FontWeight.bold),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Enter or edit the ${_repository.coCount} Course Outcome (CO) statements for ${_repository.master.courseCode}. Use the buttons below the list to add or remove outcomes.',
                              style: AppTypography.caption
                                  .copyWith(color: AppColors.textSecondary),
                            ),
                          ],
                        ),
                      ),
                      ElevatedButton.icon(
                        onPressed: () {
                          _repository.scheduleSave();
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                  'Course Outcomes confirmed! Now complete the CO-PO correlation matrix below.'),
                              backgroundColor: AppColors.success,
                              behavior: SnackBarBehavior.floating,
                            ),
                          );
                        },
                        icon: const Icon(Icons.check_circle_outline, size: 16),
                        label: const Text('Save CO Definitions'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          foregroundColor: Colors.white,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  const Divider(height: 1),
                  const SizedBox(height: 16),
                  for (int i = 0; i < _repository.coCount; i++) ...[
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Row(
                        children: [
                          Container(
                            width: 60,
                            height: 42,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: AppColors.primary,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              'CO${i + 1}',
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: TextFormField(
                              key: ValueKey(
                                  'co_${_repository.master.courseCode}_${_repository.coCount}_$i'),
                              initialValue:
                                  i < _repository.coDescriptions.length
                                      ? _repository.coDescriptions[i]
                                      : 'CO${i + 1}: Outcome statement...',
                              decoration: InputDecoration(
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 14, vertical: 10),
                                border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(8)),
                                hintText: 'Enter CO${i + 1} statement...',
                              ),
                              onChanged: (val) {
                                while (_repository.coDescriptions.length <= i) {
                                  _repository.coDescriptions.add('');
                                }
                                _repository.coDescriptions[i] = val;
                                _repository.scheduleSave();
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  Row(
                    children: [
                      OutlinedButton.icon(
                        onPressed: _repository.coCount >= 10
                            ? null
                            : () {
                                setState(() {
                                  _repository.addCo();
                                });
                                _recalculate();
                              },
                        icon: const Icon(Icons.add, size: 16),
                        label: const Text('Add outcome'),
                      ),
                      const SizedBox(width: 10),
                      OutlinedButton.icon(
                        onPressed: _repository.coCount <= 1
                            ? null
                            : () {
                                setState(() {
                                  _repository.removeLastCo();
                                });
                                _recalculate();
                              },
                        icon: const Icon(Icons.remove, size: 16),
                        label: Text('Remove CO${_repository.coCount}'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),

          // ─── STEP 1B: CO-PO & PSO CORRELATION MATRIX ──────────────────────
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 12,
                    runSpacing: 10,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 600),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('Step 2: CO-PO & PSO Correlation Matrix',
                                style: AppTypography.h3
                                    .copyWith(fontWeight: FontWeight.bold)),
                            const SizedBox(height: 4),
                            Text(
                                'Click a cell and type 0–3 (1 = Low, 2 = Medium, 3 = High). Drag the small + at the corner of a cell to copy its value down, like Excel.',
                                style: AppTypography.caption
                                    .copyWith(color: AppColors.textSecondary)),
                          ],
                        ),
                      ),
                      OutlinedButton.icon(
                        onPressed: () {
                          setState(() {
                            _repository.matrix = List.generate(
                                _repository.coCount,
                                (_) => List.generate(14, (_) => 0));
                            _recalculate();
                          });
                        },
                        icon: const Icon(Icons.clear, size: 14),
                        label: const Text('Clear Matrix'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: _buildMatrixTable(),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 24),
          _buildTabStepFooter(0),
          const SizedBox(height: 30),
        ],
      ),
    );
  }

  Widget _buildMatrixTable() {
    return CopoMatrixGrid(
      matrix: _repository.matrix,
      coCount: _repository.coCount,
      columnNames: poColumnNames,
      onChanged: () => setState(_recalculate),
    );
  }

  double _calculateColumnAvg(int col) {
    double sum = 0.0;
    final n = _repository.coCount;
    for (int r = 0; r < n; r++) {
      sum += _repository.matrix[r][col];
    }
    return n > 0 ? sum / n : 0.0;
  }

  Color _getColorForMatrixVal(int val) {
    switch (val) {
      case 3:
        return const Color(0xFF15803D); // High green
      case 2:
        return const Color(0xFF0284C7); // Medium blue
      case 1:
        return const Color(0xFFD97706); // Low amber
      default:
        return Colors.transparent;
    }
  }

  // ─── TAB 2: ROLL CALL ───────────────────────────────────────────────────────

  Widget _buildRollCallTab() {
    final roster = _repository.roster;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header & Upload Controls Card
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Builder(
                    builder: (context) {
                      final headerInfo = Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                              'Step 2: Student Master Roll Call (${roster.length} Enrolled)',
                              style: AppTypography.h3
                                  .copyWith(fontWeight: FontWeight.bold)),
                          const SizedBox(height: 4),
                          Text(
                              'Upload or manage the master list of all students with Sr. No., Roll No., Name, and PRN.',
                              style: AppTypography.caption
                                  .copyWith(color: AppColors.textSecondary)),
                        ],
                      );

                      final actionButtons = Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        children: [
                          OutlinedButton.icon(
                            onPressed: () {
                              CopoSpreadsheetService.downloadCsvFile(
                                '${_repository.master.courseCode}_RollCall_Sample_Template.csv',
                                CopoSpreadsheetService.getRollCallCsvTemplate(),
                              );
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                      'Downloaded Roll Call Sample Template (.csv)'),
                                  behavior: SnackBarBehavior.floating,
                                ),
                              );
                            },
                            icon: const Icon(
                                Icons.download_for_offline_outlined,
                                size: 16),
                            label: const Text('Download Excel Template'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: AppColors.primary,
                              side: const BorderSide(color: AppColors.primary),
                            ),
                          ),
                          ElevatedButton.icon(
                            onPressed:
                                _isProcessing ? null : _handleUploadRoster,
                            icon: const Icon(Icons.upload_file, size: 16),
                            label:
                                const Text('Upload Student List (Excel/CSV)'),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppColors.primary,
                              foregroundColor: Colors.white,
                            ),
                          ),
                        ],
                      );

                      return Wrap(
                        spacing: 14,
                        runSpacing: 12,
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 480),
                            child: headerInfo,
                          ),
                          actionButtons,
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 18),

          // Master Student Data Table Card
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      Text('Enrolled Student Roster',
                          style: AppTypography.h3
                              .copyWith(fontWeight: FontWeight.bold)),
                      Chip(
                        label: Text('Total Students: ${roster.length}'),
                        backgroundColor: AppColors.primarySoft,
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (roster.isEmpty)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                          vertical: 36, horizontal: 20),
                      decoration: BoxDecoration(
                        color: AppColors.surfaceVariant.withOpacity(0.5),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: AppColors.border),
                      ),
                      child: Column(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(14),
                            decoration: const BoxDecoration(
                              color: AppColors.primarySoft,
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.people_outline_rounded,
                                size: 36, color: AppColors.primary),
                          ),
                          const SizedBox(height: 14),
                          const Text(
                            'No Student Roll Call Loaded Yet',
                            style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 16,
                                color: AppColors.textPrimary),
                          ),
                          const SizedBox(height: 4),
                          const Text(
                            'Upload your Excel/CSV file with Sr. No., Roll No., Student Name, and PRN to populate the roster across all assessment modules.',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                color: AppColors.textSecondary, fontSize: 12.5),
                          ),
                          const SizedBox(height: 18),
                          Wrap(
                            alignment: WrapAlignment.center,
                            spacing: 12,
                            runSpacing: 10,
                            children: [
                              ElevatedButton.icon(
                                onPressed:
                                    _isProcessing ? null : _handleUploadRoster,
                                icon: const Icon(Icons.upload_file, size: 16),
                                label: const Text(
                                    'Upload Student List (Excel/CSV)'),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: AppColors.primary,
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 18, vertical: 10),
                                ),
                              ),
                              OutlinedButton.icon(
                                onPressed: _resetToSample,
                                icon: const Icon(Icons.playlist_add_check,
                                    size: 16),
                                label: const Text('Load Demo Dataset'),
                                style: OutlinedButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 16, vertical: 10),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    )
                  else
                    // Lazy roster: rows are built only while visible (smooth for 200+ students).
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: 680,
                        height: (roster.length * 44.0 + 48).clamp(120.0, 480.0),
                        child: Column(
                          children: [
                            Container(
                              color: AppColors.primarySoft,
                              height: 48,
                              padding: const EdgeInsets.symmetric(horizontal: 16),
                              child: const Row(children: [
                                SizedBox(width: 70, child: Text('Sr. No.', style: TextStyle(fontWeight: FontWeight.bold))),
                                SizedBox(width: 110, child: Text('Roll No.', style: TextStyle(fontWeight: FontWeight.bold))),
                                SizedBox(width: 280, child: Text('Student Name', style: TextStyle(fontWeight: FontWeight.bold))),
                                SizedBox(width: 160, child: Text('PRN', style: TextStyle(fontWeight: FontWeight.bold))),
                              ]),
                            ),
                            Expanded(
                              child: ListView.builder(
                                itemCount: roster.length,
                                itemExtent: 44,
                                itemBuilder: (context, i) {
                                  final student = roster[i];
                                  return Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 16),
                                    alignment: Alignment.centerLeft,
                                    decoration: const BoxDecoration(
                                        border: Border(bottom: BorderSide(color: AppColors.border, width: 0.5))),
                                    child: Row(children: [
                                      SizedBox(width: 70, child: Text('${student.srNo}', style: const TextStyle(fontWeight: FontWeight.bold))),
                                      SizedBox(width: 110, child: Text(student.rollNo, style: const TextStyle(fontWeight: FontWeight.w600, color: AppColors.primary))),
                                      SizedBox(width: 280, child: Text(student.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: AppTypography.bodyMedium.copyWith(fontWeight: FontWeight.bold))),
                                      SizedBox(width: 160, child: Text(student.prn ?? '', style: const TextStyle(fontFamily: 'monospace'))),
                                    ]),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 24),
          _buildTabStepFooter(1),
          const SizedBox(height: 30),
        ],
      ),
    );
  }

  // ─── TAB 3 & TAB 5: SINGLE IN-SEM EVALUATIONS (ISE 1 & ISE 2) ────────────────
  Widget _buildSingleIseTab(CopoAttainmentReport report, IseExamData exam,
      ExamKpiStats stats, int stepIndex) {
    final rosterByRoll = {for (final r in _repository.roster) r.rollNo: r};
    if (!_repository.isExamConducted(exam.examType)) {
      return _buildNotConductedTab(exam.examType, stepIndex);
    }
    final pass = _repository.config.passingThresholdPercent;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Builder(
            builder: (context) {
              final titleText = Text(
                '${exam.examType} (In-Semester Evaluation)',
                style: AppTypography.h2.copyWith(
                    fontWeight: FontWeight.bold, color: AppColors.primary),
              );

              final actionButtons = Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: () {
                      final content = CopoSpreadsheetService.getIseCsvTemplate(
                          exam.examType, _repository.roster);
                      final filename =
                          '${_repository.master.courseCode}_${exam.examType}_Sample_Template.csv';
                      CopoSpreadsheetService.downloadCsvFile(filename, content);
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                              'Downloaded $filename with ${_repository.roster.length} students'),
                          behavior: SnackBarBehavior.floating,
                        ),
                      );
                    },
                    icon: const Icon(Icons.download_for_offline_outlined,
                        size: 16),
                    label: Text('Download ${exam.examType} Template'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.secondary,
                      side: const BorderSide(color: AppColors.secondary),
                    ),
                  ),
                  ElevatedButton.icon(
                    onPressed: _isProcessing
                        ? null
                        : () => _handleUploadIseMarks(exam),
                    icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                    label: Text('Upload ${exam.examType} Marks (Excel/CSV)'),
                    style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.secondary,
                        foregroundColor: Colors.white),
                  ),
                ],
              );

              return Wrap(
                spacing: 12,
                runSpacing: 10,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  titleText,
                  actionButtons,
                ],
              );
            },
          ),
          const SizedBox(height: 16),

          // Config row for Mapped COs
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: LayoutBuilder(
                builder: (context, coConstraints) {
                  final isNarrow = coConstraints.maxWidth < 600;
                  final chips = Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: _repository.coIds.map((co) {
                      final isSelected =
                          exam.mappedCos.contains(co) || exam.mappedCo == co;
                      return FilterChip(
                        selected: isSelected,
                        showCheckmark: isSelected,
                        label: Text(co,
                            style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: isSelected
                                    ? Colors.white
                                    : AppColors.textPrimary,
                                fontSize: 12)),
                        selectedColor: AppColors.secondary,
                        checkmarkColor: Colors.white,
                        onSelected: (selected) {
                          setState(() {
                            if (selected) {
                              if (!exam.mappedCos.contains(co)) {
                                exam.mappedCos.add(co);
                              }
                            } else {
                              exam.mappedCos.remove(co);
                            }
                            exam.mappedCo = exam.mappedCos.isEmpty
                                ? ''
                                : exam.mappedCos.first;
                            _recalculate();
                          });
                        },
                      );
                    }).toList(),
                  );

                  if (isNarrow) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 10,
                          runSpacing: 4,
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text('Mapped COs for ${exam.examType}:',
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 13)),
                            _buildMaxMarksField(exam),
                          ],
                        ),
                        const SizedBox(height: 8),
                        chips,
                      ],
                    );
                  } else {
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Text('Mapped COs for ${exam.examType}: ',
                            style: const TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 13)),
                        const SizedBox(width: 8),
                        Expanded(child: chips),
                        const SizedBox(width: 8),
                        _buildMaxMarksField(exam),
                      ],
                    );
                  }
                },
              ),
            ),
          ),
          const SizedBox(height: 16),

          if (exam.mappedCos.isEmpty)
            _mapCoWarning('Map the CO: select the Course Outcome(s) tested by ${_examLabel(exam.examType)}. You cannot go to the next step until this is done.'),
          // KPI Stats Cards
          LayoutBuilder(
            builder: (context, kpiConstraints) {
              final isNarrow = kpiConstraints.maxWidth < 680;
              final card1 = _buildKpiCard(
                  'Attempted',
                  '${stats.attemptedCount} (${stats.attemptedPercentage}%)',
                  Icons.people_alt_outlined,
                  const Color(0xFF0284C7));
              final card2 = _buildKpiCard(
                  'Scoring ≥ ${_fmtNum(pass)}% (${_fmtNum(pass * exam.maxMarks / 100)} Marks)',
                  '${stats.scoring50Count} (${stats.scoring50Percentage}%)',
                  Icons.check_circle_outline,
                  const Color(0xFF16A34A));
              final card3 = _buildKpiCard(
                  'Level 3 needs',
                  '≥ ${_fmtNum(_repository.bandL3Min)}% of students',
                  Icons.trending_up,
                  const Color(0xFFD97706));
              final card4 = _buildKpiCard(
                  'Attainment Level',
                  'Level ${stats.attainmentLevel} / 3',
                  Icons.star_border_purple500,
                  const Color(0xFF8B5CF6));

              if (isNarrow) {
                return Column(
                  children: [
                    Row(
                      children: [
                        Expanded(child: card1),
                        const SizedBox(width: 10),
                        Expanded(child: card2),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(child: card3),
                        const SizedBox(width: 10),
                        Expanded(child: card4),
                      ],
                    ),
                  ],
                );
              } else {
                return Row(
                  children: [
                    Expanded(child: card1),
                    const SizedBox(width: 12),
                    Expanded(child: card2),
                    const SizedBox(width: 12),
                    Expanded(child: card3),
                    const SizedBox(width: 12),
                    Expanded(child: card4),
                  ],
                );
              }
            },
          ),
          const SizedBox(height: 20),

          // Marks entry table
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      Text(
                        'Student Marks (Out of ${_fmtNum(exam.maxMarks)}) - type or upload',
                        style: AppTypography.h3
                            .copyWith(fontWeight: FontWeight.bold),
                      ),
                      Text('Real-time calculation',
                          style: AppTypography.caption
                              .copyWith(color: AppColors.textSecondary)),
                    ],
                  ),
                ),
                const Divider(height: 1),
                if (_repository.roster.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: Text('Add students in Roll Call first.',
                        style: TextStyle(color: AppColors.error)),
                  ),
                // Lazy list with its own height: only the rows on screen are built, so
                // a class of 240+ students scrolls smoothly and typing a mark stays instant.
                SizedBox(
                  height: (exam.scores.length * 56.0).clamp(120.0, 480.0),
                  child: ListView.separated(
                  itemCount: exam.scores.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (context, idx) {
                    final scoreItem = exam.scores[idx];
                    final student = rosterByRoll[scoreItem.rollNo] ??
                        StudentRosterItem(
                          srNo: idx + 1,
                          rollNo: scoreItem.rollNo,
                          name: scoreItem.rollNo);

                    return LayoutBuilder(
                      builder: (context, rowConstraints) {
                        final isCompact = rowConstraints.maxWidth < 520;
                        if (isCompact) {
                          return Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 8),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 6, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: AppColors.primarySoft,
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                            ),
                                            child: Text(
                                              scoreItem.rollNo,
                                              style: const TextStyle(
                                                  fontWeight: FontWeight.bold,
                                                  fontSize: 12,
                                                  color: AppColors.primary),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: Text(
                                              student.name,
                                              style: AppTypography.bodyMedium
                                                  .copyWith(
                                                      fontWeight:
                                                          FontWeight.w600),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ],
                                      ),
                                      if (student.prn != null) ...[
                                        const SizedBox(height: 2),
                                        Text(
                                          student.prn!,
                                          style: const TextStyle(
                                              fontSize: 10.5,
                                              fontFamily: 'monospace',
                                              color: AppColors.textSecondary),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 10),
                                SizedBox(
 width: 80,
 child: TextFormField(
                                    key: ValueKey(
                                        '${_marksEpoch}_${exam.examType}_${scoreItem.rollNo}'),
                                    initialValue:
                                        scoreItem.marks == null ? '' : _fmtNum(scoreItem.marks!),
                                    keyboardType:
                                        const TextInputType.numberWithOptions(
                                            decimal: true),
                                    textAlign: TextAlign.center,
                                    decoration: InputDecoration(contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6), border: const OutlineInputBorder(), hintText: '0-${_fmtNum(exam.maxMarks)}', errorStyle: const TextStyle(fontSize: 10)),
 autovalidateMode: AutovalidateMode.always,
 validator: (v) => _markError(v, exam.maxMarks),
                                    onChanged: (val) =>
                                        _onIseMarkChanged(exam, scoreItem, val),
                                  ),
                                ),
                              ],
                            ),
                          );
                        } else {
                          return Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 16, vertical: 8),
                            child: Row(
                              children: [
                                SizedBox(
                                    width: 80,
                                    child: Text(scoreItem.rollNo,
                                        style: const TextStyle(
                                            fontWeight: FontWeight.bold))),
                                Expanded(
                                    child: Text(student.name,
                                        style: AppTypography.bodyMedium)),
                                SizedBox(
                                    width: 130,
                                    child: Text(
                                        student.prn ?? 'PRN-${student.rollNo}',
                                        style: const TextStyle(
                                            fontSize: 11,
                                            fontFamily: 'monospace'))),
                                SizedBox(
 width: 100,
 child: TextFormField(
                                    key: ValueKey(
                                        '${_marksEpoch}_${exam.examType}_${scoreItem.rollNo}'),
                                    initialValue:
                                        scoreItem.marks == null ? '' : _fmtNum(scoreItem.marks!),
                                    keyboardType:
                                        const TextInputType.numberWithOptions(
                                            decimal: true),
                                    decoration: InputDecoration(contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: const OutlineInputBorder(), hintText: '0-${_fmtNum(exam.maxMarks)}', errorStyle: const TextStyle(fontSize: 10)),
 autovalidateMode: AutovalidateMode.always,
 validator: (v) => _markError(v, exam.maxMarks),
                                    onChanged: (val) =>
                                        _onIseMarkChanged(exam, scoreItem, val),
                                  ),
                                ),
                              ],
                            ),
                          );
                        }
                      },
                    );
                  },
                ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),

          // Calculation & Attainment Summary Table (Spreadsheet Replica)
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Attainment Calculation Summary for ${exam.examType}',
                      style: AppTypography.h3
                          .copyWith(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 12),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: DataTable(
                      headingRowColor:
                          MaterialStateProperty.all(AppColors.primarySoft),
                      columns: [
                        const DataColumn(
                            label: Text('Calculation Metric',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                        DataColumn(
                            label: Text(exam.examType,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold))),
                      ],
                      rows: [
                        DataRow(cells: [
                          const DataCell(Text('No. of Students attempted',
                              style: TextStyle(fontWeight: FontWeight.w600))),
                          DataCell(Text('${stats.attemptedCount}')),
                        ]),
                        DataRow(cells: [
                          const DataCell(Text('% of Students attempted',
                              style: TextStyle(fontWeight: FontWeight.w600))),
                          DataCell(Text('${stats.attemptedPercentage}%')),
                        ]),
                        DataRow(cells: [
                          DataCell(Text('No. of Students score ≥ ${_fmtNum(pass)}%',
                              style: const TextStyle(fontWeight: FontWeight.w600))),
                          DataCell(Text('${stats.scoring50Count}')),
                        ]),
                        DataRow(cells: [
                          DataCell(Text('% of students who passed',
                              style: const TextStyle(fontWeight: FontWeight.w600))),
                          DataCell(Text('${stats.scoring50Percentage}%',
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  color: AppColors.primary))),
                        ]),

                        DataRow(cells: [
                          const DataCell(Text('Attainment Level',
                              style: TextStyle(fontWeight: FontWeight.bold))),
                          DataCell(
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color:
                                    _getLevelBadgeColor(stats.attainmentLevel),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text('Level ${stats.attainmentLevel}',
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 12)),
                            ),
                          ),
                        ]),
                        DataRow(cells: [
                          const DataCell(Text('Applicable COs',
                              style: TextStyle(fontWeight: FontWeight.w600))),
                          DataCell(Text(exam.mappedCos.isNotEmpty
                              ? exam.mappedCos.join(', ')
                              : 'Not mapped')),
                        ]),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 24),
          _buildTabStepFooter(stepIndex),
          const SizedBox(height: 30),
        ],
      ),
    );
  }

  Widget _buildKpiCard(String title, String value, IconData icon, Color color) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.3)),
        boxShadow: [
          BoxShadow(
              color: color.withValues(alpha: 0.04),
              blurRadius: 6,
              offset: const Offset(0, 2)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  title,
                  style: AppTypography.captionBold
                      .copyWith(color: AppColors.textSecondary, fontSize: 11),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 4),
              Icon(icon, size: 18, color: color),
            ],
          ),
          const SizedBox(height: 6),
          Text(value,
              style: AppTypography.h3
                  .copyWith(fontWeight: FontWeight.bold, color: color)),
        ],
      ),
    );
  }

  // ─── TAB 4 & TAB 6: QUESTION-WISE EXAMS (MSE & ESE) ─────────────────────────
  Widget _buildSingleQuestionWiseTab(
    CopoAttainmentReport report,
    QuestionWiseExamData exam,
    List<QuestionStatItem> questionStats,
    Map<String, double> coLevels,
    int stepIndex,
  ) {
    if (!_repository.isExamConducted(exam.examType)) {
      return _buildNotConductedTab(exam.examType, stepIndex);
    }
    final pass = _repository.config.passingThresholdPercent;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Builder(
            builder: (context) {
              final titleText = Text(
                '${exam.examType} (Question-Wise Assessment)',
                style: AppTypography.h2.copyWith(
                    fontWeight: FontWeight.bold, color: AppColors.primary),
              );

              final actionButtons = Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: () {
                      final content =
                          CopoSpreadsheetService.getQuestionWiseCsvTemplate(
                        exam.questions,
                        _repository.roster,
                      );
                      final filename =
                          '${_repository.master.courseCode}_${exam.examType}_Custom_Template.csv';
                      CopoSpreadsheetService.downloadCsvFile(filename, content);
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                              'Downloaded dynamic $filename with ${exam.questions.length} questions & ${_repository.roster.length} students'),
                          behavior: SnackBarBehavior.floating,
                        ),
                      );
                    },
                    icon: const Icon(Icons.download_for_offline_outlined,
                        size: 16),
                    label: Text('Download ${exam.examType} Template'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.primary,
                      side: const BorderSide(color: AppColors.primary),
                    ),
                  ),
                  ElevatedButton.icon(
                    onPressed: _isProcessing
                        ? null
                        : () => _handleUploadQuestionWiseMarks(exam),
                    icon: const Icon(Icons.upload_file, size: 16),
                    label: Text('Upload ${exam.examType} Sheet (Excel/CSV)'),
                    style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        foregroundColor: Colors.white),
                  ),
                ],
              );

              return Wrap(
                spacing: 12,
                runSpacing: 10,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  titleText,
                  actionButtons,
                ],
              );
            },
          ),
          const SizedBox(height: 16),

          // ─── QUESTION CONFIGURATION (ADD / TYPE CUSTOM QUESTIONS & ASSIGN COs + MARKS) ──────
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Builder(
                    builder: (context) {
                      final textInfo = Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                              'Step 1: ${exam.examType} Questions & CO Mapping',
                              style: AppTypography.h3
                                  .copyWith(fontWeight: FontWeight.bold)),
                          const SizedBox(height: 4),
                          Text(
                              'Add the questions, set max marks and map EVERY question to a Course Outcome (CO). Each CO is calculated separately from its own questions, then averaged.',
                              style: AppTypography.caption
                                  .copyWith(color: AppColors.textSecondary)),
                        ],
                      );

                      final addBtn = ElevatedButton.icon(
                        onPressed: () => _showAddQuestionDialog(exam),
                        icon: const Icon(Icons.add, size: 16),
                        label: const Text('Add / Type Question'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.secondary,
                          foregroundColor: Colors.white,
                        ),
                      );

                      return Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 480),
                            child: textInfo,
                          ),
                          addBtn,
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 12,
                    runSpacing: 10,
                    children: exam.questions.map((q) {
                      return Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: AppColors.surfaceVariant,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                              color: q.coTag.isEmpty
                                  ? AppColors.error
                                  : AppColors.primary.withValues(alpha: 0.3)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(q.questionId,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                    color: AppColors.primary)),
                            const SizedBox(width: 8),
                            DropdownButton<String>(
                              value: q.coTag.isEmpty ? null : q.coTag,
                              hint: const Text('Map CO',
                                  style: TextStyle(
                                      color: AppColors.error,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 12)),
                              isDense: true,
                              underline: const SizedBox(),
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  color: AppColors.primary,
                                  fontSize: 12),
                              items: _repository.coIds
                                  .map((co) => DropdownMenuItem(
                                      value: co, child: Text(co)))
                                  .toList(),
                              onChanged: (val) {
                                if (val != null) {
                                  setState(() {
                                    q.coTag = val;
                                    _recalculate();
                                  });
                                }
                              },
                            ),
                            const SizedBox(width: 8),
                            DropdownButton<double>(
                              value: q.maxMarks,
                              isDense: true,
                              underline: const SizedBox(),
                              style: const TextStyle(
                                  fontSize: 12,
                                  color: AppColors.textPrimary,
                                  fontWeight: FontWeight.w600),
                              items: () {
                                final markList = <double>{
                                  ...List.generate(
                                      20, (i) => (i + 1).toDouble()),
                                  q.maxMarks,
                                }.toList()
                                  ..sort();
                                return markList
                                    .map((m) => DropdownMenuItem(
                                        value: m, child: Text('${_fmtNum(m)}M')))
                                    .toList();
                              }(),
                              onChanged: (val) {
                                if (val != null) {
                                  setState(() {
                                    q.maxMarks = val;
                                    _recalculate();
                                  });
                                }
                              },
                            ),
                            const SizedBox(width: 4),
                            InkWell(
                              key: Key('question_text_${exam.examType}_${q.questionId}'),
                              onTap: () => _editQuestionText(q),
                              child: Tooltip(
                                message: q.text.isEmpty
                                    ? 'Add the question text (shown in the report)'
                                    : q.text,
                                child: Icon(Icons.notes,
                                    size: 16,
                                    color: q.text.isEmpty
                                        ? AppColors.textTertiary
                                        : AppColors.primary),
                              ),
                            ),
                            if (exam.questions.length > 1) ...[
                              const SizedBox(width: 4),
                              InkWell(
                                onTap: () {
                                  setState(() {
                                    exam.questions.remove(q);
                                    _cellErrors.removeWhere((k) =>
                                        k.endsWith('|${q.questionId}') &&
                                        k.startsWith('${exam.examType}|'));
                                    _recalculate();
                                  });
                                },
                                child: const Icon(Icons.close,
                                    size: 16, color: AppColors.error),
                              ),
                            ],
                          ],
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (exam.questions.any((q) => q.coTag.isEmpty))
            _mapCoWarning('Map the CO for ${exam.questions.where((q) => q.coTag.isEmpty).map((q) => q.questionId).join(', ')}. You cannot go to the next step until every question is mapped.'),
          _buildQuestionMarksEntry(exam),
          const SizedBox(height: 18),

          // ─── QUESTION-WISE ATTAINMENT CALCULATION TABLE (SPREADSHEET REPLICA) ───
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Step 3: Question-wise Attainment Metrics Table',
                      style: AppTypography.h3
                          .copyWith(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 4),
                  Text(
                      'Calculates attempted %, % of students scoring at least the pass mark, and the Attainment Level per question',
                      style: AppTypography.caption
                          .copyWith(color: AppColors.textSecondary)),
                  const SizedBox(height: 16),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: DataTable(
                      headingRowColor:
                          WidgetStateProperty.all(AppColors.primarySoft),
                      columns: [
                        const DataColumn(label: Text('Metric / Question')),
                        const DataColumn(label: Text('Max Marks')),
                        const DataColumn(label: Text('Attempted Count')),
                        const DataColumn(label: Text('% Attempted')),
                        DataColumn(label: Text('Count ≥ ${_fmtNum(pass)}%')),
                        const DataColumn(label: Text('% of students passed')),
                        const DataColumn(label: Text('Attainment Level')),
                        const DataColumn(label: Text('Assigned CO')),
                      ],
                      rows: questionStats.map((q) {
                        return DataRow(cells: [
                          DataCell(Text(q.questionId,
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold, fontSize: 13))),
                          DataCell(Text('${_fmtNum(q.maxMarks)} M')),
                          DataCell(Text('${q.stats.attemptedCount}')),
                          DataCell(Text('${q.stats.attemptedPercentage}%')),
                          DataCell(Text('${q.stats.scoring50Count}')),
                          DataCell(Text('${q.stats.scoring50Percentage}%',
                              style: const TextStyle(
                                  fontWeight: FontWeight.w600))),
                          DataCell(
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color: _getLevelBadgeColor(
                                    q.stats.attainmentLevel),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text('Level ${q.stats.attainmentLevel}',
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 11.5)),
                            ),
                          ),
                          DataCell(Chip(
                              label: Text(q.coTag.isEmpty ? 'Not mapped' : q.coTag,
                                  style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 11)),
                              backgroundColor: AppColors.primarySoft)),
                        ]);
                      }).toList(),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 18),

          // ─── CO AVERAGE ATTAINMENT SUMMARY TABLE (SPREADSHEET REPLICA) ───
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                          'Step 4: CO Average Attainment Summary for ${exam.examType}',
                          style: AppTypography.h3
                              .copyWith(fontWeight: FontWeight.bold)),
                      Chip(
                        label: Text(_bandSummary()),
                        backgroundColor: AppColors.primarySoft,
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: DataTable(
                      headingRowColor:
                          MaterialStateProperty.all(AppColors.surfaceVariant),
                      columns: const [
                        DataColumn(
                            label: Text('Course Outcome (CO)',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                        DataColumn(
                            label: Text('Question Attainments',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                        DataColumn(
                            label: Text('Average Attainment Level',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                      ],
                      rows: _repository.coIds.map((co) {
                        final qLevels = questionStats
                            .where((q) => q.coTag == co)
                            .map((q) =>
                                '${q.questionId}: Level ${q.stats.attainmentLevel}')
                            .join(', ');
                        final avgVal = coLevels[co] ?? 0.0;
                        return DataRow(cells: [
                          DataCell(Text(co,
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                  color: AppColors.primary))),
                          DataCell(Text(qLevels.isNotEmpty
                              ? qLevels
                              : 'No Questions assigned')),
                          DataCell(
                            Text(
                              avgVal.fixed2,
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 14,
                                color: avgVal >= 2.0
                                    ? AppColors.success
                                    : (avgVal >= 1.0
                                        ? AppColors.warning
                                        : AppColors.error),
                              ),
                            ),
                          ),
                        ]);
                      }).toList(),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 24),
          _buildTabStepFooter(stepIndex),
          const SizedBox(height: 30),
        ],
      ),
    );
  }

  void _showAddQuestionDialog(QuestionWiseExamData exam) {
    final idController =
        TextEditingController(text: 'Q${exam.questions.length + 1}');
    String? selectedCo;
    String? dlgError;
    double maxMarks = 5.0;

    showDialog(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDlgState) {
            return AlertDialog(
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14)),
              title: Text('Add / Type Custom Question (${exam.examType})',
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 16)),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: idController,
                    decoration: const InputDecoration(
                      labelText: 'Question Name / Number (e.g. Q1, Q2a, Q3)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          value: selectedCo,
                          hint: const Text('Select CO'),
                          decoration: InputDecoration(
                              labelText: 'Mapped CO',
                              errorText: dlgError,
                              border: const OutlineInputBorder()),
                          items: _repository.coIds
                              .map((co) =>
                                  DropdownMenuItem(value: co, child: Text(co)))
                              .toList(),
                          onChanged: (val) {
                            if (val != null) {
                              setDlgState(() {
                                selectedCo = val;
                                dlgError = null;
                              });
                            }
                          },
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: DropdownButtonFormField<double>(
                          value: maxMarks,
                          decoration: const InputDecoration(
                              labelText: 'Max Marks (1-20)',
                              border: OutlineInputBorder()),
                          items: List.generate(20, (i) => (i + 1).toDouble())
                              .map((m) => DropdownMenuItem(
                                  value: m, child: Text('${m.toInt()} Marks')))
                              .toList(),
                          onChanged: (val) {
                            if (val != null) setDlgState(() => maxMarks = val);
                          },
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              actions: [
                TextButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: const Text('Cancel')),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.secondary,
                      foregroundColor: Colors.white),
                  onPressed: () {
                    final qId = idController.text.trim();
                    if (selectedCo == null) {
                      setDlgState(() => dlgError = 'Map the CO for this question');
                      return;
                    }
                    if (exam.questions.any((x) => x.questionId == qId)) {
                      setDlgState(() => dlgError = '$qId already exists');
                      return;
                    }
                    if (qId.isNotEmpty) {
                      setState(() {
                        exam.questions.add(QuestionConfig(
                          questionId: qId,
                          maxMarks: maxMarks,
                          coTag: selectedCo ?? '',
                        ));
                        _recalculate();
                      });
                    }
                    Navigator.of(ctx).pop();
                  },
                  child: const Text('Add Question'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Color _getLevelBadgeColor(int level) {
    switch (level) {
      case 3:
        return const Color(0xFF16A34A);
      case 2:
        return const Color(0xFF0284C7);
      case 1:
        return const Color(0xFFD97706);
      default:
        return const Color(0xFFDC2626);
    }
  }

  // ─── TAB 5: COURSE EXIT SURVEY (INDIRECT) ───────────────────────────────────

  Widget _buildExitSurveyTab(CopoAttainmentReport report) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  AppColors.secondary.withOpacity(0.9),
                  AppColors.secondary
                ],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(12),
              boxShadow: [
                BoxShadow(
                  color: AppColors.secondary.withOpacity(0.2),
                  blurRadius: 8,
                  offset: const Offset(0, 3),
                ),
              ],
            ),
            child: Wrap(
              spacing: 12,
              runSpacing: 10,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.white.withOpacity(0.2),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.sync_rounded,
                          color: Colors.white, size: 24),
                    ),
                    const SizedBox(width: 14),
                    Flexible(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 550),
                        child: const Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'SLI Module Integration Sync',
                              style: TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 15),
                            ),
                            const SizedBox(height: 2),
                            const Text(
                              'Fetch live student understanding & mastery survey responses directly from SLI END-Semester Records.',
                              style: TextStyle(
                                  color: Colors.white70, fontSize: 11.5),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: AppColors.secondary,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 10),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8)),
                  ),
                  icon: const Icon(Icons.cloud_download_rounded, size: 18),
                  label: const Text('Sync SLI Responses',
                      style: TextStyle(
                          fontWeight: FontWeight.bold, fontSize: 12.5)),
                  onPressed: _syncSliIndirectData,
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
          Text('Course Exit Survey (Indirect Attainment)',
              style: AppTypography.h3.copyWith(fontWeight: FontWeight.bold)),
          const SizedBox(height: 4),
          Text(
            'Type how many students chose each option for every CO. Strongly Agree = 3, Agree = 2, Neutral = 1. For each CO the three numbers together cannot be more than the number of students (${_repository.roster.length}).',
            style:
                AppTypography.caption.copyWith(color: AppColors.textSecondary),
          ),
          const SizedBox(height: 16),
          if (_repository.config.indirectWeightPercent <= 0)
            _mapCoWarning('Indirect attainment is switched off in the setup (0%), so the exit survey is not used. You can continue to the report.')
          else if (_repository.roster.isEmpty)
            _mapCoWarning('Add students in Roll Call first. The survey totals are checked against the number of students.')
          else
            for (final resp in _repository.surveyResponses)
              _buildSurveyCard(resp),
          const SizedBox(height: 24),
          _buildTabStepFooter(6),
          const SizedBox(height: 30),
        ],
      ),
    );
  }

  Widget _buildSurveyCard(ExitSurveyCoData resp) {
    final n = _repository.roster.length;
    final total = resp.stronglyAgree3 + resp.agree2 + resp.neutral1;
    final score = _surveyScore(resp);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Wrap(
          spacing: 14,
          runSpacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Container(
              width: 60,
              height: 44,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                  color: AppColors.primary,
                  borderRadius: BorderRadius.circular(8)),
              child: Text(resp.coId,
                  style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 15)),
            ),
            _surveyField(resp, 'sa', 'Strongly Agree (3)', resp.stronglyAgree3,
                (v) => resp.stronglyAgree3 = v),
            _surveyField(resp, 'a', 'Agree (2)', resp.agree2,
                (v) => resp.agree2 = v),
            _surveyField(resp, 'n', 'Neutral (1)', resp.neutral1,
                (v) => resp.neutral1 = v),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Responses: $total / $n',
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: total > n ? AppColors.error : AppColors.textSecondary)),
                const SizedBox(height: 2),
                Text(
                    score == null
                        ? 'Indirect: –'
                        : 'Indirect: ${score.fixed2}',
                    style: AppTypography.h3.copyWith(
                        fontWeight: FontWeight.bold, color: AppColors.primary)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _surveyField(ExitSurveyCoData resp, String id, String label,
      int value, void Function(int) assign) {
    final n = _repository.roster.length;
    final key = '${resp.coId}_$id';
    return SizedBox(
      width: 140,
      child: TextFormField(
        key: ValueKey('sv_${key}_$_marksEpoch'),
        initialValue: value == 0 ? '' : '$value',
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        decoration: InputDecoration(
          labelText: label,
          isDense: true,
          border: const OutlineInputBorder(),
          errorText: _surveyErrors[key],
          errorMaxLines: 2,
        ),
        onChanged: (text) {
          final v = int.tryParse(text.trim()) ?? 0;
          final others = (resp.stronglyAgree3 + resp.agree2 + resp.neutral1) - value;
          if (others + v > n) {
            setState(() => _surveyErrors[key] =
                'Total ${others + v} is more than $n students');
            return;
          }
          setState(() {
            _surveyErrors.remove(key);
            assign(v);
          });
          _recalculate();
        },
      ),
    );
  }

  double? _surveyScore(ExitSurveyCoData resp) {
    final tot = resp.stronglyAgree3 + resp.agree2 + resp.neutral1;
    if (tot == 0) return null;
    return ((resp.stronglyAgree3 * 3) + (resp.agree2 * 2) + (resp.neutral1 * 1)) / tot;
  }

  // ─── TAB 6: ATTAINMENT REPORT & PO MATRIX ───────────────────────────────────

  Widget _buildAttainmentReportTab(CopoAttainmentReport report) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ─── AUDIT REPORT EXPORT & RULES HUB ─────────────────────────────
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  AppColors.primary,
                  AppColors.primary.withValues(alpha: 0.85)
                ],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(14),
              boxShadow: [
                BoxShadow(
                  color: AppColors.primary.withValues(alpha: 0.2),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 16,
                  runSpacing: 12,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 500),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.18),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Icon(Icons.picture_as_pdf_rounded,
                                color: Colors.white, size: 24),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'NBA Compliance Audit Report Generator',
                                  style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 16,
                                      fontWeight: FontWeight.bold),
                                ),
                                Text(
                                  'Active Rules: Direct ${_repository.config.directWeightPercent.toInt()}% · Survey ${_repository.config.indirectWeightPercent.toInt()}% · Passing Cutoff ${_repository.config.passingThresholdPercent.toInt()}% · Target ${_repository.config.targetBenchmark.fixed2}',
                                  style: const TextStyle(
                                      color: Colors.white70, fontSize: 11.5),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: const BorderSide(color: Colors.white60),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                      ),
                      icon: const Icon(Icons.tune_rounded, size: 16),
                      label: const Text('View locked rules',
                          style: TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 12)),
                      onPressed: _showAttainmentConfigDialog,
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                const Divider(height: 1, color: Colors.white24),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  children: [
                    ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.secondary,
                        foregroundColor: Colors.white,
                        elevation: 2,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 20, vertical: 12),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10)),
                      ),
                      icon: const Icon(Icons.print_rounded, size: 18),
                      label: const Text(
                        'Print / Save as PDF Report',
                        style: TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 13),
                      ),
                      onPressed: () => _exportPdfReport(report),
                    ),
                    ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.white.withValues(alpha: 0.18),
                        foregroundColor: Colors.white,
                        elevation: 0,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 12),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10)),
                      ),
                      icon: const Icon(Icons.table_chart_outlined, size: 18),
                      label: const Text(
                        'Download Excel (with charts)',
                        style: TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 12.5),
                      ),
                      onPressed: _downloadExcelReport,
                    ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: const BorderSide(color: Colors.white60),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 12),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10)),
                      ),
                      icon: const Icon(Icons.edit_note_rounded, size: 18),
                      label: const Text('Edit report details',
                          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5)),
                      onPressed: () => _editReportDetails(report),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          _buildReportNotes(report),
          const SizedBox(height: 20),

          // ─── 1. DIRECT CO ATTAINMENT TABLE (EXCEL REPLICA SCREENSHOT 1) ───
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Direct CO Attainment – summary of all exams',
                      style: AppTypography.h3.copyWith(
                          fontWeight: FontWeight.bold,
                          color: AppColors.primary)),
                  const SizedBox(height: 4),
                  Text(
                      'Level of every conducted exam for each CO (“–” = the exam did not test that CO). Direct attainment is the plain average of these exam levels.',
                      style: AppTypography.caption
                          .copyWith(color: AppColors.textSecondary)),
                  const SizedBox(height: 16),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: DataTable(
                      headingRowColor:
                          WidgetStateProperty.all(AppColors.primarySoft),
                      columns: [
                        const DataColumn(
                            label: Text('Course Outcome',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                        _examHeaderCol('ISE1'),
                        _examHeaderCol('ISE2'),
                        _examHeaderCol('MSE'),
                        _examHeaderCol('ESE'),
                        const DataColumn(
                            label: Text('Direct Attainment',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                      ],
                      rows: report.coAttainments.map((co) {
                        return DataRow(cells: [
                          DataCell(Text(co.coId,
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                  color: AppColors.primary))),
                          DataCell(Text(_examCell('ISE1', co.ise1Level?.toDouble()))),
                          DataCell(Text(_examCell('ISE2', co.ise2Level?.toDouble()))),
                          DataCell(Text(_examCell('MSE', co.mseLevel))),
                          DataCell(Text(_examCell('ESE', co.eseLevel))),
                          DataCell(
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color: co.isAttained
                                    ? AppColors.success.withValues(alpha: 0.15)
                                    : AppColors.error.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                co.hasDirectData
                                    ? co.directAttainment.fixed2
                                    : 'No data',
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13.5,
                                    color: AppColors.primary),
                              ),
                            ),
                          ),
                        ]);
                      }).toList(),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),

          // ─── INDIRECT (COURSE EXIT SURVEY) ───
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Indirect CO Attainment – Course Exit Survey',
                      style: AppTypography.h3.copyWith(
                          fontWeight: FontWeight.bold,
                          color: AppColors.primary)),
                  const SizedBox(height: 4),
                  Text(
                      _repository.config.indirectWeightPercent <= 0
                          ? 'Indirect attainment is switched off in the setup (weight 0%).'
                          : 'Indirect = (3 × Strongly Agree + 2 × Agree + 1 × Neutral) ÷ total responses.',
                      style: AppTypography.caption
                          .copyWith(color: AppColors.textSecondary)),
                  const SizedBox(height: 14),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: DataTable(
                      headingRowColor:
                          WidgetStateProperty.all(AppColors.primarySoft),
                      columns: const [
                        DataColumn(label: Text('Course Outcome', style: TextStyle(fontWeight: FontWeight.bold))),
                        DataColumn(label: Text('Strongly Agree')),
                        DataColumn(label: Text('Agree')),
                        DataColumn(label: Text('Neutral')),
                        DataColumn(label: Text('Responses')),
                        DataColumn(label: Text('Indirect Attainment', style: TextStyle(fontWeight: FontWeight.bold))),
                      ],
                      rows: _repository.surveyResponses.map((x) {
                        final tot = x.stronglyAgree3 + x.agree2 + x.neutral1;
                        final sc = _surveyScore(x);
                        return DataRow(cells: [
                          DataCell(Text(x.coId, style: const TextStyle(fontWeight: FontWeight.bold, color: AppColors.primary))),
                          DataCell(Text('${x.stronglyAgree3}')),
                          DataCell(Text('${x.agree2}')),
                          DataCell(Text('${x.neutral1}')),
                          DataCell(Text('$tot')),
                          DataCell(Text(sc == null ? '–' : sc.fixed2, style: const TextStyle(fontWeight: FontWeight.bold))),
                        ]);
                      }).toList(),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),

          // ─── 2. FINAL CO ATTAINMENT TABLE (EXCEL REPLICA SCREENSHOT 2) ───
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text('Final Course Outcome (CO) Attainment',
                          style: AppTypography.h3.copyWith(
                              fontWeight: FontWeight.bold,
                              color: AppColors.primary)),
                      Tooltip(
                        message: 'Rules were fixed at the start (tap to view)',
                        child: ActionChip(
                          avatar: const Icon(Icons.lock_outline,
                              size: 14, color: AppColors.primary),
                          label: Text(
                              'Target: ${_repository.config.targetBenchmark.fixed2} / 3.00'),
                          backgroundColor: AppColors.primarySoft,
                          onPressed: _showAttainmentConfigDialog,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Text(
                        'Formula: Course Attainment = ${(_repository.config.directWeightPercent / 100).toStringAsFixed(1)} * Direct Attainment + ${(_repository.config.indirectWeightPercent / 100).toStringAsFixed(1)} * Indirect Attainment',
                        style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                            color: AppColors.textPrimary,
                            fontFamily: 'monospace'),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: DataTable(
                      headingRowColor:
                          MaterialStateProperty.all(AppColors.surfaceVariant),
                      columns: const [
                        DataColumn(
                            label: Text('Course Outcome',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                        DataColumn(
                            label: Text('Direct Attainment',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                        DataColumn(
                            label: Text('Indirect Attainment',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                        DataColumn(
                            label: Text('Course Outcome Attainment',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                        DataColumn(
                            label: Text('Target',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                        DataColumn(
                            label: Text('Remark',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                      ],
                      rows: report.coAttainments.map((co) {
                        return DataRow(cells: [
                          DataCell(Text(co.coId,
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold, fontSize: 13))),
                          DataCell(
                              Text(co.directAttainment.fixed2)),
                          DataCell(Text(co.surveyCollected
                              ? co.indirectAttainment.fixed2
                              : 'not collected')),
                          DataCell(Text(co.finalAttainment.fixed2,
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13.5,
                                  color: AppColors.primary))),
                          DataCell(Text(_repository.config.targetBenchmark
                              .fixed2)),
                          DataCell(
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color: co.isAttained
                                    ? AppColors.success.withOpacity(0.15)
                                    : AppColors.error.withOpacity(0.15),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                    color: co.isAttained
                                        ? AppColors.success
                                        : AppColors.error),
                              ),
                              child: Text(
                                co.remark,
                                style: TextStyle(
                                  color: co.isAttained
                                      ? AppColors.success
                                      : AppColors.error,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 11.5,
                                ),
                              ),
                            ),
                          ),
                        ]);
                      }).toList(),
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Divider(height: 1),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      const Text('Course Outcome Attainment = ',
                          style: TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 14)),
                      Text(
                        '${report.overallCourseAttainment.fixed2}  ',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 16,
                          color: report.overallCourseAttainment >=
                                  _repository.config.targetBenchmark
                              ? AppColors.success
                              : AppColors.error,
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: report.overallCourseAttainment >=
                                  _repository.config.targetBenchmark
                              ? AppColors.success.withOpacity(0.15)
                              : AppColors.error.withOpacity(0.15),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                              color: report.overallCourseAttainment >=
                                      _repository.config.targetBenchmark
                                  ? AppColors.success
                                  : AppColors.error),
                        ),
                        child: Text(
                          report.overallCourseAttainment >=
                                  _repository.config.targetBenchmark
                              ? 'Attained ✓'
                              : 'Not Attained ✗',
                          style: TextStyle(
                            color: report.overallCourseAttainment >=
                                    _repository.config.targetBenchmark
                                ? AppColors.success
                                : AppColors.error,
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      const SizedBox(width: 16),
                      const Text('Target Attainment = ',
                          style: TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 14)),
                      Text(
                        _repository.config.targetBenchmark.fixed2,
                        style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 15,
                            color: AppColors.primary),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),

          // ─── 3. FINAL CO ATTAINMENT BAR CHART VISUALIZATION (EXCEL REPLICA SCREENSHOT 3) ───
          _buildCoAttainmentBarChart(report),
          const SizedBox(height: 20),

          // ─── 4. COMPLETE CO-PO, PSO MATRIX & PO ATTAINMENT TABLE (EXCEL REPLICA SCREENSHOT 4) ───
          Card(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${_repository.master.courseName} CO-PO,PSO Matrix (${_repository.master.academicYear})',
                    style: AppTypography.h3.copyWith(
                        fontWeight: FontWeight.bold, color: AppColors.primary),
                  ),
                  const SizedBox(height: 4),
                  Text(
                      'Correlation Matrix weights (1: Low, 2: Medium, 3: High) mapped to Program Outcomes',
                      style: AppTypography.caption
                          .copyWith(color: AppColors.textSecondary)),
                  const SizedBox(height: 16),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: DataTable(
                      headingRowColor:
                          WidgetStateProperty.all(AppColors.primarySoft),
                      columns: [
                        const DataColumn(
                            label: Text('COs',
                                style: TextStyle(fontWeight: FontWeight.bold))),
                        ...poColumnNames.map((po) => DataColumn(
                            label: Text(po,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold)))),
                      ],
                      rows: [
                        ...List.generate(_repository.coCount, (rIdx) {
                          return DataRow(cells: [
                            DataCell(Text('CO${rIdx + 1}',
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    color: AppColors.primary))),
                            ...List.generate(14, (cIdx) {
                              final val = _repository.matrix[rIdx][cIdx];
                              return DataCell(Text(val > 0 ? '$val' : ''));
                            }),
                          ]);
                        }),
                        DataRow(
                          color: MaterialStateProperty.all(
                              const Color(0xFFF1F5F9)),
                          cells: [
                            const DataCell(Text('Sum',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                    color: AppColors.primary))),
                            ...report.poAttainments.map((po) => DataCell(Text(
                                '${po.correlationSum}',
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold)))),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text('Direct Attainment - PO',
                      style: AppTypography.h3.copyWith(
                          fontWeight: FontWeight.bold,
                          color: AppColors.secondary)),
                  const SizedBox(height: 4),
                  Text(
                      'PO Attainment = ∑(Correlation_i × Final_CO_i) / Sum(Correlation_i)',
                      style: AppTypography.caption
                          .copyWith(color: AppColors.textSecondary)),
                  const SizedBox(height: 12),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: DataTable(
                      headingRowColor:
                          MaterialStateProperty.all(AppColors.surfaceVariant),
                      columns: poColumnNames
                          .map((po) => DataColumn(
                              label: Text(po,
                                  style: const TextStyle(
                                      fontWeight: FontWeight.bold))))
                          .toList(),
                      rows: [
                        DataRow(
                            cells: report.poAttainments.map((po) {
                          final val = po.poAttainment;
                          return DataCell(
                            Text(
                              val != null ? val.fixed2 : '',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                                color: val != null
                                    ? (val >= report.master.targetAttainment
                                        ? AppColors.success
                                        : AppColors.textPrimary)
                                    : Colors.transparent,
                              ),
                            ),
                          );
                        }).toList()),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 24),
          _buildTabStepFooter(7),
          const SizedBox(height: 30),
        ],
      ),
    );
  }

  Widget _buildCoAttainmentBarChart(CopoAttainmentReport report) {
    const double maxVal = 3.00;
    final target = report.master.targetAttainment;

    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('Final CO Attainment Visualization',
                    style: AppTypography.h3.copyWith(
                        fontWeight: FontWeight.bold, color: AppColors.primary)),
                Tooltip(
                  message: 'Click to edit Target Benchmark',
                  child: ActionChip(
                    avatar: const Icon(Icons.edit_rounded,
                        size: 14, color: AppColors.primary),
                    label: Text('Target: ${target.fixed2}'),
                    backgroundColor: AppColors.primarySoft,
                    onPressed: _showAttainmentConfigDialog,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 24),
            SizedBox(
              height: 230,
              child: Row(
                children: [
                  // Y-Axis labels aligned with chart grid
                  const Padding(
                    padding: EdgeInsets.only(top: 28, bottom: 24),
                    child: SizedBox(
                      width: 36,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text('3.00',
                                style: TextStyle(
                                    fontSize: 10,
                                    color: AppColors.textSecondary,
                                    fontWeight: FontWeight.bold)),
                            Text('2.50',
                                style: TextStyle(
                                    fontSize: 10,
                                    color: AppColors.textSecondary,
                                    fontWeight: FontWeight.bold)),
                            Text('2.00',
                                style: TextStyle(
                                    fontSize: 10,
                                    color: AppColors.textSecondary,
                                    fontWeight: FontWeight.bold)),
                            Text('1.50',
                                style: TextStyle(
                                    fontSize: 10,
                                    color: AppColors.textSecondary,
                                    fontWeight: FontWeight.bold)),
                            Text('1.00',
                                style: TextStyle(
                                    fontSize: 10,
                                    color: AppColors.textSecondary,
                                    fontWeight: FontWeight.bold)),
                            Text('0.50',
                                style: TextStyle(
                                    fontSize: 10,
                                    color: AppColors.textSecondary,
                                    fontWeight: FontWeight.bold)),
                            Text('0.00',
                                style: TextStyle(
                                    fontSize: 10,
                                    color: AppColors.textSecondary,
                                    fontWeight: FontWeight.bold)),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  // Chart area
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        const xAxisH = 24.0;
                        const topPadding = 28.0;
                        final plotAreaH = constraints.maxHeight - xAxisH;
                        final usableBarH = plotAreaH - topPadding;
                        final targetRatio = (target / maxVal).clamp(0.0, 1.0);
                        final targetTop =
                            topPadding + (usableBarH * (1.0 - targetRatio));

                        return Stack(
                          children: [
                            // Gridlines aligned with Y-axis
                            Positioned(
                              top: topPadding,
                              bottom: xAxisH,
                              left: 0,
                              right: 0,
                              child: Column(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: List.generate(
                                    7,
                                    (_) => const Divider(
                                        height: 1, color: AppColors.border)),
                              ),
                            ),
                            // Target Benchmark Line
                            Positioned(
                              top: targetTop - 8,
                              left: 0,
                              right: 0,
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Container(
                                      height: 2,
                                      color: Colors.redAccent.withOpacity(0.8),
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: Colors.redAccent,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      'Target ${target.fixed2}',
                                      style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 9.5,
                                          fontWeight: FontWeight.bold),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            // Bars for CO1..CO5
                            Positioned(
                              top: 0,
                              bottom: xAxisH,
                              left: 0,
                              right: 0,
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: report.coAttainments.asMap().entries.map((entry) {
                                  final co = entry.value;
                                  final val = co.finalAttainment;
                                  final valRatio =
                                      (val / maxVal).clamp(0.0, 1.0);
                                  final barH = (valRatio * usableBarH)
                                      .clamp(4.0, usableBarH);
                                  // every CO has its own colour (same as the legend and the printed report)
                                  final barColor = Color(coChartColors[entry.key % coChartColors.length]);
                                  final barW = (constraints.maxWidth / 8)
                                      .clamp(16.0, 44.0);

                                  return Expanded(
                                    child: Column(
                                      mainAxisAlignment: MainAxisAlignment.end,
                                      children: [
                                        // Value badge above bar
                                        FittedBox(
                                          fit: BoxFit.scaleDown,
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 5, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: barColor,
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                            ),
                                            child: Text(
                                              val >= target ? '${val.fixed2} ✓' : val.fixed2,
                                              style: const TextStyle(
                                                  color: Colors.white,
                                                  fontWeight: FontWeight.bold,
                                                  fontSize: 10.5),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        AnimatedContainer(
                                          duration:
                                              const Duration(milliseconds: 400),
                                          width: barW,
                                          height: barH,
                                          decoration: BoxDecoration(
                                            color: barColor,
                                            borderRadius:
                                                const BorderRadius.vertical(
                                                    top: Radius.circular(6)),
                                            boxShadow: [
                                              BoxShadow(
                                                  color: barColor.withValues(
                                                      alpha: 0.3),
                                                  blurRadius: 4,
                                                  offset: const Offset(0, 2)),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                }).toList(),
                              ),
                            ),
                            // X-Axis labels
                            Positioned(
                              bottom: 0,
                              height: xAxisH,
                              left: 0,
                              right: 0,
                              child: Row(
                                children: report.coAttainments.map((co) {
                                  return Expanded(
                                    child: Text(
                                      co.coId,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: constraints.maxWidth < 340
                                              ? 10
                                              : 12,
                                          color: AppColors.primary),
                                    ),
                                  );
                                }).toList(),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            // Legend: which colour is which CO (+ ✓ = target reached)
            Wrap(
              spacing: 14,
              runSpacing: 6,
              children: [
                for (int i = 0; i < report.coAttainments.length; i++)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 12,
                        height: 12,
                        decoration: BoxDecoration(
                          color: Color(coChartColors[i % coChartColors.length]),
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(report.coAttainments[i].coId,
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                    ],
                  ),
                const Text('✓ = target reached',
                    style: TextStyle(fontSize: 11.5, color: AppColors.textSecondary)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // ─── GUIDED STEP FOOTER & BOTTOM NAVIGATION ────────────────────────────────

  Widget _buildTabStepFooter(int currentStep) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border, width: 1.5),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: AppColors.secondary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              'STAGE ${currentStep + 1} OF 8',
              style: const TextStyle(
                color: AppColors.secondary,
                fontWeight: FontWeight.w800,
                fontSize: 10.5,
                letterSpacing: 0.5,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Current Step: ${_stepNames[currentStep]}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 13.5,
                  color: AppColors.textPrimary),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWorkbenchBottomBar(CopoAttainmentReport report) {
    final currentIndex = _tabController.index;
    final hasPrev = currentIndex > 0;
    final hasNext = currentIndex < 7;
    final prevTitle =
        hasPrev ? _stepNames[currentIndex - 1] : 'Course Selection';
    final nextTitle = hasNext ? _stepNames[currentIndex + 1] : 'Recalculate';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.surface,
        border:
            const Border(top: BorderSide(color: AppColors.border, width: 1)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.06),
            blurRadius: 10,
            offset: const Offset(0, -3),
          ),
        ],
      ),
      child: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final isMobile = constraints.maxWidth < 650;

            final backButton = OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.textPrimary,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              icon: const Icon(Icons.arrow_back, size: 16),
              label: Text(
                hasPrev ? 'Back: $prevTitle' : 'Switch Course',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
              onPressed: hasPrev
                  ? () => _goToTab(currentIndex - 1)
                  : () => setState(() => _hasStartedMapping = false),
            );

            final nextButton = ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor:
                    hasNext ? AppColors.secondary : AppColors.success,
                foregroundColor: Colors.white,
                elevation: 2,
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              icon: Icon(hasNext ? Icons.arrow_forward : Icons.check, size: 16),
              label: Text(
                hasNext ? 'Next: $nextTitle' : 'Report Ready',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
              ),
              onPressed: () {
                if (hasNext) {
                  _goToTab(currentIndex + 1);
                } else {
                  _recalculate();
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text(
                          'Attainment report is fully computed across all 8 stages.'),
                      backgroundColor: AppColors.success,
                      behavior: SnackBarBehavior.floating,
                    ),
                  );
                }
              },
            );

            final progressIndicator = Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: List.generate(8, (i) {
                    final isCurrent = i == currentIndex;
                    final isPast = i < currentIndex;
                    return InkWell(
                      onTap: () => _goToTab(i),
                      borderRadius: BorderRadius.circular(10),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        margin: const EdgeInsets.symmetric(horizontal: 4),
                        width: isCurrent ? 26 : 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: isCurrent
                              ? AppColors.secondary
                              : (isPast
                                  ? AppColors.primary
                                  : AppColors.divider),
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                    );
                  }),
                ),
                const SizedBox(width: 8),
                Text(
                  '${currentIndex + 1}/8',
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            );

            if (isMobile) {
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Center(child: progressIndicator),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(child: backButton),
                      const SizedBox(width: 8),
                      Expanded(child: nextButton),
                    ],
                  ),
                ],
              );
            }

            return Row(
              children: [
                backButton,
                const Spacer(),
                progressIndicator,
                const Spacer(),
                nextButton,
              ],
            );
          },
        ),
      ),
    );
  }

  void _showFormulaGuideDialog() {
    showDialog(
      context: context,
      builder: (ctx) {
        return Dialog(
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 780, maxHeight: 680),
            child: Column(
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                  decoration: const BoxDecoration(
                    color: AppColors.primary,
                    borderRadius:
                        BorderRadius.vertical(top: Radius.circular(16)),
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(Icons.calculate_rounded,
                            color: Colors.white, size: 22),
                      ),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'NBA / DBE CO-PO Attainment Mathematical Formulas',
                              style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold),
                            ),
                            Text(
                              'Standard calculations implemented across all 6 stages of this workbench',
                              style: TextStyle(
                                  color: Colors.white70, fontSize: 12),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, color: Colors.white),
                        onPressed: () => Navigator.of(ctx).pop(),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _buildFormulaCard(
                          title: '1. Single Exam / Question Attainment & KPI',
                          formula:
                              '• Threshold 50% = 0.50 × Max Marks\n• Attempted % = (Attempted Students / Total Strength) × 100\n• % Scoring ≥ 50% = (Count(Marks ≥ Threshold 50%) / Attempted Students) × 100\n• % Scoring ≥ 55% = (Count(Marks ≥ Threshold 55%) / Attempted Students) × 100',
                          description:
                              'Evaluates percentage of enrolled students who appeared and achieved the benchmark threshold in ISE 1, ISE 2, or individual MSE/ESE questions.',
                          color: const Color(0xFF0284C7),
                        ),
                        const SizedBox(height: 14),
                        _buildFormulaCard(
                          title: '2. NBA 40 / 60 / 80 Attainment Level Rule',
                          formula:
                              '• Level 3 (High): ≥ 80.5% (81-100%) of students scored ≥ 50%\n• Level 2 (Medium): 60.5% to 80.49% (61-80%) of students scored ≥ 50%\n• Level 1 (Low): 39.5% to 60.49% (40-60%) of students scored ≥ 50%\n• Level 0 (Unattained): < 39.5% of students scored ≥ 50%',
                          description:
                              'Standard 40/60/80 rubric buckets percentages into discrete academic attainment levels from 0 to 3.',
                          color: const Color(0xFF16A34A),
                        ),
                        const SizedBox(height: 14),
                        _buildFormulaCard(
                          title: '3. MSE & ESE Question-wise CO Level',
                          formula:
                              '• Question Level = Map40_60_80(% Scoring ≥ 50% in Question)\n• Exam CO Level = ∑ (Levels of Questions mapped to CO) / Count(Questions for CO)',
                          description:
                              'Averages the attainment levels of all specific questions mapped to a particular Course Outcome in MSE or ESE.',
                          color: const Color(0xFF7C3AED),
                        ),
                        const SizedBox(height: 14),
                        _buildFormulaCard(
                          title: '4. Course Exit Survey (Indirect Attainment)',
                          formula:
                              '• Weights: Strongly Agree = 3, Agree = 2, Neutral = 1\n• Indirect Attainment(CO) = (3 × SA + 2 × A + 1 × N) / (SA + A + N)',
                          description:
                              'Quantifies qualitative student perception on a normalized 1.00 to 3.00 scale for each Course Outcome.',
                          color: const Color(0xFFD97706),
                        ),
                        const SizedBox(height: 14),
                        _buildFormulaCard(
                          title: '5. Direct Attainment per CO',
                          formula:
                              '• Direct Attainment(CO) = Average of the levels of all conducted exams that tested the CO\n• An exam with no marks entered is skipped, not counted as Level 0',
                          description:
                              'Aggregates all direct in-semester and end-semester assessments that tested that specific CO.',
                          color: const Color(0xFF0891B2),
                        ),
                        const SizedBox(height: 14),
                        _buildFormulaCard(
                          title: '6. Final CO Attainment & Target Benchmark',
                          formula:
                              '• Final CO Attainment = (Direct weight × Direct) + (Indirect weight × Indirect Survey), weights from Rules\n• If no survey answers were entered for a CO, Final = Direct only\n• Status: ATTAINED if Final Attainment ≥ Target Level, else NOT ATTAINED\n• Overall Course Attainment = average of Final CO Attainment over the COs that have exam data',
                          description:
                              'Applies the direct / indirect split chosen in Rules (for example 80/20 or 90/10).',
                          color: const Color(0xFF2563EB),
                        ),
                        const SizedBox(height: 14),
                        _buildFormulaCard(
                          title: '7. Program Outcome (PO & PSO) Attainment',
                          formula:
                              '• Correlation Sum = ∑ (Correlation_i) over all COs of the course\n• If Correlation Sum > 0:\n    PO Attainment = ∑ (Correlation_i × Final CO Attainment_i) / Correlation Sum\n• If Correlation Sum == 0:\n    Not Mapped (N/A)',
                          description:
                              'Correlation weights (1: Low, 2: Medium, 3: High) from the master matrix weigh each CO’s final attainment to determine institutional PO attainment.',
                          color: const Color(0xFFBE185D),
                        ),
                      ],
                    ),
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                  decoration: const BoxDecoration(
                    border: Border(top: BorderSide(color: AppColors.border)),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                            backgroundColor: AppColors.primary,
                            foregroundColor: Colors.white),
                        onPressed: () => Navigator.of(ctx).pop(),
                        child: const Text('Got it!'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildFormulaCard({
    required String title,
    required String formula,
    required String description,
    required Color color,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.35)),
        boxShadow: [
          BoxShadow(
              color: color.withValues(alpha: 0.04),
              blurRadius: 6,
              offset: const Offset(0, 2)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 4,
                height: 18,
                decoration: BoxDecoration(
                    color: color, borderRadius: BorderRadius.circular(2)),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 13.5,
                      color: color),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: AppColors.surfaceVariant.withValues(alpha: 0.4),
              borderRadius: BorderRadius.circular(6),
              border:
                  Border.all(color: AppColors.border.withValues(alpha: 0.5)),
            ),
            child: Text(
              formula,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: AppColors.textPrimary,
                height: 1.45,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            description,
            style: const TextStyle(
                fontSize: 11.5, color: AppColors.textSecondary, height: 1.3),
          ),
        ],
      ),
    );
  }

  // ─── COURSE SETUP (asked once, then locked) ─────────────────────────────────

  double? _sNum(String key) => double.tryParse(_sc![key]!.text.trim());

  void _initSetupForm() {
    final r = _repository;
    final had = r.bandL3Min > 0; // true when coming back through "Reset setup"
    String pre(double v) => (had && v > 0) ? _fmtNum(v) : '';
    final cfg = r.config;
    _sOn = {for (final e in CopoRepository.examNames) e: r.isExamConducted(e)};
    _sc = {
      'total': TextEditingController(text: pre(r.courseTotalMarks)),
      for (final e in CopoRepository.examNames)
        'm_$e': TextEditingController(text: pre(r.examMaxMarks(e))),
      'pass': TextEditingController(text: pre(cfg.passingThresholdPercent)),
      'l3': TextEditingController(text: pre(r.bandL3Min)),
      'l2': TextEditingController(text: pre(r.bandL2Min)),
      'l1': TextEditingController(text: pre(r.bandL1Min)),
      'direct': TextEditingController(text: pre(cfg.directWeightPercent)),
      'indirect': TextEditingController(text: had ? _fmtNum(cfg.indirectWeightPercent) : ''),
      'target': TextEditingController(text: pre(cfg.targetBenchmark)),
    };
    _setupError = null;
  }

  Widget _setupField(String key, String label,
      {String suffix = '%', String? hint, double width = 150, bool enabled = true}) {
    return SizedBox(
      width: width,
      child: TextField(
        controller: _sc![key],
        enabled: enabled,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          suffixText: suffix,
          isDense: true,
          border: const OutlineInputBorder(),
        ),
        onChanged: (_) => setState(() => _setupError = null),
      ),
    );
  }

  Widget _setupCard(String number, String title, String subtitle, Widget child) {
    return Card(
      margin: const EdgeInsets.only(bottom: 14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('$number. $title',
                style: AppTypography.h3.copyWith(fontWeight: FontWeight.bold)),
            const SizedBox(height: 4),
            Text(subtitle,
                style: const TextStyle(
                    fontSize: 12.5, color: AppColors.textSecondary)),
            const SizedBox(height: 14),
            child,
          ],
        ),
      ),
    );
  }

  Widget _buildSetupGate() {
    if (_sc == null) _initSetupForm();
    final names = CopoRepository.examNames;
    final l3 = _sNum('l3'), l2 = _sNum('l2'), l1 = _sNum('l1');
    final pass = _sNum('pass');
    String rng(double? a, double? b) =>
        (a == null || b == null) ? '…' : '${_fmtNum(a)}% – ${_fmtNum(b)}%';
    final passTxt = pass == null ? 'the pass mark' : '${_fmtNum(pass)}% of maximum marks';

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        // Shown as a tab inside the main shell (a Scaffold already exists above) -> the shell header covers the status bar.
        primary: Scaffold.maybeOf(context) == null,
        backgroundColor: AppColors.primary,
        foregroundColor: Colors.white,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back to subjects',
          onPressed: () => setState(() => _hasStartedMapping = false),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Set the rules for this course',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            Text('${_repository.master.courseCode} · ${_repository.master.courseName}',
                style: const TextStyle(fontSize: 11, color: Colors.white70),
                overflow: TextOverflow.ellipsis),
          ],
        ),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 780),
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                Container(
                  padding: const EdgeInsets.all(14),
                  margin: const EdgeInsets.only(bottom: 14),
                  decoration: BoxDecoration(
                    color: AppColors.primarySoft,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Text(
                    'Fill in every value below before any marks are entered. Once you confirm, the rules are locked for this course so the calculation stays consistent. (You can still unlock them later with "Reset setup" — your marks are kept.)',
                    style: TextStyle(fontSize: 12.5, height: 1.35),
                  ),
                ),
                _setupCard('1', 'Maximum marks',
                    'Enter the total marks of this course, then the maximum marks of each exam. The exam marks must add up to the course total. Switch off an exam that was not conducted (its marks are then left out). Direct attainment of a CO is the plain average of the levels of all conducted exams that tested it.',
                    Column(children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: _setupField('total', 'Course total marks',
                            suffix: 'marks', hint: 'e.g. 100', width: 220),
                      ),
                      const SizedBox(height: 14),
                      for (final e in names)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Row(children: [
                            Switch(
                              value: _sOn[e] == true,
                              onChanged: (v) => setState(() {
                                _sOn[e] = v;
                                _setupError = null;
                              }),
                            ),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(_examLabel(e),
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w600)),
                                  if (_sOn[e] != true)
                                    const Text('Not conducted',
                                        style: TextStyle(
                                            fontSize: 11.5,
                                            color: AppColors.textSecondary)),
                                ],
                              ),
                            ),
                            _setupField('m_$e', 'Max marks',
                                suffix: 'marks',
                                hint: 'e.g. 20',
                                width: 140,
                                enabled: _sOn[e] == true),
                          ]),
                        ),
                      Builder(builder: (_) {
                        final total = _sNum('total');
                        final sum = names
                            .where((e) => _sOn[e] == true)
                            .fold<double>(0, (a, e) => a + (_sNum('m_$e') ?? 0));
                        final ok = total != null && total > 0 && (sum - total).abs() < 0.001;
                        return Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: ok ? AppColors.surfaceVariant : AppColors.warningLight,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                              'Exam marks added up: ${_fmtNum(sum)} / ${total == null ? '…' : _fmtNum(total)}'
                              '${ok ? '  ✓' : '  (must equal the course total)'}',
                              style: const TextStyle(fontWeight: FontWeight.w600)),
                        );
                      }),
                    ])),
                _setupCard('2', 'Pass mark (applies to ISE, MSE and ESE)',
                    'A student is counted as "passed" in a question or exam when marks are at least this % of the maximum marks.',
                    _setupField('pass', 'Pass mark', hint: 'e.g. 50', width: 200)),
                _setupCard('3', 'Attainment levels (% of students who passed)',
                    'Enter the % of students who must score at least the pass mark for each level. One set of levels is used for the whole course.',
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(spacing: 12, runSpacing: 12, children: [
                          _setupField('l3', 'Level 3 starts at', hint: 'e.g. 81'),
                          _setupField('l2', 'Level 2 starts at', hint: 'e.g. 61'),
                          _setupField('l1', 'Level 1 starts at', hint: 'e.g. 40'),
                        ]),
                        const SizedBox(height: 12),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: AppColors.surfaceVariant,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('Level 3: ${rng(l3, l3 == null ? null : 100)} of students must score ≥ $passTxt'),
                              Text('Level 2: ${rng(l2, l3 == null ? null : l3 - 1)}'),
                              Text('Level 1: ${rng(l1, l2 == null ? null : l2 - 1)}'),
                              Text('Level 0: ${l1 == null ? '…' : 'below ${_fmtNum(l1)}%'}'),
                            ],
                          ),
                        ),
                      ],
                    )),
                _setupCard('4', 'Direct and Indirect weights',
                    'Final CO attainment = Direct × weight + Indirect (course exit survey) × weight. Use Indirect 0% and Direct 100% if no survey is taken.',
                    Wrap(spacing: 12, runSpacing: 12, children: [
                      _setupField('direct', 'Direct (exams)', hint: 'e.g. 80'),
                      _setupField('indirect', 'Indirect (survey)', hint: 'e.g. 20'),
                    ])),
                _setupCard('5', 'Target attainment',
                    'A CO is "attained" when its final attainment is at least this value (out of 3).',
                    _setupField('target', 'Target', suffix: '/ 3', hint: 'e.g. 2.0', width: 200)),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.warningLight,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.lock_outline, size: 18),
                      SizedBox(width: 8),
                      Expanded(
                          child: Text(
                              'After you confirm, these rules cannot be changed while you work. Please check them carefully.',
                              style: TextStyle(fontSize: 12.5))),
                    ],
                  ),
                ),
                if (_setupError != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(_setupError!,
                        style: const TextStyle(
                            color: AppColors.error, fontWeight: FontWeight.w600)),
                  ),
                const SizedBox(height: 14),
                Align(
                  alignment: Alignment.centerRight,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.secondary,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 22, vertical: 14),
                    ),
                    icon: const Icon(Icons.lock_outline),
                    label: const Text('Confirm and lock rules'),
                    onPressed: _confirmSetup,
                  ),
                ),
                const SizedBox(height: 30),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _confirmSetup() async {
    final names = CopoRepository.examNames;
    final examMarks = <String, double?>{
      for (final e in names) e: _sOn[e] == true ? _sNum('m_$e') : 0.0,
    };
    final msg = CopoRepository.validateSetup(
      conducted: _sOn,
      totalMarks: _sNum('total'),
      examMarks: examMarks,
      passPct: _sNum('pass'),
      l3Min: _sNum('l3'),
      l2Min: _sNum('l2'),
      l1Min: _sNum('l1'),
      directPct: _sNum('direct'),
      indirectPct: _sNum('indirect'),
      target: _sNum('target'),
    );
    if (msg != null) {
      setState(() => _setupError = msg);
      await _showAlert('Complete the setup', msg);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Lock these rules?'),
        content: const Text(
            'They will stay fixed for this course while you enter marks and calculate attainment.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Check again')),
          ElevatedButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Lock rules')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _repository.lockSetup(
        conducted: _sOn,
        totalMarks: _sNum('total')!,
        examMarks: examMarks,
        passPct: _sNum('pass')!,
        l3Min: _sNum('l3')!,
        l2Min: _sNum('l2')!,
        l1Min: _sNum('l1')!,
        directPct: _sNum('direct')!,
        indirectPct: _sNum('indirect')!,
        target: _sNum('target')!,
      );
      _sc = null;
      _resetTabs();
      _refreshReport();
    });
  }

  String _bandSummary() {
    final r = _repository;
    if (r.bandL3Min <= 0) return 'Levels not set';
    return 'L3: ${_fmtNum(r.bandL3Min)}–100% · L2: ${_fmtNum(r.bandL2Min)}–${_fmtNum(r.bandL3Min - 1)}% · L1: ${_fmtNum(r.bandL1Min)}–${_fmtNum(r.bandL2Min - 1)}%';
  }

  /// Read-only summary of the locked rules, with a warned "Reset setup".
  Future<void> _showAttainmentConfigDialog() async {
    final r = _repository;
    final cfg = r.config;
    Widget row(String a, String b) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(
                width: 130,
                child: Text(a,
                    style: const TextStyle(
                        color: AppColors.textSecondary, fontSize: 12.5))),
            Expanded(
                child: Text(b,
                    style: const TextStyle(
                        fontWeight: FontWeight.w600, fontSize: 13))),
          ]),
        );
    final reset = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(children: [
          const Icon(Icons.lock_outline, size: 20),
          const SizedBox(width: 8),
          Expanded(child: Text('Rules for ${r.master.courseCode} (locked)')),
        ]),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                row('Course total', '${_fmtNum(r.courseTotalMarks > 0 ? r.courseTotalMarks : r.examMarksTotal)} marks'),
                for (final e in CopoRepository.examNames)
                  row(_examLabel(e),
                      r.isExamConducted(e) ? '${_fmtNum(r.examMaxMarks(e))} marks' : 'Not conducted'),
                const Divider(),
                row('Pass mark', '≥ ${_fmtNum(cfg.passingThresholdPercent)}% of maximum marks'),
                row('Levels (% of students)', _bandSummary()),
                row('Direct / Indirect', '${_fmtNum(cfg.directWeightPercent)}% / ${_fmtNum(cfg.indirectWeightPercent)}%'),
                row('Target', '${cfg.targetBenchmark.fixed2} / 3'),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            style: TextButton.styleFrom(foregroundColor: AppColors.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Reset setup…'),
          ),
          ElevatedButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Close')),
        ],
      ),
    );
    if (reset == true && mounted) await _confirmResetSetup();
  }

  Future<void> _confirmResetSetup() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Reset the setup?'),
        content: const Text(
            'This unlocks the rules and clears the calculated results. The marks and survey numbers you entered stay. You must confirm the setup again before the report is shown.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          ElevatedButton(
              style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.error,
                  foregroundColor: Colors.white),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Reset setup')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _repository.resetSetup();
      _sc = null;
      _resetTabs();
    });
  }

  // ─── MANUAL MARK ENTRY HELPERS ──────────────────────────────────────────────

  String? _markError(String? v, double max) {
    final t = (v ?? '').trim();
    if (t.isEmpty) return null;
    final n = double.tryParse(t);
    if (n == null) return 'Number only';
    if (n < 0 || n > max) return '0–${_fmtNum(max)}';
    return null;
  }

  void _onIseMarkChanged(IseExamData exam, StudentIseScore item, String val) {
    final key = '${exam.examType}|${item.rollNo}';
    final t = val.trim();
    final n = double.tryParse(t);
    if (t.isEmpty) {
      _cellErrors.remove(key);
      item.marks = null;
    } else if (n == null || n < 0 || n > exam.maxMarks) {
      _cellErrors.add(key);
      item.marks = null;
    } else {
      _cellErrors.remove(key);
      item.marks = n;
    }
    _recalculateSoon();
  }

  StudentQuestionScore _scoreFor(QuestionWiseExamData exam, String roll) {
    var i = exam.studentScores.indexWhere((s) => s.rollNo == roll);
    if (i == -1) {
      exam.studentScores.add(StudentQuestionScore(rollNo: roll, scores: {}));
      i = exam.studentScores.length - 1;
    }
    return exam.studentScores[i];
  }

  void _onQuestionMarkChanged(
      QuestionWiseExamData exam, QuestionConfig q, String roll, String val) {
    final key = '${exam.examType}|$roll|${q.questionId}';
    final t = val.trim();
    final n = double.tryParse(t);
    final sc = _scoreFor(exam, roll);
    if (t.isEmpty) {
      _cellErrors.remove(key);
      sc.scores[q.questionId] = null;
    } else if (n == null || n < 0 || n > q.maxMarks) {
      _cellErrors.add(key);
      sc.scores[q.questionId] = null;
    } else {
      _cellErrors.remove(key);
      sc.scores[q.questionId] = n;
    }
    _recalculateSoon();
  }

  Widget _buildMaxMarksField(IseExamData exam) {
    return SizedBox(
      width: 130,
      child: TextFormField(
        key: ValueKey('max_${exam.examType}_$_marksEpoch'),
        initialValue: _fmtNum(exam.maxMarks),
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
        readOnly: _repository.setupLocked && !_repository.isSampleData,
        decoration: InputDecoration(
            labelText: 'Max marks',
            helperText: _repository.setupLocked && !_repository.isSampleData ? 'Set in course rules' : null,
            isDense: true,
            border: const OutlineInputBorder()),
        onChanged: (v) {
          final n = double.tryParse(v.trim());
          if (n != null && n > 0) {
            exam.maxMarks = n;
            _recalculate();
          }
        },
      ),
    );
  }

  Widget _mapCoWarning(String text) => Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: AppColors.warningLight,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(children: [
          const Icon(Icons.warning_amber_rounded, size: 18),
          const SizedBox(width: 8),
          Expanded(
              child: Text(text,
                  style: const TextStyle(
                      fontSize: 12.5, fontWeight: FontWeight.w600))),
        ]),
      );

  Widget _buildNotConductedTab(String exam, int stepIndex) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Card(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(22),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.event_busy_outlined,
                      size: 30, color: AppColors.textSecondary),
                  const SizedBox(height: 10),
                  Text('${_examLabel(exam)} was not conducted',
                      style: AppTypography.h3.copyWith(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 6),
                  const Text(
                      'You marked this exam as "Not conducted" in the setup, so it is left out of the calculation. No marks are needed here. To change this, open Rules and use "Reset setup".',
                      style: TextStyle(color: AppColors.textSecondary)),
                ],
              ),
            ),
          ),
          const SizedBox(height: 24),
          _buildTabStepFooter(stepIndex),
          const SizedBox(height: 30),
        ],
      ),
    );
  }

  /// Per-student, per-question marks table for MSE / ESE.
  Widget _buildQuestionMarksEntry(QuestionWiseExamData exam) {
    final roster = _repository.roster;
    const rollW = 80.0, nameW = 190.0, qW = 92.0;
    return Card(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Step 2: Student marks',
                style: AppTypography.h3.copyWith(fontWeight: FontWeight.bold)),
            const SizedBox(height: 4),
            Text(
                'Type each student\'s marks for every question (leave blank if absent or not attempted), or upload the sheet above.',
                style: AppTypography.caption
                    .copyWith(color: AppColors.textSecondary)),
            const SizedBox(height: 12),
            if (roster.isEmpty)
              const Text('Add students in Roll Call first.',
                  style: TextStyle(color: AppColors.error))
            else if (exam.questions.isEmpty)
              const Text('Add questions above first.',
                  style: TextStyle(color: AppColors.textSecondary))
            else
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SizedBox(
                  width: rollW + nameW + qW * exam.questions.length + 8,
                  child: Column(
                    children: [
                      Container(
                        color: AppColors.primarySoft,
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Row(children: [
                          const SizedBox(
                              width: rollW,
                              child: Text('Roll No',
                                  style: TextStyle(fontWeight: FontWeight.bold))),
                          const SizedBox(
                              width: nameW,
                              child: Text('Student',
                                  style: TextStyle(fontWeight: FontWeight.bold))),
                          for (final q in exam.questions)
                            SizedBox(
                                width: qW,
                                child: Text(
                                    '${q.questionId} (${_fmtNum(q.maxMarks)})',
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                        fontWeight: FontWeight.bold))),
                        ]),
                      ),
                      // Lazy rows: only the students visible on screen are built.
                      SizedBox(
                        height: (roster.length * 58.0).clamp(160.0, 520.0),
                        child: ListView.builder(
                          itemCount: roster.length,
                          itemBuilder: (context, rowIdx) {
                        final st = roster[rowIdx];
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(
                                  width: rollW,
                                  child: Padding(
                                    padding: const EdgeInsets.only(top: 10),
                                    child: Text(st.rollNo,
                                        style: const TextStyle(
                                            fontWeight: FontWeight.bold)),
                                  )),
                              SizedBox(
                                  width: nameW,
                                  child: Padding(
                                    padding: const EdgeInsets.only(top: 10),
                                    child: Text(st.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis),
                                  )),
                              for (final q in exam.questions)
                                SizedBox(
                                  width: qW,
                                  child: Padding(
                                    padding:
                                        const EdgeInsets.symmetric(horizontal: 4),
                                    child: TextFormField(
                                      key: ValueKey(
                                          '${_marksEpoch}_${exam.examType}_${st.rollNo}_${q.questionId}'),
                                      initialValue: () {
                                        final m = _scoreFor(exam, st.rollNo)
                                            .scores[q.questionId];
                                        return m == null ? '' : _fmtNum(m);
                                      }(),
                                      keyboardType:
                                          const TextInputType.numberWithOptions(
                                              decimal: true),
                                      textAlign: TextAlign.center,
                                      autovalidateMode: AutovalidateMode.always,
                                      validator: (v) => _markError(v, q.maxMarks),
                                      decoration: const InputDecoration(
                                        isDense: true,
                                        contentPadding: EdgeInsets.symmetric(
                                            horizontal: 4, vertical: 9),
                                        border: OutlineInputBorder(),
                                        errorStyle: TextStyle(fontSize: 10),
                                      ),
                                      onChanged: (v) => _onQuestionMarkChanged(
                                          exam, q, st.rollNo, v),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Lets the faculty type the question as printed on the paper (optional, printed in the report).
  Future<void> _editQuestionText(QuestionConfig q) async {
    final ctl = TextEditingController(text: q.text);
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Question ${q.questionId} text'),
        content: SizedBox(
          width: 520,
          child: TextField(
            controller: ctl,
            autofocus: true,
            minLines: 3,
            maxLines: 8,
            decoration: const InputDecoration(
                hintText: 'Type or paste the question (optional)',
                border: OutlineInputBorder()),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctl.text.trim()), child: const Text('Save')),
        ],
      ),
    );
    ctl.dispose();
    if (saved == null || !mounted) return;
    setState(() => q.text = saved);
    _repository.scheduleSave();
  }

  Future<void> _downloadExcelReport() async {
    _flushRecalc();
    final current = _cachedReport;
    Map<String, String>? header;
    if (current != null) {
      final edited = await _confirmReportDetails(current);
      if (edited == null || !mounted) return;
      _repository.scheduleSave();
      header = edited.toEditableMap();
    }
    _toast('Preparing the Excel report…');
    final (bytes, error) = await _repository.exportExcelBytes(header);
    if (!mounted) return;
    if (bytes == null) {
      _toast(error ?? 'Could not create the Excel report.', error: true);
      return;
    }
    CopoSpreadsheetService.downloadBytes(
        '${_repository.master.courseCode}_CO_PO_Attainment.xlsx',
        bytes,
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet');
    _toast('Excel report downloaded (tables and charts).');
  }

  /// Report details that must be known before a report is made.
  static const List<String> _requiredDetailKeys = [
    'collegeName', 'department', 'facultyName', 'academicYear', 'semester'
  ];

  /// Value from (1) what the faculty confirmed / edited, (2) the uploaded sheets,
  /// (3) what the app reliably knows. Empty = not known.
  String _knownDetail(String key) {
    String v(String? x) => (x ?? '').trim();
    final saved = v(_repository.reportDetails[key]);
    if (saved.isNotEmpty) return saved;
    final fromSheet = v(_repository.sheetDetails[key]);
    if (fromSheet.isNotEmpty) return fromSheet;
    switch (key) {
      case 'collegeName':
        return InstitutionInfo.collegeName == 'ENOSIS' ? '' : InstitutionInfo.collegeName;
      case 'department':
        final d = _departmentLine.trim();
        return d.isEmpty ? '' : (d.toLowerCase().startsWith('department') ? d : 'Department of $d');
      case 'facultyName':
        return v(_repository.master.facultyInCharge).isNotEmpty
            ? v(_repository.master.facultyInCharge)
            : v(AuthSession.fullName);
      case 'semester':
        return v(_selectedCourse.semester);
      case 'className':
        return v(_selectedCourse.year);
      case 'instructorName':
        return _knownDetail('facultyName');
    }
    return '';
  }

  List<String> _missingDetailKeys() =>
      [for (final k in _requiredDetailKeys) if (_knownDetail(k).isEmpty) k];

  /// Builds the report header: confirmed edits > details found in the sheets > app defaults.
  ReportHeader _buildReportHeader(CopoAttainmentReport report) {
    final h = ReportHeader(
      logoText: _knownDetail('logoText'),
      collegeName: _knownDetail('collegeName'),
      department: _knownDetail('department'),
      tagline: _knownDetail('tagline'),
      className: _knownDetail('className'),
      // the academic year of the course record is only a guess until it is confirmed or found in a sheet
      academicYear: _knownDetail('academicYear').isNotEmpty
          ? _knownDetail('academicYear')
          : _repository.master.academicYear,
      semester: _knownDetail('semester'),
      facultyName: _knownDetail('facultyName'),
      instructorName: _knownDetail('instructorName'),
      expert1: _knownDetail('expert1'),
      expert2: _knownDetail('expert2'),
      hodName: _knownDetail('hodName'),
    );
    final m = _repository;
    h.ise1Cos = m.ise1.mappedCos.join(', ');
    h.ise2Cos = m.ise2.mappedCos.join(', ');
    h.ise1Max = m.ise1.maxMarks;
    h.ise2Max = m.ise2.maxMarks;
    h.conducted = Map<String, bool>.from(m.examConducted);
    h.examWeights = {for (final e in CopoRepository.examNames) e: m.examMaxMarks(e)};
    h.courseTotalMarks = m.courseTotalMarks > 0 ? m.courseTotalMarks : m.examMarksTotal;
    h.coDescriptions = List<String>.from(m.coDescriptions);
    h.roster = List<StudentRosterItem>.from(m.roster);
    h.survey = [
      for (final r in m.surveyResponses)
        ExitSurveyCoData(
            coId: r.coId,
            stronglyAgree3: r.stronglyAgree3,
            agree2: r.agree2,
            neutral1: r.neutral1)
    ];
    h.questionTexts = {
      for (final q in m.mse.questions) 'MSE|${q.questionId}': q.text,
      for (final q in m.ese.questions) 'ESE|${q.questionId}': q.text,
    };
    return h;
  }

  /// The report preview dialog: shows every detail, marks what is still missing and lets the
  /// faculty enter or confirm it. Returns null when cancelled.
  Future<ReportHeader?> _showReportDetailsDialog(ReportHeader header, {List<String> missing = const []}) {
    // key -> [label, value, required?]
    final fields = <String, List<Object>>{
      'collegeName': ['College name', header.collegeName, true],
      'department': ['Department', header.department, true],
      'tagline': ['Approval / affiliation line (optional)', header.tagline, false],
      'className': ['Class (e.g. T.Y. CSE)', header.className, false],
      'academicYear': ['Academic year', header.academicYear, true],
      'semester': ['Semester', header.semester, true],
      'facultyName': ['Faculty name', header.facultyName, true],
      'instructorName': ['Course instructor name', header.instructorName, false],
      'expert1': ['Course expert 1 (optional)', header.expert1, false],
      'expert2': ['Course expert 2 (optional)', header.expert2, false],
      'hodName': ['HOD name', header.hodName, false],
      'logoText': ['Logo text (optional)', header.logoText, false],
    };
    final controllers = {
      for (final e in fields.entries) e.key: TextEditingController(text: e.value[1] as String),
    };
    String? error;
    return showDialog<ReportHeader>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Report details'),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    missing.isEmpty
                        ? 'Check the details printed on the report. Details found in your uploaded sheets are already filled in.'
                        : 'Some details were not found in your sheets. Please enter them (marked *) so the report is complete.',
                    style: const TextStyle(fontSize: 12.5),
                  ),
                  const SizedBox(height: 12),
                  for (final e in fields.entries)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: TextField(
                        controller: controllers[e.key],
                        onChanged: (_) {
                          if (error != null) setDlg(() => error = null);
                        },
                        decoration: InputDecoration(
                          labelText: (e.value[2] as bool) ? '${e.value[0]} *' : e.value[0] as String,
                          border: const OutlineInputBorder(),
                          isDense: true,
                          errorText: (error != null &&
                                  (e.value[2] as bool) &&
                                  controllers[e.key]!.text.trim().isEmpty)
                              ? 'Required'
                              : null,
                        ),
                      ),
                    ),
                  if (error != null)
                    Text(error!, style: const TextStyle(color: AppColors.error, fontSize: 12)),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            ElevatedButton(
              onPressed: () {
                final emptyRequired = [
                  for (final e in fields.entries)
                    if ((e.value[2] as bool) && controllers[e.key]!.text.trim().isEmpty) e.key
                ];
                if (emptyRequired.isNotEmpty) {
                  setDlg(() => error = 'Please fill the fields marked *.');
                  return;
                }
                header.applyEditableMap({
                  for (final e in controllers.entries) e.key: e.value.text.trim(),
                });
                Navigator.pop(ctx, header);
              },
              child: const Text('Save & continue'),
            ),
          ],
        ),
      ),
    );
  }

  /// Used by "Print / PDF" and "Download Excel": opens the dialog only when something is missing.
  Future<ReportHeader?> _confirmReportDetails(CopoAttainmentReport report) async {
    final header = _buildReportHeader(report);
    final missing = _missingDetailKeys();
    if (missing.isEmpty) return header;
    final edited = await _showReportDetailsDialog(header, missing: missing);
    if (edited != null) _repository.reportDetails = {..._repository.reportDetails, ...edited.toEditableMap()};
    return edited;
  }

  /// The "Edit report details" button: always opens the dialog.
  Future<void> _editReportDetails(CopoAttainmentReport report) async {
    final edited = await _showReportDetailsDialog(_buildReportHeader(report));
    if (edited == null || !mounted) return;
    setState(() => _repository.reportDetails = {..._repository.reportDetails, ...edited.toEditableMap()});
    _repository.scheduleSave();
    _toast('Report details saved.');
  }

  Future<void> _exportPdfReport(CopoAttainmentReport staleReport) async {
    _flushRecalc();
    final report = _cachedReport ?? staleReport;
    final edited = await _confirmReportDetails(report);
    if (edited == null || !mounted) return;
    _repository.scheduleSave();
    CopoPdfService.generateAndOpenReportPdf(
      report: report,
      config: _repository.config,
      course: _selectedCourse,
      header: edited,
    );
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
            'Opening printable CO-PO Attainment Report. Use "Print / Save as PDF" in your browser.'),
        backgroundColor: AppColors.primary,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }
}
