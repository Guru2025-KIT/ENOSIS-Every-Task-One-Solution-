import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:file_picker/file_picker.dart';
import '../../utils/timetable_views.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:universal_html/html.dart' as html;
import '../../../../core/auth/auth_session.dart';
import '../../../dashboard/presentation/providers/dashboard_provider.dart';
import '../../../faculty_insights/presentation/providers/sli_end_provider.dart';
import '../../../faculty_insights/presentation/providers/sli_mid_provider.dart';
import '../../../faculty_insights/presentation/providers/sli_pre_provider.dart';
import '../../models/teaching_assignment.dart';
import '../../models/timetable_constraint.dart';
import '../../providers/timetable_provider.dart';
import '../widgets/timetable_export_dialog.dart';
import 'timetable_display_screen.dart';

class GenerateTimetableScreen extends StatefulWidget {
  const GenerateTimetableScreen({super.key});

  @override
  State<GenerateTimetableScreen> createState() => _GenerateTimetableScreenState();
}

class _GenerateTimetableScreenState extends State<GenerateTimetableScreen> with TickerProviderStateMixin {
  String? _selectedDivision;
  // which view the PDF / Excel download is for: class | faculty | lab | room
  String _exportView = 'class';
  String? _exportTarget;
  bool _isSaving = false;
  bool _isExporting = false;
  bool _isSolvingInteractive = false;
  int _currentSolverStepIndex = 0;
  String _solverStatusMessage = 'Initializing solver...';
  String? _relaxationBannerMessage;
  Map<String, dynamic>? _lastShiftedSlot;
  Timer? _stepTimer;
  late AnimationController _pulseController;
  final ScrollController _gridScrollController = ScrollController();

  final List<String> _solverPhases = [
    'Validating Faculty Workload & Course Assignments...',
    'Checking Classroom & Laboratory Capacities...',
    'Analyzing Faculty Unavailability & Department Constraints...',
    'Balancing Multi-Day Schedule (Monday to Saturday)...',
    'Executing OR-Tools CP-SAT Optimization Solver...',
  ];

  Future<void> _rebalanceWithMovedSlot() async {
    if (_lastShiftedSlot == null) return;
    final provider = context.read<TimetableProvider>();
    final shifted = _lastShiftedSlot!;
    final cls = shifted['className'] as String;
    final sourceKey = shifted['sourceKey'] as String? ?? '';
    final targetKey = shifted['targetKey'] as String? ?? '';
    final subj = shifted['subject'] as String? ?? 'Subject';

    final result = provider.resolveLocalConflicts(
      className: cls,
      sourceKey: sourceKey,
      targetKey: targetKey,
    );

    final int conflictsCount = result['conflicts'] as int? ?? 0;
    final List<String> notes = (result['notes'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? [];

    setState(() {
      _lastShiftedSlot = null;
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          conflictsCount > 0
              ? 'Rebalanced! Automatically resolved $conflictsCount conflict(s): ${notes.join("; ")}'
              : 'Swapped "$subj" cleanly. All other lectures remain intact with zero clashes.',
        ),
        backgroundColor: const Color(0xFF0F172A),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _stepTimer?.cancel();
    _pulseController.dispose();
    _gridScrollController.dispose();
    super.dispose();
  }

  void _startSolverProgressAnimation() {
    _currentSolverStepIndex = 0;
    _solverStatusMessage = _solverPhases[0];
    _stepTimer?.cancel();
    _stepTimer = Timer.periodic(const Duration(milliseconds: 900), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_currentSolverStepIndex < _solverPhases.length - 1) {
        setState(() {
          _currentSolverStepIndex++;
          _solverStatusMessage = _solverPhases[_currentSolverStepIndex];
        });
      }
    });
  }

  Future<void> _executeGenerationWithAutoRelaxation() async {
    if (!AuthSession.canAccessTimetableGeneration) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Timetable generation is restricted to administrators and designated timetable coordinators.'),
          backgroundColor: Color(0xFFEF4444),
        ),
      );
      return;
    }
    setState(() {
      _isSolvingInteractive = true;
      _relaxationBannerMessage = null;
    });
    _startSolverProgressAnimation();

    final provider = context.read<TimetableProvider>();

    try {
      await provider.generateTimetable();

      // No automatic second attempt: the request would be identical, only slower. A failure is explained below.

      if (provider.generatedTimetable.isNotEmpty) {
        if (_selectedDivision == null || !provider.generatedTimetable.containsKey(_selectedDivision)) {
          _selectedDivision = provider.generatedTimetable.keys.first;
        }
        try {
          context.read<DashboardProvider>().loadDashboard();
          context.read<SliPreProvider>().fetchTeachingContexts();
          context.read<SliMidProvider>().fetchTeachingContexts();
          context.read<SliEndProvider>().fetchTeachingContexts();
        } catch (_) {}
      }
    } finally {
      _stepTimer?.cancel();
      if (mounted) {
        setState(() {
          _isSolvingInteractive = false;
        });
      }
    }
  }

  static const _viewNames = {'class': 'Class', 'faculty': 'Faculty', 'lab': 'Lab', 'room': 'Classroom'};

  /// The grids of the chosen download view (class grids as they are; faculty / lab / classroom derived from them).
  Map<String, Map<String, List<String>>> _gridsForExport(TimetableProvider provider) {
    final classGrids = Map<String, Map<String, List<String>>>.from(provider.generatedTimetable);
    if (_exportView == 'class') return classGrids;
    return buildTimetableViews(classGrids).byKind(_exportView);
  }

  Future<void> _downloadTimetable(String format, {bool downloadAll = false}) async {
    final provider = context.read<TimetableProvider>();
    final view = _exportView;
    final grids = _gridsForExport(provider);
    if (grids.isEmpty) {
      _toast('There is nothing to download for the ${_viewNames[view]!.toLowerCase()} view yet.');
      return;
    }
    final sortedKeys = grids.keys.toList()..sort();
    final targetClass = view == 'class'
        ? (_selectedDivision != null && grids.containsKey(_selectedDivision) ? _selectedDivision! : sortedKeys.first)
        : (_exportTarget != null && grids.containsKey(_exportTarget) ? _exportTarget! : sortedKeys.first);
    final viewType = view == 'lab' ? 'room' : view; // the server knows class | faculty | room
    ExportOptions? pdfOptions;
    if (format == 'pdf') {
      // Preview + edit heading / class teachers / HOD signature BEFORE the PDF is produced.
      final cfg = provider.scheduleConfig;
      pdfOptions = await showTimetableExportDialog(
        context,
        grids: grids,
        days: provider.days,
        slots: provider.timeSlots,
        viewType: viewType,
        initialTarget: targetClass,
        allClasses: downloadAll,
        defaults: {
          'institute': cfg?.collegeName ?? '',
          'department': cfg?.departmentName ?? '',
          'academic_year': cfg?.academicYear ?? '',
          'semester': cfg?.semester ?? '',
        },
      );
      if (pdfOptions == null) return; // cancelled
    }
    if (!mounted) return;
    setState(() => _isExporting = true);
    final viewTitle = downloadAll ? 'All ${_viewNames[view]} Timetables' : '${_viewNames[view]} Timetable - $targetClass';
    final days = provider.days;
    final timeSlots = provider.timeSlots.map((s) => {
      'slot_number': s.lectureNumber,
      'lecture_number': s.lectureNumber,
      'start_time': s.startTime,
      'end_time': s.endTime,
      'is_break': s.isBreak,
      'label': s.isBreak ? (s.label.isNotEmpty ? s.label : 'Break') : 'Slot ${s.lectureNumber}'
    }).toList();
    final Map<String, dynamic>? gridData = grids.containsKey(targetClass)
        ? Map<String, dynamic>.from(grids[targetClass]!)
        : null;
    final Map<String, dynamic>? multiGrid = downloadAll ? Map<String, dynamic>.from(grids) : null;

    try {
      final List<int> bytes = format == 'pdf'
          ? await provider.exportPdf(
              viewTitle: viewTitle,
              viewType: viewType,
              target: downloadAll ? 'ALL' : targetClass,
              days: days,
              timeSlots: timeSlots,
              gridData: downloadAll ? null : gridData,
              allClasses: downloadAll,
              multiGridData: Map<String, dynamic>.from(grids),
              header: pdfOptions?.header,
              classTeachers: pdfOptions?.classTeachers,
              signatures: pdfOptions?.signatures,
              classes: pdfOptions?.classes,
            )
          : await provider.exportExcel(
              viewTitle: viewTitle,
              viewType: viewType,
              target: downloadAll ? 'ALL' : targetClass,
              days: days,
              timeSlots: timeSlots,
              gridData: downloadAll ? null : gridData,
              allClasses: downloadAll,
              multiGridData: multiGrid,
            );

      if (bytes.isNotEmpty) {
        final sanitizedTitle = viewTitle.replaceAll(RegExp(r'[^\w\s-]'), '').replaceAll(' ', '_');
        final fileName = '$sanitizedTitle.${format == 'pdf' ? 'pdf' : 'xlsx'}';
        final mimeType = format == 'pdf'
            ? 'application/pdf'
            : 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';

        if (kIsWeb) {
          final blob = html.Blob([Uint8List.fromList(bytes)], mimeType);
          final url = html.Url.createObjectUrlFromBlob(blob);
          final anchor = html.AnchorElement(href: url)..setAttribute('download', fileName);
          html.document.body?.append(anchor);
          anchor.click();
          anchor.remove();
          html.Url.revokeObjectUrl(url);
        }

        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('${downloadAll ? "All ${_viewNames[view]!.toLowerCase()} timetables" : targetClass} ${format.toUpperCase()} downloaded successfully! Check your Downloads folder.'),
              backgroundColor: const Color(0xFF10B981),
            ),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Download notice: $e'), backgroundColor: const Color(0xFFF97316)),
        );
      }
    } finally {
      if (mounted) setState(() => _isExporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TimetableProvider>();
    final generated = provider.generatedTimetable;
    final isGenerating = provider.isGenerating || _isSolvingInteractive;
    final error = provider.generationError;
    final timeSlots = provider.timeSlots;
    final days = provider.days;

    final selectedClass = _selectedDivision ?? (generated.isNotEmpty ? generated.keys.first : null);

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        elevation: 0,
        backgroundColor: const Color(0xFF0F172A),
        foregroundColor: Colors.white,
        title: const Text(
          'Timetable Generation',
          style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17, color: Colors.white),
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            tooltip: 'Upload a timetable PDF',
            icon: _isImportingPdf
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                : const Icon(Icons.upload_file),
            onPressed: _isImportingPdf ? null : _uploadTimetablePdf,
          ),
          if (generated.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: 12.0),
              child: ElevatedButton.icon(
                icon: _isSaving
                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                    : const Icon(Icons.cloud_upload_outlined, size: 16),
                label: const Text('Publish', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF10B981),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: _isSaving
                    ? null
                    : () async {
                        setState(() => _isSaving = true);
                        final res = await provider.saveTimetableToBackendResult();
                        setState(() => _isSaving = false);
                        if (mounted) {
                          if (res.success && !res.savedLocallyOnly) {
                            try {
                              context.read<DashboardProvider>().loadDashboard();
                              context.read<SliPreProvider>().fetchTeachingContexts();
                              context.read<SliMidProvider>().fetchTeachingContexts();
                              context.read<SliEndProvider>().fetchTeachingContexts();
                            } catch (_) {}
                          }
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Row(
                                children: [
                                  Icon(
                                    res.savedLocallyOnly
                                        ? Icons.save_alt_rounded
                                        : (res.success ? Icons.cloud_done_rounded : Icons.error_outline),
                                    color: Colors.white,
                                    size: 18,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      res.message,
                                      style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                                    ),
                                  ),
                                ],
                              ),
                              backgroundColor: res.savedLocallyOnly
                                  ? const Color(0xFFD97706)
                                  : (res.success ? const Color(0xFF10B981) : const Color(0xFFDC2626)),
                              duration: Duration(seconds: res.savedLocallyOnly ? 5 : 3),
                              behavior: SnackBarBehavior.floating,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            ),
                          );
                        }
                      },
              ),
            ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(18.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // ── STEP 5 GUIDANCE BANNER (DARK CARD WITH ORANGE HIGHLIGHTS) ────
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF0F172A), Color(0xFF1E293B)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0xFF334155)),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF0F172A).withValues(alpha: 0.16),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(colors: [Color(0xFFEA580C), Color(0xFFF97316)]),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: const Text(
                          'Step 5: Solver Engine',
                          style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 11),
                        ),
                      ),
                      const Spacer(),
                      const Icon(Icons.auto_awesome, color: Color(0xFFFB923C), size: 18),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'CP-SAT Constraint Satisfaction Engine',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Runs mathematical optimization to schedule lectures & labs across working days (Mon–Sat) without faculty or room double-booking.',
                    style: TextStyle(color: Color(0xFFFB923C), fontSize: 12.5, height: 1.35),
                  ),
                  const SizedBox(height: 16),

                  if (provider.availableDepartments.length > 1) ...[
                    const Text(
                      'Department to Generate:',
                      style: TextStyle(
                        color: Color(0xFFCBD5E1),
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        ...provider.availableDepartments.map((dept) {
                          final selected = provider.selectedDepartment == dept;
                          return ChoiceChip(
                            label: Text(
                              dept,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: selected ? Colors.white : const Color(0xFFCBD5E1),
                              ),
                            ),
                            selected: selected,
                            selectedColor: const Color(0xFFF97316),
                            backgroundColor: const Color(0xFF1E293B),
                            side: BorderSide(
                              color: selected ? const Color(0xFFF97316) : const Color(0xFF475569),
                            ),
                            onSelected: isGenerating ? null : (_) => provider.setSelectedDepartment(dept),
                          );
                        }),
                        ChoiceChip(
                          label: Text(
                            'ALL (${provider.availableDepartments.length})',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: provider.selectedDepartment == 'ALL' ? Colors.white : const Color(0xFFCBD5E1),
                            ),
                          ),
                          selected: provider.selectedDepartment == 'ALL',
                          selectedColor: const Color(0xFF334155),
                          backgroundColor: const Color(0xFF1E293B),
                          side: BorderSide(
                            color: provider.selectedDepartment == 'ALL' ? const Color(0xFF94A3B8) : const Color(0xFF475569),
                          ),
                          onSelected: isGenerating ? null : (_) => provider.setSelectedDepartment('ALL'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                  ],

                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton.icon(
                      icon: isGenerating
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5),
                            )
                          : Icon(
                              !AuthSession.canAccessTimetableGeneration
                                  ? Icons.lock_outline_rounded
                                  : Icons.play_arrow_rounded,
                              size: 24,
                            ),
                      label: Text(
                        isGenerating
                            ? 'Optimizing Schedule...'
                            : (!AuthSession.canAccessTimetableGeneration
                                ? 'Generation Restricted (Admin Only)'
                                : 'Generate Academic Timetable'),
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: !AuthSession.canAccessTimetableGeneration
                            ? const Color(0xFF475569)
                            : const Color(0xFFF97316),
                        foregroundColor: Colors.white,
                        elevation: 3,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: isGenerating ? null : _executeGenerationWithAutoRelaxation,
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 18),

            // ── INTERACTIVE RUNNING INDICATOR ──────────────────────────────
            if (isGenerating) ...[
              Card(
                elevation: 3,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: const BorderSide(color: Color(0xFF334155)),
                ),
                color: const Color(0xFF0F172A),
                child: Padding(
                  padding: const EdgeInsets.all(22.0),
                  child: Column(
                    children: [
                      AnimatedBuilder(
                        animation: _pulseController,
                        builder: (context, child) {
                          return Container(
                            width: 64,
                            height: 64,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: LinearGradient(
                                colors: [
                                  const Color(0xFFEA580C).withValues(alpha: 0.8 + 0.2 * _pulseController.value),
                                  const Color(0xFFF97316).withValues(alpha: 0.8 + 0.2 * (1 - _pulseController.value)),
                                ],
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: const Color(0xFFF97316).withValues(alpha: 0.4 * _pulseController.value),
                                  blurRadius: 18 * _pulseController.value + 4,
                                  spreadRadius: 4 * _pulseController.value,
                                ),
                              ],
                            ),
                            child: const Center(
                              child: Icon(Icons.memory, color: Colors.white, size: 30),
                            ),
                          );
                        },
                      ),
                      const SizedBox(height: 16),
                      Text(
                        _solverStatusMessage,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFFFB923C),
                        ),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 12),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: LinearProgressIndicator(
                          value: (_currentSolverStepIndex + 1) / _solverPhases.length,
                          minHeight: 6,
                          backgroundColor: const Color(0xFF1E293B),
                          valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFFF97316)),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Phase ${_currentSolverStepIndex + 1} of ${_solverPhases.length}',
                        style: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8), fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 18),
            ],

            // ── AUTO-RELAXATION NOTIFICATION BANNER ────────────────────────
            if (_relaxationBannerMessage != null) ...[
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: const Color(0xFF0F172A),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFF97316)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.auto_fix_high, color: Color(0xFFFB923C), size: 22),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _relaxationBannerMessage!,
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: Color(0xFFFB923C),
                          fontWeight: FontWeight.w600,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ],

            // ── ERROR MESSAGE (IF ANY) ─────────────────────────────────────
            if (error != null && !isGenerating && generated.isEmpty) ...[
              _buildGenerationIssueCard(error, provider.conflictingConstraints),
              const SizedBox(height: 16),
            ],

            // ── GENERATED TIMETABLE PREVIEW & DOWNLOADS ────────────────────
            if (generated.isNotEmpty) ...[
              Card(
                elevation: 2,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: const BorderSide(color: Color(0xFFE2E8F0)),
                ),
                color: Colors.white,
                child: Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: const Color(0xFFE2E8F0)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.school_outlined, color: Color(0xFF4F46E5), size: 18),
                                const SizedBox(width: 8),
                                DropdownButtonHideUnderline(
                                  child: DropdownButton<String>(
                                    value: selectedClass,
                                    dropdownColor: Colors.white,
                                    icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Color(0xFF4F46E5)),
                                    items: generated.keys
                                        .map((c) => DropdownMenuItem(
                                              value: c,
                                              child: Text(
                                                c,
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.w800,
                                                  fontSize: 14,
                                                  color: Color(0xFF0F172A),
                                                ),
                                              ),
                                            ))
                                        .toList(),
                                    onChanged: (val) => setState(() => _selectedDivision = val),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              ElevatedButton.icon(
                                icon: const Icon(Icons.add_circle_outline, size: 16),
                                label: const Text('Add / Fill Lecture', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFF4F46E5),
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                ),
                                onPressed: () {
                                  final targetDiv = selectedClass ?? (generated.isNotEmpty ? generated.keys.first : 'Division');
                                  _showAddOrEditSubjectDialog(
                                    context: context,
                                    className: targetDiv,
                                    day: days.isNotEmpty ? days.first : 'Monday',
                                    slotNumber: 1,
                                    allowSelectingSlot: true,
                                  );
                                },
                              ),
                              ElevatedButton.icon(
                                icon: const Icon(Icons.upload_file, size: 16),
                                label: const Text('Upload Timetable (PDF)', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFF475569),
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                ),
                                onPressed: _isImportingPdf ? null : _uploadTimetablePdf,
                              ),
                              ElevatedButton.icon(
                                icon: const Icon(Icons.auto_fix_high, size: 16),
                                label: const Text('Fill All Empty Slots', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFF0F766E),
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                ),
                                onPressed: selectedClass == null ? null : () => _showFillEmptyDialog(selectedClass),
                              ),
                              _buildExportViewPicker(generated),
                              ElevatedButton.icon(
                                icon: _isExporting
                                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                                    : const Icon(Icons.picture_as_pdf, size: 16),
                                label: Text('PDF (${_viewNames[_exportView]})', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFFDC2626),
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                ),
                                onPressed: _isExporting ? null : () => _downloadTimetable('pdf', downloadAll: false),
                              ),
                              ElevatedButton.icon(
                                icon: _isExporting
                                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                                    : const Icon(Icons.table_view, size: 16),
                                label: Text('Excel (${_viewNames[_exportView]})', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFF059669),
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                ),
                                onPressed: _isExporting ? null : () => _downloadTimetable('excel', downloadAll: false),
                              ),
                              PopupMenuButton<String>(
                                tooltip: 'Download every page of the chosen view',
                                color: Colors.white,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                onSelected: (val) {
                                  if (val == 'all_pdf') {
                                    _downloadTimetable('pdf', downloadAll: true);
                                  } else if (val == 'all_excel') {
                                    _downloadTimetable('excel', downloadAll: true);
                                  }
                                },
                                itemBuilder: (ctx) => [
                                  PopupMenuItem(
                                    value: 'all_pdf',
                                    child: Row(
                                      children: [
                                        const Icon(Icons.picture_as_pdf, color: Color(0xFFDC2626), size: 18),
                                        const SizedBox(width: 8),
                                        Text('All ${_viewNames[_exportView]} (PDF Booklet)', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                                      ],
                                    ),
                                  ),
                                  PopupMenuItem(
                                    value: 'all_excel',
                                    child: Row(
                                      children: [
                                        const Icon(Icons.table_view, color: Color(0xFF059669), size: 18),
                                        const SizedBox(width: 8),
                                        Text('All ${_viewNames[_exportView]} (Excel Sheets)', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                                      ],
                                    ),
                                  ),
                                ],
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF1E293B),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: const Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.download_for_offline, color: Color(0xFFFB923C), size: 16),
                                      SizedBox(width: 6),
                                      Text('Download All', style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold)),
                                      Icon(Icons.arrow_drop_down, color: Color(0xFFFB923C), size: 18),
                                    ],
                                  ),
                                ),
                              ),
                              ElevatedButton.icon(
                                icon: const Icon(Icons.fullscreen, size: 16),
                                label: const Text('Grid View', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFFF97316),
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                ),
                                onPressed: () {
                                  Navigator.of(context).push(
                                    MaterialPageRoute(builder: (_) => const TimetableDisplayScreen()),
                                  );
                                },
                              ),
                            ],
                          ),
                        ],
                      ),
                      const Divider(height: 24, color: Color(0xFFE2E8F0)),
                      _buildCustomTimetableGrid(generated, timeSlots, days, selectedClass),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ─── PERFECT CUSTOM RESPONSIVE GRID (FITS HORIZONTALLY, SCROLLS VERTICALLY, ZERO OVERFLOW) ───

  // ── Which view to download: Class / Faculty / Lab / Classroom (+ which one) ───────────────────
  Widget _buildExportViewPicker(Map<String, Map<String, List<String>>> generated) {
    final views = buildTimetableViews(generated);
    final targets = _exportView == 'class' ? <String>[] : (views.byKind(_exportView).keys.toList()..sort());
    final target = targets.contains(_exportTarget) ? _exportTarget : (targets.isNotEmpty ? targets.first : null);
    Widget box(Widget child) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: const Color(0xFFCBD5E1)),
          ),
          child: DropdownButtonHideUnderline(child: child),
        );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        box(DropdownButton<String>(
          value: _exportView,
          dropdownColor: Colors.white,
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Color(0xFF0F172A)),
          items: [
            for (final e in _viewNames.entries)
              DropdownMenuItem(value: e.key, child: Text('Download: ${e.value} view')),
          ],
          onChanged: (v) => setState(() {
            _exportView = v ?? 'class';
            _exportTarget = null;
          }),
        )),
        if (targets.isNotEmpty) ...[
          const SizedBox(width: 6),
          box(DropdownButton<String>(
            value: target,
            dropdownColor: Colors.white,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF0F172A)),
            items: [for (final t in targets) DropdownMenuItem(value: t, child: Text(t))],
            onChanged: (v) => setState(() => _exportTarget = v),
          )),
        ],
        if (_exportView != 'class' && targets.isEmpty)
          const Padding(
            padding: EdgeInsets.only(left: 8),
            child: Text('none in this timetable', style: TextStyle(fontSize: 11, color: Color(0xFF64748B))),
          ),
      ],
    );
  }

  // ── Calm, specific explanation when a timetable cannot be generated ─────────────────────────
  // The server only lists conflicts it has PROVEN (e.g. the smallest set of locks that cannot be kept together).
  // Each item is split into "what is wrong" and "what to do" so it can be read quickly.
  Widget _buildGenerationIssueCard(String error, List<String> conflicts) {
    const ink = Color(0xFF334155);
    const accent = Color(0xFFB45309);
    final isNetwork = error.startsWith('Network or server error');
    final items = conflicts.where((c) => c.trim().isNotEmpty).take(8).toList();
    return Card(
      elevation: 0,
      color: const Color(0xFFFFFBEB),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: Color(0xFFFDE68A)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(isNetwork ? Icons.cloud_off_outlined : Icons.lightbulb_outline, color: accent, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    isNetwork ? 'Could not reach the server' : 'We need a small change before this can be generated',
                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14, color: Color(0xFF78350F)),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(error, style: const TextStyle(fontSize: 12.5, color: ink, height: 1.4)),
            for (final raw in items) ...[
              const SizedBox(height: 10),
              _issueTile(raw),
            ],
            const SizedBox(height: 10),
            const Text('Nothing has been changed or deleted. Adjust the item above, then press Generate again.',
                style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B))),
          ],
        ),
      ),
    );
  }

  Widget _issueTile(String raw) {
    final m = RegExp(r'\s*(?:SUGGESTIONS?|Suggestion|Fix)\s*:\s*', caseSensitive: false).firstMatch(raw);
    final problem = (m == null ? raw : raw.substring(0, m.start)).trim();
    final fix = m == null ? '' : raw.substring(m.end).trim();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(problem, style: const TextStyle(fontSize: 12.5, color: Color(0xFF0F172A), height: 1.4)),
          if (fix.isNotEmpty) ...[
            const SizedBox(height: 6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.arrow_forward_rounded, size: 14, color: Color(0xFF15803D)),
                const SizedBox(width: 6),
                Expanded(child: Text(fix, style: const TextStyle(fontSize: 12.5, color: Color(0xFF166534), height: 1.4))),
              ],
            ),
          ],
        ],
      ),
    );
  }

  // ── Upload a finished timetable (PDF) ───────────────────────────────────────────────────────
  // ENOSIS PDF or the department table layout. The server reads it, matches the names to the workload and checks
  // for clashes; the result is then shown here and edited like a generated timetable. Nothing is saved until Publish.
  bool _isImportingPdf = false;

  Future<void> _uploadTimetablePdf() async {
    final provider = context.read<TimetableProvider>();
    if (provider.generatedTimetable.isNotEmpty) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Replace the timetable on screen?'),
          content: const Text('The uploaded PDF will replace the timetable shown now. Published data in the database is not '
              'changed until you press Publish.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Choose PDF')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    try {
      final file = await FilePicker.pickFile(type: FileType.custom, allowedExtensions: ['pdf']);
      if (file == null || !mounted) return;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) {
        _toast('Could not read the file. Please try again.');
        return;
      }
      setState(() => _isImportingPdf = true);
      final res = await provider.importTimetablePdf(bytes, file.name);
      if (!mounted) return;
      setState(() {
        _isImportingPdf = false;
        if (res['ok'] == true) _selectedDivision = null;
      });
      if (res['ok'] != true) {
        _toast((res['error'] ?? 'The PDF could not be read.').toString());
        return;
      }
      _showImportReport(res);
    } catch (e) {
      if (mounted) {
        setState(() => _isImportingPdf = false);
        _toast('Could not upload the PDF: $e');
      }
    }
  }

  void _toast(String msg) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 6)));

  void _showImportReport(Map<String, dynamic> res) {
    List<String> L(dynamic v) => ((v as List?) ?? const []).map((e) => e.toString()).toList();
    final um = (res['unmatched'] as Map?) ?? const {};
    final classes = L(res['classes']);
    final warnings = L(res['warnings']);
    final clashes = L(res['clashes']);
    final missing = L(res['missing_classes']);
    final sections = <MapEntry<String, List<String>>>[
      MapEntry('Clashes found in the uploaded timetable (${clashes.length})', clashes),
      MapEntry('Subjects not found in the workload', L(um['subjects'])),
      MapEntry('Faculty not found in the workload', L(um['faculty'])),
      MapEntry('Rooms not in the room list', L(um['rooms'])),
      MapEntry('Classes not in the workload', L(um['classes'])),
      MapEntry('Workload classes missing from the PDF', missing),
      MapEntry('Notes', warnings),
    ].where((e) => e.value.isNotEmpty).toList();
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(sections.isEmpty ? 'Timetable loaded' : 'Timetable loaded - please review'),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${classes.length} class(es) read from the ${res['format'] == 'department' ? 'department-style' : res['format'] == 'enosis' ? 'ENOSIS' : 'uploaded'} PDF: ${classes.join(', ')}.',
                    style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                const Text('You can now drag lectures, fill empty slots, lock periods, download the PDF or Publish. '
                    'Names that could not be matched were kept exactly as written in the PDF.',
                    style: TextStyle(fontSize: 12)),
                for (final s in sections) ...[
                  const SizedBox(height: 12),
                  Text(s.key, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                  const SizedBox(height: 4),
                  for (final line in s.value.take(40)) Text('• $line', style: const TextStyle(fontSize: 12)),
                  if (s.value.length > 40) Text('... and ${s.value.length - 40} more', style: const TextStyle(fontSize: 12)),
                ],
              ],
            ),
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
      ),
    );
  }

  // ── Fill All Empty Slots (after generation) ─────────────────────────────────────────────────
  // The server places the chosen lectures into the class's empty periods only: alternating subjects,
  // no teacher/room double booking, locked and existing lectures untouched.
  void _showFillEmptyDialog(String className) {
    final provider = context.read<TimetableProvider>();
    final all = provider.assignments
        .where((a) => a.className == className && a.type.toLowerCase() != 'lab' && a.subjectName.trim().isNotEmpty)
        .toList();
    final seen = <String>{};
    final existing = all.where((a) => seen.add('${a.subjectName}|${a.facultyName}')).toList()
      ..sort((x, y) => x.subjectName.compareTo(y.subjectName));
    final picked = <String, int>{}; // key -> lectures
    final newOnes = <Map<String, dynamic>>[];
    final nameCtrl = TextEditingController();
    final facCtrl = TextEditingController();
    final cntCtrl = TextEditingController(text: '2');
    final classes = provider.divisions.isNotEmpty ? provider.divisions : [className];
    String newClass = className;
    bool busy = false;
    bool adding = false;
    String key(TeachingAssignment a) => '${a.subjectName}|${a.facultyName}';

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) {
          Future<void> run() async {
            final subjects = <Map<String, dynamic>>[];
            for (final a in existing) {
              final n = picked[key(a)];
              if (n != null && n > 0) subjects.add({'subject': a.subjectName, 'faculty': a.facultyName, 'lectures': n});
            }
            final mine = newOnes.where((m) => m['class'] == className).toList();
            for (final m in mine) {
              subjects.add({'subject': m['subject'], 'faculty': m['faculty'], 'lectures': m['lectures']});
            }
            if (subjects.isEmpty) {
              ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content: Text('Choose at least one subject and lecture count.')));
              return;
            }
            setD(() => busy = true);
            final res = await provider.fillEmptySlots(className, subjects);
            if (!ctx.mounted) return;
            final err = res['error'] as String?;
            if (err != null) {
              setD(() => busy = false);
              ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text(err), backgroundColor: const Color(0xFFB91C1C)));
              return;
            }
            // New subjects are saved to the database (and so appear in the Workbench) once they were placed.
            final saveErrors = <String>[];
            for (final m in mine) {
              final e = await provider.saveNewAssignment(TeachingAssignment(
                facultyName: m['faculty'].toString(),
                subjectName: m['subject'].toString(),
                subjectCode: m['subject'].toString().toUpperCase(),
                className: className,
                weeklyHours: m['lectures'] as int,
                type: 'Theory',
                batch: 'All',
              ));
              if (e != null) saveErrors.add('${m['subject']}: $e');
            }
            if (!ctx.mounted) return;
            Navigator.pop(ctx);
            if (mounted) {
              setState(() {});
              final notes = (res['notes'] as List).cast<String>();
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text('Filled ${res['filled']} empty period(s) in $className.'
                    '${notes.isNotEmpty ? "\n${notes.take(4).join("\n")}" : ""}'
                    '${saveErrors.isNotEmpty ? "\nNot saved to database: ${saveErrors.join("; ")}" : ""}'),
                duration: const Duration(seconds: 8),
              ));
            }
          }

          InputDecoration dec(String l) => InputDecoration(labelText: l, isDense: true, border: const OutlineInputBorder());
          final mineNew = newOnes.where((m) => m['class'] == className).toList();
          return AlertDialog(
            title: Text('Fill All Empty Slots · $className'),
            content: SizedBox(
              width: 520,
              height: 460,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Tick the subjects to place in the empty periods and set how many lectures of each. '
                      'They are spread alternately (never the same subject in two periods in a row), '
                      'without clashing with any teacher, room or locked slot.',
                      style: TextStyle(fontSize: 12, color: Colors.black54),
                    ),
                    const SizedBox(height: 10),
                    if (existing.isEmpty) const Text('No existing subjects found for this class.'),
                    for (final a in existing)
                      Row(
                        children: [
                          Checkbox(
                            value: picked.containsKey(key(a)),
                            onChanged: (v) => setD(() {
                              if (v == true) {
                                picked[key(a)] = 1;
                              } else {
                                picked.remove(key(a));
                              }
                            }),
                          ),
                          Expanded(
                            child: Text('${a.subjectName}${a.facultyName.isEmpty ? "" : "  ·  ${a.facultyName}"}',
                                style: const TextStyle(fontSize: 13)),
                          ),
                          if (picked.containsKey(key(a))) ...[
                            IconButton(
                              icon: const Icon(Icons.remove_circle_outline, size: 20),
                              onPressed: () => setD(() => picked[key(a)] = (picked[key(a)]! > 1 ? picked[key(a)]! - 1 : 1)),
                            ),
                            Text('${picked[key(a)]}', style: const TextStyle(fontWeight: FontWeight.bold)),
                            IconButton(
                              icon: const Icon(Icons.add_circle_outline, size: 20),
                              onPressed: () => setD(() => picked[key(a)] = picked[key(a)]! + 1),
                            ),
                          ],
                        ],
                      ),
                    const Divider(),
                    for (final m in mineNew)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.fiber_new_outlined),
                        title: Text('${m['subject']}  ×${m['lectures']}'),
                        subtitle: Text('${m['faculty']} · new subject, saved when you fill'),
                        trailing: IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => setD(() => newOnes.remove(m)),
                        ),
                      ),
                    if (!adding)
                      TextButton.icon(
                        icon: const Icon(Icons.add),
                        label: const Text('Add New Subject'),
                        onPressed: () => setD(() => adding = true),
                      )
                    else ...[
                      TextField(controller: nameCtrl, decoration: dec('Subject name')),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(child: TextField(controller: facCtrl, decoration: dec('Faculty name'))),
                          const SizedBox(width: 8),
                          SizedBox(width: 110, child: TextField(controller: cntCtrl, keyboardType: TextInputType.number, decoration: dec('Lectures'))),
                        ],
                      ),
                      const SizedBox(height: 8),
                      DropdownButtonFormField<String>(
                        value: classes.contains(newClass) ? newClass : classes.first,
                        decoration: dec('Class / division'),
                        items: classes.map((c) => DropdownMenuItem(value: c, child: Text(c))).toList(),
                        onChanged: (v) => setD(() => newClass = v ?? newClass),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          onPressed: () {
                            final n = nameCtrl.text.trim();
                            final f = facCtrl.text.trim();
                            final c = int.tryParse(cntCtrl.text.trim()) ?? 0;
                            if (n.isEmpty || f.isEmpty || c <= 0) {
                              ScaffoldMessenger.of(ctx).showSnackBar(
                                  const SnackBar(content: Text('Enter subject name, faculty name and number of lectures.')));
                              return;
                            }
                            if (newClass != className) {
                              ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
                                  content: Text('This dialog fills $className. Open $newClass in the class selector to fill that class.')));
                              return;
                            }
                            setD(() {
                              newOnes.add({'subject': n, 'faculty': f, 'lectures': c, 'class': newClass});
                              nameCtrl.clear();
                              facCtrl.clear();
                              adding = false;
                            });
                          },
                          child: const Text('Add to list'),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(onPressed: busy ? null : () => Navigator.pop(ctx), child: const Text('Cancel')),
              ElevatedButton(onPressed: busy ? null : run, child: Text(busy ? 'Filling...' : 'Fill Empty Slots')),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCustomTimetableGrid(
    Map<String, Map<String, List<String>>> generated,
    List timeSlots,
    List<String> days,
    String? selectedClass,
  ) {
    final provider = context.watch<TimetableProvider>();
    if (selectedClass == null) return const SizedBox.shrink();

    const double slotColWidth = 64.0;
    const double minDayColWidth = 145.0;

    return LayoutBuilder(
      builder: (context, constraints) {
        final availableWidth = constraints.maxWidth;
        final int dayCount = days.isEmpty ? 1 : days.length;

        final double calculatedDayWidth = (availableWidth - slotColWidth - (dayCount * 3.0)) / dayCount;
        final bool enableScroll = calculatedDayWidth < minDayColWidth;
        final double dayColWidth = enableScroll ? minDayColWidth : calculatedDayWidth;
        final double totalGridWidth = slotColWidth + (dayCount * (dayColWidth + 3.0));

        Widget buildGridTable() {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_lastShiftedSlot != null) ...[
                Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF0F172A),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0xFFF97316), width: 1.5),
                  ),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    alignment: WrapAlignment.spaceBetween,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.swap_horiz_rounded, color: Color(0xFFFB923C), size: 20),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Shifted "${_lastShiftedSlot!['subject']}" → ${_lastShiftedSlot!['targetDay']} Period ${_lastShiftedSlot!['targetSlot']}',
                                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12.5),
                                ),
                                const Text(
                                  'Tap "Auto-Rebalance" to rearrange other lectures and classes conflict-free with CP-SAT.',
                                  style: TextStyle(color: Color(0xFF94A3B8), fontSize: 10.5),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ElevatedButton.icon(
                            icon: const Icon(Icons.auto_awesome, size: 14),
                            label: const Text('Auto-Rebalance ⚡', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11)),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFFEA580C),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                            ),
                            onPressed: _rebalanceWithMovedSlot,
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            icon: const Icon(Icons.close, color: Colors.white70, size: 16),
                            onPressed: () => setState(() => _lastShiftedSlot = null),
                            visualDensity: VisualDensity.compact,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                child: const Row(
                  children: [
                    Icon(Icons.touch_app_outlined, size: 14, color: Color(0xFFEA580C)),
                    SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Drag & Drop any lecture chip to move/swap slots. Shifted lectures can be auto-rebalanced across all divisions.',
                        style: TextStyle(fontSize: 11, color: Color(0xFF64748B), fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(
                width: enableScroll ? totalGridWidth : availableWidth,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // ── Slot / Time Column ──────────────────────────────────
                    SizedBox(
                      width: slotColWidth,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _buildHeaderCell('Time / Slot', slotColWidth, isFirst: true),
                          const SizedBox(height: 4),
                          ...timeSlots.map((slot) {
                            final isBreak = slot.isBreak;
                            final double rowHeight = isBreak ? 32.0 : 94.0;
                            return Padding(
                              padding: const EdgeInsets.only(bottom: 4.0),
                              child: Container(
                                height: rowHeight,
                                padding: const EdgeInsets.symmetric(horizontal: 2.0, vertical: 3.0),
                                decoration: BoxDecoration(
                                  color: isBreak ? const Color(0xFFFEF3C7) : const Color(0xFFF8FAFC),
                                  border: Border.all(
                                    color: isBreak ? const Color(0xFFF59E0B) : const Color(0xFF94A3B8),
                                    width: 1.5,
                                  ),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Row(
                                        mainAxisAlignment: MainAxisAlignment.center,
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (isBreak) ...[
                                            const Icon(Icons.coffee_rounded, size: 13, color: Color(0xFFB45309)),
                                            const SizedBox(width: 3),
                                          ],
                                          Text(
                                            isBreak ? 'Break' : 'Slot ${slot.lectureNumber}',
                                            style: TextStyle(
                                              fontWeight: FontWeight.w900,
                                              fontSize: 11.0,
                                              color: isBreak ? const Color(0xFF92400E) : const Color(0xFF0F172A),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (!isBreak && slot.startTime.isNotEmpty) ...[
                                      const SizedBox(height: 2),
                                      FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Text(
                                          '${slot.startTime}\n${slot.endTime}',
                                          style: const TextStyle(
                                            fontSize: 8.5,
                                            color: Color(0xFF334155),
                                            fontWeight: FontWeight.bold,
                                            height: 1.15,
                                          ),
                                          textAlign: TextAlign.center,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            );
                          }),
                        ],
                      ),
                    ),

                    // ── Day Columns ─────────────────────────────────────────
                    ...days.asMap().entries.map((entry) {
                      final d = entry.value;
                      final isLast = entry.key == days.length - 1;
                      final shortName = d.length >= 3 ? d.substring(0, 3).toUpperCase() : d.toUpperCase();

                      List<Widget> dayWidgets = [];
                      int sIdx = 0;
                      while (sIdx < timeSlots.length) {
                        final slot = timeSlots[sIdx];
                        final isBreak = slot.isBreak;
                        final double singleHeight = isBreak ? 32.0 : 94.0;

                        if (isBreak) {
                          dayWidgets.add(
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4.0),
                              child: _buildBreakCell(singleHeight),
                            ),
                          );
                          sIdx++;
                          continue;
                        }

                        String cellKey = '${d}_${slot.lectureNumber}';
                        List<String>? cellData = generated[selectedClass]?[cellKey];

                        if (cellData == null || cellData.isEmpty) {
                          dayWidgets.add(
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4.0),
                              child: _buildFreeCell(
                                height: singleHeight,
                                day: d,
                                slotNumber: slot.lectureNumber,
                                className: selectedClass,
                                provider: provider,
                              ),
                            ),
                          );
                          sIdx++;
                          continue;
                        }

                        String rawSubj = cellData[0].trim();
                        if (rawSubj == 'Free' || rawSubj == '-' || rawSubj.isEmpty) {
                          dayWidgets.add(
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4.0),
                              child: _buildFreeCell(
                                height: singleHeight,
                                day: d,
                                slotNumber: slot.lectureNumber,
                                className: selectedClass,
                                provider: provider,
                              ),
                            ),
                          );
                          sIdx++;
                          continue;
                        }

                        if (rawSubj == 'Break') {
                          dayWidgets.add(
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4.0),
                              child: _buildBreakCell(singleHeight),
                            ),
                          );
                          sIdx++;
                          continue;
                        }

                        // Check if this slot and the next slot form a contiguous 2-hour lab session
                        bool isTwoHourLab = false;
                        if (sIdx + 1 < timeSlots.length) {
                          final nextSlot = timeSlots[sIdx + 1];
                          if (!nextSlot.isBreak) {
                            String nextKey = '${d}_${nextSlot.lectureNumber}';
                            List<String>? nextData = generated[selectedClass]?[nextKey];
                            if (nextData != null && nextData.isNotEmpty) {
                              String nextSubj = nextData[0].trim();
                              bool isLabSession = rawSubj.toLowerCase().contains('lab') ||
                                  (cellData.length > 3 && cellData[3] != 'All' && cellData[3] != '-' && cellData[3].isNotEmpty);
                              if (isLabSession && rawSubj == nextSubj && (cellData.length < 2 || nextData.length < 2 || cellData[1] == nextData[1])) {
                                isTwoHourLab = true;
                              }
                            }
                          }
                        }

                        if (isTwoHourLab) {
                          final double mergedHeight = singleHeight * 2 + 4.0;
                          dayWidgets.add(
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4.0),
                              child: _buildClassCell(
                                cellData: cellData,
                                rawSubj: rawSubj,
                                isTwoHourLab: true,
                                provider: provider,
                                className: selectedClass,
                                day: d,
                                slotNumber: slot.lectureNumber,
                                height: mergedHeight,
                              ),
                            ),
                          );
                          sIdx += 2;
                        } else {
                          dayWidgets.add(
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4.0),
                              child: _buildClassCell(
                                cellData: cellData,
                                rawSubj: rawSubj,
                                isTwoHourLab: false,
                                provider: provider,
                                className: selectedClass,
                                day: d,
                                slotNumber: slot.lectureNumber,
                                height: singleHeight,
                              ),
                            ),
                          );
                          sIdx++;
                        }
                      }

                      Widget dayColumn = Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _buildHeaderCell(shortName, enableScroll ? dayColWidth : null, isLast: isLast),
                          const SizedBox(height: 4),
                          ...dayWidgets,
                        ],
                      );

                      if (enableScroll) {
                        return SizedBox(
                          width: dayColWidth + 3.0,
                          child: dayColumn,
                        );
                      }
                      return Expanded(child: dayColumn);
                    }),
                  ],
                ),
              ),
            ],
          );
        }

        if (enableScroll) {
          return Scrollbar(
            controller: _gridScrollController,
            thumbVisibility: true,
            trackVisibility: true,
            child: SingleChildScrollView(
              controller: _gridScrollController,
              scrollDirection: Axis.horizontal,
              physics: const BouncingScrollPhysics(),
              child: buildGridTable(),
            ),
          );
        }

        return buildGridTable();
      },
    );
  }

  Widget _buildHeaderCell(String text, double? width, {bool isFirst = false, bool isLast = false}) {
    return Container(
      width: width,
      height: 38,
      margin: EdgeInsets.only(left: isFirst ? 0 : 3.0),
      padding: const EdgeInsets.symmetric(horizontal: 4.0),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: const Color(0xFF0F1F44), // Brand Deep Navy
        borderRadius: BorderRadius.horizontal(
          left: isFirst ? const Radius.circular(6) : Radius.zero,
          right: isLast ? const Radius.circular(6) : Radius.zero,
        ),
        border: Border.all(color: const Color(0xFF1E3A6E), width: 0.8),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          text,
          style: const TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.w800,
            fontSize: 11.5,
            letterSpacing: 0.5,
          ),
        ),
      ),
    );
  }

  Widget _buildBreakCell(double height) {
    return Container(
      height: height,
      margin: const EdgeInsets.only(left: 3.0),
      decoration: BoxDecoration(
        color: const Color(0xFFFEF3C7), // Bright Sunny Light Amber
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0xFFF59E0B), width: 1.6),
        boxShadow: const [
          BoxShadow(
            color: Color(0x1AF59E0B),
            blurRadius: 3,
            offset: Offset(0, 1),
          ),
        ],
      ),
      child: const Center(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.coffee_rounded, size: 14, color: Color(0xFFB45309)),
            SizedBox(width: 5),
            Text(
              'BREAK / RECESS',
              style: TextStyle(
                fontSize: 9.5,
                fontWeight: FontWeight.w900,
                color: Color(0xFF92400E), // Bold High-Contrast Rich Brown-Amber
                letterSpacing: 0.8,
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showAddOrEditSubjectDialog({
    required BuildContext context,
    String? className,
    required String day,
    required int slotNumber,
    List<String>? initialData,
    bool allowSelectingSlot = false,
  }) {
    final provider = context.read<TimetableProvider>();
    final fallbackClass = provider.generatedTimetable.keys.isNotEmpty
        ? provider.generatedTimetable.keys.first
        : (provider.divisions.isNotEmpty ? provider.divisions.first : 'Division');
    String targetClass = (className != null && className.isNotEmpty) ? className : fallbackClass;
    String targetDay = day;
    int targetSlot = slotNumber;

    final initialSubject = initialData != null && initialData.isNotEmpty ? initialData[0] : '';
    final initialFaculty = initialData != null && initialData.length > 1 ? initialData[1] : '';
    final initialRoom = initialData != null && initialData.length > 2 ? initialData[2] : '';
    final initialBatch = initialData != null && initialData.length > 3 ? initialData[3] : 'All';

    final subjectController = TextEditingController(text: initialSubject == 'Free' || initialSubject == '-' ? '' : initialSubject);
    final facultyController = TextEditingController(text: initialFaculty);
    final roomController = TextEditingController(text: initialRoom);
    final batchController = TextEditingController(text: initialBatch);

    final availableSubjects = provider.assignments
        .map((a) => a.subjectName.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList()
      ..sort();

    final availableFaculty = provider.assignments
        .map((a) => a.facultyName.trim())
        .where((f) => f.isNotEmpty)
        .toSet()
        .toList()
      ..sort();

    final availableRooms = provider.rooms
        .map((r) => r.name.trim())
        .where((r) => r.isNotEmpty)
        .toSet()
        .toList()
      ..sort();

    final allClasses = provider.generatedTimetable.keys.toList();
    if (allClasses.isEmpty && provider.divisions.isNotEmpty) allClasses.addAll(provider.divisions);
    final allDays = provider.days.isNotEmpty ? provider.days : ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
    final lectureSlots = provider.timeSlots.where((s) => !s.isBreak).map((s) => s.lectureNumber).toList();
    if (lectureSlots.isEmpty) lectureSlots.addAll([1, 2, 3, 4, 5, 6, 7]);

    showDialog(
      context: context,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (stCtx, setModalState) {
            return AlertDialog(
              backgroundColor: const Color(0xFF0F172A),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: const BorderSide(color: Color(0xFF334155)),
              ),
              title: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF4F46E5).withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.edit_calendar_rounded, color: Color(0xFF818CF8), size: 22),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          initialSubject.isNotEmpty && initialSubject != 'Free' ? 'Edit Lecture / Slot' : 'Add / Fill Lecture Slot',
                          style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                        ),
                        Text(
                          'Class: $targetClass • $targetDay Period $targetSlot',
                          style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              content: SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 460),
                  child: SizedBox(
                    width: double.maxFinite,
                    child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (allowSelectingSlot) ...[
                        Row(
                          children: [
                            Expanded(
                              flex: 3,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('Class / Division', style: TextStyle(color: Colors.white70, fontSize: 11.5, fontWeight: FontWeight.bold)),
                                  const SizedBox(height: 4),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 10),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF1E293B),
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(color: const Color(0xFF334155)),
                                    ),
                                    child: DropdownButtonHideUnderline(
                                      child: DropdownButton<String>(
                                        value: allClasses.contains(targetClass) ? targetClass : (allClasses.isNotEmpty ? allClasses.first : targetClass),
                                        isExpanded: true,
                                        dropdownColor: const Color(0xFF1E293B),
                                        style: const TextStyle(color: Colors.white, fontSize: 12.5),
                                        items: allClasses.map((c) => DropdownMenuItem(value: c, child: Text(c))).toList(),
                                        onChanged: (val) {
                                          if (val != null) setModalState(() => targetClass = val);
                                        },
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              flex: 2,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('Day', style: TextStyle(color: Colors.white70, fontSize: 11.5, fontWeight: FontWeight.bold)),
                                  const SizedBox(height: 4),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 10),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF1E293B),
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(color: const Color(0xFF334155)),
                                    ),
                                    child: DropdownButtonHideUnderline(
                                      child: DropdownButton<String>(
                                        value: allDays.contains(targetDay) ? targetDay : allDays.first,
                                        isExpanded: true,
                                        dropdownColor: const Color(0xFF1E293B),
                                        style: const TextStyle(color: Colors.white, fontSize: 12.5),
                                        items: allDays.map((d) => DropdownMenuItem(value: d, child: Text(d.length > 3 ? d.substring(0, 3) : d))).toList(),
                                        onChanged: (val) {
                                          if (val != null) setModalState(() => targetDay = val);
                                        },
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              flex: 2,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('Period Slot', style: TextStyle(color: Colors.white70, fontSize: 11.5, fontWeight: FontWeight.bold)),
                                  const SizedBox(height: 4),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 10),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF1E293B),
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(color: const Color(0xFF334155)),
                                    ),
                                    child: DropdownButtonHideUnderline(
                                      child: DropdownButton<int>(
                                        value: lectureSlots.contains(targetSlot) ? targetSlot : lectureSlots.first,
                                        isExpanded: true,
                                        dropdownColor: const Color(0xFF1E293B),
                                        style: const TextStyle(color: Colors.white, fontSize: 12.5),
                                        items: lectureSlots.map((s) => DropdownMenuItem(value: s, child: Text('Slot $s'))).toList(),
                                        onChanged: (val) {
                                          if (val != null) setModalState(() => targetSlot = val);
                                        },
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                      ],
                      const Text('Subject Name', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 6),
                      Autocomplete<String>(
                        initialValue: TextEditingValue(text: subjectController.text),
                        optionsBuilder: (textEditingValue) {
                          if (textEditingValue.text.isEmpty) {
                            return availableSubjects;
                          }
                          return availableSubjects.where((s) => s.toLowerCase().contains(textEditingValue.text.toLowerCase()));
                        },
                        onSelected: (val) {
                          subjectController.text = val;
                          final matches = provider.assignments.where((a) => a.subjectName.trim().toLowerCase() == val.toLowerCase()).toList();
                          if (matches.isNotEmpty && facultyController.text.isEmpty) {
                            facultyController.text = matches.first.facultyName;
                          }
                        },
                        fieldViewBuilder: (ctx, controller, focusNode, onFieldSubmitted) {
                          return TextField(
                            controller: controller,
                            focusNode: focusNode,
                            style: const TextStyle(color: Colors.white, fontSize: 13),
                            decoration: InputDecoration(
                              hintText: 'e.g. Operating Systems / PE-1: NLP',
                              hintStyle: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
                              filled: true,
                              fillColor: const Color(0xFF1E293B),
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF334155))),
                              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF334155))),
                              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF6366F1))),
                            ),
                            onChanged: (v) => subjectController.text = v,
                          );
                        },
                      ),
                      const SizedBox(height: 14),
                      const Text('Faculty Name', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 6),
                      Autocomplete<String>(
                        initialValue: TextEditingValue(text: facultyController.text),
                        optionsBuilder: (textEditingValue) {
                          if (textEditingValue.text.isEmpty) {
                            return availableFaculty;
                          }
                          return availableFaculty.where((f) => f.toLowerCase().contains(textEditingValue.text.toLowerCase()));
                        },
                        onSelected: (val) => facultyController.text = val,
                        fieldViewBuilder: (ctx, controller, focusNode, onFieldSubmitted) {
                          return TextField(
                            controller: controller,
                            focusNode: focusNode,
                            style: const TextStyle(color: Colors.white, fontSize: 13),
                            decoration: InputDecoration(
                              hintText: 'e.g. Dr. A. Sharma',
                              hintStyle: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
                              filled: true,
                              fillColor: const Color(0xFF1E293B),
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF334155))),
                              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF334155))),
                              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF6366F1))),
                            ),
                            onChanged: (v) => facultyController.text = v,
                          );
                        },
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('Room / Lab', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold)),
                                const SizedBox(height: 6),
                                Autocomplete<String>(
                                  initialValue: TextEditingValue(text: roomController.text),
                                  optionsBuilder: (textEditingValue) {
                                    if (textEditingValue.text.isEmpty) return availableRooms;
                                    return availableRooms.where((r) => r.toLowerCase().contains(textEditingValue.text.toLowerCase()));
                                  },
                                  onSelected: (val) => roomController.text = val,
                                  fieldViewBuilder: (ctx, controller, focusNode, onFieldSubmitted) {
                                    return TextField(
                                      controller: controller,
                                      focusNode: focusNode,
                                      style: const TextStyle(color: Colors.white, fontSize: 13),
                                      decoration: InputDecoration(
                                        hintText: 'e.g. CR-301 / Lab 1',
                                        hintStyle: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
                                        filled: true,
                                        fillColor: const Color(0xFF1E293B),
                                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF334155))),
                                        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF334155))),
                                        focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF6366F1))),
                                      ),
                                      onChanged: (v) => roomController.text = v,
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('Batch / Scope', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold)),
                                const SizedBox(height: 6),
                                TextField(
                                  controller: batchController,
                                  style: const TextStyle(color: Colors.white, fontSize: 13),
                                  decoration: InputDecoration(
                                    hintText: 'All / Batch 1 / Batch 2',
                                    hintStyle: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
                                    filled: true,
                                    fillColor: const Color(0xFF1E293B),
                                    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF334155))),
                                    enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF334155))),
                                    focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: const BorderSide(color: Color(0xFF6366F1))),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
              actions: [
                if (initialSubject.isNotEmpty && initialSubject != 'Free')
                  TextButton.icon(
                    icon: const Icon(Icons.delete_outline, color: Color(0xFFEF4444), size: 16),
                    label: const Text('Clear Slot', style: TextStyle(color: Color(0xFFEF4444))),
                    onPressed: () {
                      provider.updateSlotLecture(
                        className: targetClass,
                        day: targetDay,
                        slotNumber: targetSlot,
                        cellData: ['Free', '', '', ''],
                      );
                      setState(() {});
                      Navigator.pop(dialogCtx);
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text('Cleared $targetDay Period $targetSlot for $targetClass to Free.'),
                          backgroundColor: const Color(0xFF0F172A),
                        ),
                      );
                    },
                  ),
                TextButton(
                  onPressed: () => Navigator.pop(dialogCtx),
                  child: const Text('Cancel', style: TextStyle(color: Color(0xFF94A3B8))),
                ),
                ElevatedButton.icon(
                  icon: const Icon(Icons.check, size: 16),
                  label: const Text('Save & Assign', style: TextStyle(fontWeight: FontWeight.bold)),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF4F46E5),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: () {
                    final sub = subjectController.text.trim();
                    if (sub.isEmpty) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Please enter a subject name'), backgroundColor: Color(0xFFEF4444)),
                      );
                      return;
                    }
                    final fac = facultyController.text.trim();
                    final rm = roomController.text.trim().isNotEmpty
                        ? roomController.text.trim()
                        : provider.getHomeClassroomForDivision(targetClass);
                    final bt = batchController.text.trim().isNotEmpty ? batchController.text.trim() : 'All';

                    provider.updateSlotLecture(
                      className: targetClass,
                      day: targetDay,
                      slotNumber: targetSlot,
                      cellData: [sub, fac, rm, bt],
                    );

                    setState(() {});
                    Navigator.pop(dialogCtx);
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('Assigned "$sub" to $targetClass on $targetDay Period $targetSlot.'),
                        backgroundColor: const Color(0xFF10B981),
                        duration: const Duration(seconds: 4),
                      ),
                    );
                  },
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildFreeCell({
    required double height,
    required String day,
    required int slotNumber,
    required String className,
    required TimetableProvider provider,
  }) {
    final targetKey = '${day}_$slotNumber';
    return DragTarget<Map<String, dynamic>>(
      onAcceptWithDetails: (details) async {
        final source = details.data;
        final sourceKey = source['cellKey'] as String;
        if (sourceKey != targetKey) {
          final smartRes = await provider.smartMove(className, sourceKey, targetKey);
          if (!mounted) return;
          final blockedMsg = smartRes['error'] as String?;
          if (blockedMsg != null) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(blockedMsg), backgroundColor: const Color(0xFFB91C1C)));
            return;
          }
          setState(() {
            _lastShiftedSlot = {
              'subject': source['rawSubj'],
              'faculty': source['fac'],
              'sourceKey': sourceKey,
              'targetKey': targetKey,
              'sourceDay': source['day'],
              'sourceSlot': source['slot'],
              'targetDay': day,
              'targetSlot': slotNumber,
              'className': className,
            };
          });
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Moved "${source['rawSubj']}" to $day Period $slotNumber.${((smartRes['notes'] as List?) ?? const []).length > 1 ? ' ' + ((smartRes['notes'] as List).skip(1).join(' ')) : ''}'),
              duration: const Duration(seconds: 3),
              backgroundColor: const Color(0xFF0F172A),
              action: SnackBarAction(
                label: 'Auto-Rebalance ⚡',
                textColor: const Color(0xFF818CF8),
                onPressed: _rebalanceWithMovedSlot,
              ),
            ),
          );
        }
      },
      builder: (context, candidateData, rejectedData) {
        final isHovered = candidateData.isNotEmpty;
        return InkWell(
          onTap: () => _showAddOrEditSubjectDialog(
            context: context,
            className: className,
            day: day,
            slotNumber: slotNumber,
          ),
          child: Container(
            height: height,
            margin: const EdgeInsets.only(left: 3.0),
            decoration: BoxDecoration(
              color: isHovered ? const Color(0xFFEFF6FF) : const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: isHovered ? const Color(0xFF2563EB) : const Color(0xFF94A3B8), // High contrast slate-400 border
                width: isHovered ? 2.0 : 1.5, // 1.5px solid border on every slot
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x0A000000),
                  blurRadius: 2,
                  offset: Offset(0, 1),
                ),
              ],
            ),
            child: Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    isHovered ? '+ Drop Lecture' : '— Free Slot —',
                    style: TextStyle(
                      color: isHovered ? const Color(0xFF1D4ED8) : const Color(0xFF334155), // High contrast slate-700
                      fontWeight: FontWeight.w800,
                      fontSize: isHovered ? 11.5 : 10.5,
                    ),
                  ),
                  if (!isHovered) ...[
                    const SizedBox(height: 4),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: const Color(0xFFEEF2FF),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: const Color(0xFF6366F1), width: 0.8),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.add_circle_outline, size: 10, color: Color(0xFF4F46E5)),
                          SizedBox(width: 3),
                          Text(
                            'Add Lecture',
                            style: TextStyle(
                              color: Color(0xFF4F46E5),
                              fontSize: 8.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  String _cleanSubjectName(String raw) {
    var s = raw
        .replaceAll(RegExp(r'^[A-Z]{2,}\d+\s*[-:]?\s*'), '')
        .replaceAll(RegExp(r'\s*[-–]\s*[A-Z]{2,}\d+$'), '')
        .replaceAll(RegExp(r'\s*[\(\[]([A-Z]{2,}\d+[A-Z]*)[\)\]]\s*'), '')
        .replaceAll(RegExp(r'^[-\s]+'), '')
        .trim();
    return s.isNotEmpty ? s : raw;
  }

  Widget _buildClassCell({
    required List<String> cellData,
    required String rawSubj,
    bool isTwoHourLab = false,
    required TimetableProvider provider,
    required String className,
    required String day,
    required int slotNumber,
    required double height,
  }) {
    String fac = cellData.length > 1 ? cellData[1] : '';
    String room = cellData.length > 2 ? cellData[2] : '';
    String batch = cellData.length > 3 ? cellData[3] : '';

    if (batch != 'All' && batch != '-') {
      batch = provider.getBatchAlias(className, batch);
    } else {
      batch = '';
    }

    List<String> subjs = rawSubj.split(' | ');
    List<String> facs = fac.split(' | ');
    List<String> rooms = room.split(' | ');
    List<String> batches = batch.split(' | ');

    final cat = provider.getSubjectCategory(rawSubj);
    bool isLab = isTwoHourLab || rawSubj.toLowerCase().contains('lab') || batch.isNotEmpty;

    // Distinct Theme Palette:
    // Blue for Lectures (Theory) & Orange for Labs (Practicals) as per ENOSIS theme
    Color bgColor;
    Color txtColor;
    Color accentColor;
    Color borderOutline;
    Color badgeBg;
    Color badgeTxt;
    Color facColor;
    Color chipBg;
    Color chipBorder;
    Color chipTxt;
    String badgeText = '';

    if (isLab) {
      // ── ORANGE PALETTE FOR LABS ──────────────────────────────────────────
      bgColor = const Color(0xFFFFF7ED); // Warm Light Orange Tint (Orange 50)
      txtColor = const Color(0xFF7C2D12); // Deep Rich Rust-Orange (high contrast)
      accentColor = const Color(0xFFEA580C); // Brand Vibrant Orange 600
      borderOutline = const Color(0xFFF97316); // Crisp Orange 500 border
      badgeBg = const Color(0xFFFFEDD5); // Orange 100
      badgeTxt = const Color(0xFF9A3412); // Orange 800
      facColor = const Color(0xFFC2410C); // Orange 700
      chipBg = const Color(0xFFFFEDD5);
      chipBorder = const Color(0xFFFDBA74);
      chipTxt = const Color(0xFF9A3412);
      badgeText = '🔬 2-Hour Practical Lab';
    } else {
      // ── BLUE PALETTE FOR LECTURES (THEORY) ───────────────────────────────
      bgColor = const Color(0xFFEFF6FF); // Crisp Light Blue Tint (Blue 50)
      txtColor = const Color(0xFF0F172A); // Bold Dark Navy / Slate 900 (ultra legible)
      accentColor = const Color(0xFF2563EB); // Royal Blue 600
      borderOutline = const Color(0xFF3B82F6); // Crisp Blue 500 border
      badgeBg = const Color(0xFFDBEAFE); // Blue 100
      badgeTxt = const Color(0xFF1E40AF); // Blue 800
      facColor = const Color(0xFF1E40AF); // Blue 800
      chipBg = const Color(0xFFDBEAFE);
      chipBorder = const Color(0xFF93C5FD);
      chipTxt = const Color(0xFF1E40AF);
      if (cat == 'institutional') {
        badgeText = '🌐 Open Elective (OE)';
      } else if (cat == 'departmental') {
        final lo = rawSubj.toLowerCase();
        if (lo.contains('pe') || lo.contains('program elective') || lo.contains('professional elective')) {
          badgeText = '🏛️ Program Elective (PE)';
        } else {
          badgeText = '🏛️ Dept Elective (MDM)';
        }
      } else {
        badgeText = '📚 Theory Lecture';
      }
    }

    final currentKey = '${day}_$slotNumber';
    final dragPayload = {
      'className': className,
      'day': day,
      'slot': slotNumber,
      'cellKey': currentKey,
      'cellData': cellData,
      'rawSubj': rawSubj,
      'fac': fac,
    };

    final contentWidget = Container(
      height: height,
      margin: const EdgeInsets.only(left: 3.0),
      padding: const EdgeInsets.symmetric(horizontal: 4.0, vertical: 4.0),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: accentColor, width: 1.6),
        boxShadow: [
          BoxShadow(
            color: accentColor.withValues(alpha: 0.12),
            blurRadius: 4,
            offset: const Offset(0, 1.5),
          ),
        ],
      ),
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
            margin: const EdgeInsets.only(bottom: 2.5),
            decoration: BoxDecoration(
              color: badgeBg,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: accentColor.withValues(alpha: 0.4), width: 0.8),
            ),
            child: Text(
              badgeText,
              style: TextStyle(
                fontSize: 8.0,
                fontWeight: FontWeight.w800,
                color: badgeTxt,
                letterSpacing: 0.2,
              ),
            ),
          ),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: List.generate(subjs.length, (i) {
                String s = subjs[i].trim();
                String cleanS = _cleanSubjectName(s);
                List<String> facList = (i < facs.length ? facs[i] : '')
                    .split('/')
                    .map((f) => f.trim())
                    .where((f) => f.isNotEmpty)
                    .toList();
                String f = facList.join(', ');
                String r = i < rooms.length ? rooms[i].trim() : '';
                String b = i < batches.length ? batches[i].trim() : '';
                String chipText = b.isNotEmpty ? (r.isNotEmpty ? '$b · $r' : b) : (r.isNotEmpty ? '🏛️ $r' : '');

                return Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 2.0),
                    decoration: i > 0
                        ? BoxDecoration(
                            border: Border(left: BorderSide(color: accentColor.withValues(alpha: 0.8), width: 1)),
                          )
                        : null,
                    child: Tooltip(
                      message: '$s\n${f.isNotEmpty ? "Faculty: $f\n" : ""}${chipText.isNotEmpty ? "Location: $chipText" : ""}\n(Tap to Edit • Drag to Swap)',
                      preferBelow: false,
                      waitDuration: const Duration(milliseconds: 600),
                      child: Center(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.center,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(maxHeight: height - (isTwoHourLab ? 30 : 8)),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  cleanS,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w800,
                                    fontSize: subjs.length > 1 ? 9.5 : (isTwoHourLab ? 11.5 : 10.5),
                                    color: txtColor,
                                    height: 1.15,
                                  ),
                                  textAlign: TextAlign.center,
                                  maxLines: isTwoHourLab ? 3 : 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (f.isNotEmpty) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    f,
                                    style: TextStyle(
                                      fontSize: subjs.length > 1 ? 8.0 : (isTwoHourLab ? 9.5 : 9.0),
                                      color: facColor,
                                      fontWeight: FontWeight.w700,
                                      height: 1.1,
                                    ),
                                    textAlign: TextAlign.center,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                                if (chipText.isNotEmpty) ...[
                                  const SizedBox(height: 2.5),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: chipBg,
                                      borderRadius: BorderRadius.circular(3),
                                      border: Border.all(color: chipBorder, width: 0.8),
                                    ),
                                    child: Text(
                                      chipText,
                                      style: TextStyle(
                                        fontSize: subjs.length > 1 ? 7.5 : (isTwoHourLab ? 9.0 : 8.5),
                                        fontWeight: FontWeight.bold,
                                        color: chipTxt,
                                        height: 1.15,
                                      ),
                                      textAlign: TextAlign.center,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
        ],
      ),
    );

    return DragTarget<Map<String, dynamic>>(
      onAcceptWithDetails: (details) async {
        final source = details.data;
        final sourceKey = source['cellKey'] as String;
        final targetKey = currentKey;
        if (sourceKey != targetKey) {
          final smartRes = await provider.smartMove(className, sourceKey, targetKey);
          if (!mounted) return;
          final blockedMsg = smartRes['error'] as String?;
          if (blockedMsg != null) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(blockedMsg), backgroundColor: const Color(0xFFB91C1C)));
            return;
          }
          setState(() {
            _lastShiftedSlot = {
              'subject': source['rawSubj'],
              'faculty': source['fac'],
              'sourceKey': sourceKey,
              'targetKey': targetKey,
              'sourceDay': source['day'],
              'sourceSlot': source['slot'],
              'targetDay': day,
              'targetSlot': slotNumber,
              'className': className,
            };
          });
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Swapped "${source['rawSubj']}" with "$rawSubj" ($day Period $slotNumber).${((smartRes['notes'] as List?) ?? const []).length > 1 ? ' ' + ((smartRes['notes'] as List).skip(1).join(' ')) : ''}'),
              duration: const Duration(seconds: 3),
              backgroundColor: const Color(0xFF0F172A),
              action: SnackBarAction(
                label: 'Auto-Rebalance ⚡',
                textColor: const Color(0xFF818CF8),
                onPressed: _rebalanceWithMovedSlot,
              ),
            ),
          );
        }
      },
      builder: (context, candidateData, rejectedData) {
        final isHovered = candidateData.isNotEmpty;
        return Draggable<Map<String, dynamic>>(
          data: dragPayload,
          feedback: Material(
            elevation: 8,
            borderRadius: BorderRadius.circular(8),
            child: Container(
              width: 140,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF0F172A),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFF6366F1), width: 1.5),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _cleanSubjectName(rawSubj),
                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 11),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (fac.isNotEmpty)
                    Text(
                      fac,
                      style: const TextStyle(color: Color(0xFF818CF8), fontSize: 9),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
          ),
          childWhenDragging: Opacity(opacity: 0.35, child: contentWidget),
          child: InkWell(
            onTap: () => _showAddOrEditSubjectDialog(
              context: context,
              className: className,
              day: day,
              slotNumber: slotNumber,
              initialData: cellData,
            ),
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                border: isHovered
                    ? Border.all(color: const Color(0xFF6366F1), width: 2)
                    : Border.all(color: Colors.transparent, width: 2),
              ),
              child: contentWidget,
            ),
          ),
        );
      },
    );
  }
}