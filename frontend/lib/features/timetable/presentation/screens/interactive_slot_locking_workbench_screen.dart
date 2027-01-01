import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import '../../../../core/network/api_client.dart';
import '../../data/timetable_repository.dart';
import '../../models/teaching_assignment.dart';
import '../../models/time_slot.dart';
import '../../models/timetable_constraint.dart';
import '../../providers/timetable_provider.dart';
import 'generate_timetable_screen.dart';

class InteractiveSlotLockingWorkbenchScreen extends StatefulWidget {
  const InteractiveSlotLockingWorkbenchScreen({super.key});

  @override
  State<InteractiveSlotLockingWorkbenchScreen> createState() =>
      _InteractiveSlotLockingWorkbenchScreenState();
}

class _InteractiveSlotLockingWorkbenchScreenState
    extends State<InteractiveSlotLockingWorkbenchScreen> {
  final _repository = TimetableRepository();

  String? _selectedDivision;
  Map<String, dynamic>? _draggedSubject;

  // Locked slots map: key: "div_day_slot", value: Map of slot data
  final Map<String, Map<String, dynamic>> _lockedSlots = {};

  bool _isSavingLocks = false;
  bool _hasUnsavedChanges = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final provider = context.read<TimetableProvider>();
      // ✅ CRITICAL FIX: Always refresh assignments from backend on workbench open
      // so subjects appear even if user navigated directly to Step 4
      provider.initializeData().then((_) {
        if (provider.assignments.isEmpty) {
          provider.refreshAssignments();
        }
        _loadExistingLockedConstraints();
      });
    });
  }

  Future<void> _loadExistingLockedConstraints() async {
    final provider = context.read<TimetableProvider>();
    for (final con in provider.constraints) {
      final cat = con.category.toLowerCase();
      if (cat.contains('locked') || cat.contains('fixed') || cat.contains('force') || con.id.startsWith('lock_')) {
        for (final day in con.days) {
          for (final slot in con.slotNumbers) {
            for (final cls in con.classNames) {
              final key = '${cls}_${day}_$slot';
              _lockedSlots[key] = {
                'subject': con.subjectNames.isNotEmpty ? con.subjectNames.first : 'Locked Course',
                'faculty': con.facultyNames.isNotEmpty ? con.facultyNames.first : '',
                'className': cls,
                'day': day,
                'slot': slot,
                'isLocked': true,
                'type': 'Theory',
                'category': con.category,
              };
            }
          }
        }
      }
    }

    // Also fetch saved constraints from backend database if available
    try {
      final res = await ApiClient.get('/timetable/constraints');
      if (res.statusCode == 200) {
        final list = jsonDecode(res.body) as List<dynamic>;
        for (final item in list) {
          final cType = item['constraint_type']?.toString().toLowerCase() ?? '';
          final rType = item['rule_type']?.toString().toLowerCase() ?? '';
          final desc = item['description']?.toString() ?? '';
          if (cType.contains('fixed') || rType.contains('fixed') || desc.toLowerCase().contains('lock')) {
            final p = item['payload'] is Map ? item['payload'] as Map<String, dynamic> : <String, dynamic>{};
            String cls = p['class_name']?.toString() ?? p['className']?.toString() ?? item['class_name']?.toString() ?? '';
            String day = p['day_name']?.toString() ?? p['day']?.toString() ?? item['day_name']?.toString() ?? '';
            var slotRaw = p['slot_number'] ?? p['slot'] ?? item['slot_number'];
            String subj = p['subject_name']?.toString() ?? p['subject']?.toString() ?? item['subject_name']?.toString() ?? '';
            String fac = p['faculty_name']?.toString() ?? p['faculty']?.toString() ?? item['faculty_name']?.toString() ?? '';

            // Regex fallback from description if payload fields were normalized into UUIDs
            if (desc.isNotEmpty && (cls.isEmpty || day.isEmpty || slotRaw == null || subj.isEmpty)) {
              final reg = RegExp(r'Locked\s+(.*?)\s+on\s+(\w+)\s+Slot\s+(\d+)\s+for\s+(.*)', caseSensitive: false);
              final match = reg.firstMatch(desc);
              if (match != null) {
                if (subj.isEmpty) subj = match.group(1)?.trim() ?? '';
                if (day.isEmpty) day = match.group(2)?.trim() ?? '';
                slotRaw ??= int.tryParse(match.group(3)?.trim() ?? '');
                if (cls.isEmpty) cls = match.group(4)?.trim() ?? '';
              }
            }

            if (day.isNotEmpty && int.tryParse(day) != null) {
              final dayIndex = int.parse(day);
              final dayNames = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
              if (dayIndex >= 0 && dayIndex < dayNames.length) {
                day = dayNames[dayIndex];
              }
            }

            final slot = slotRaw is int ? slotRaw : int.tryParse(slotRaw?.toString() ?? '');
            if (cls.isNotEmpty && day.isNotEmpty && slot != null && subj.isNotEmpty) {
              final key = '${cls}_${day}_$slot';
              _lockedSlots[key] = {
                'subject': subj,
                'faculty': fac,
                'className': cls,
                'day': day,
                'slot': slot,
                'isLocked': true,
                'type': 'Theory',
                'category': 'Fixed Slot | Locked ($subj)',
              };
            }
          }
        }
      }
    } catch (_) {}

    _locksLoaded = true;
    _syncLockedSlotsToProvider();
    if (mounted) setState(() {});
  }

  bool _locksLoaded = false;

  /// Makes the database hold exactly the locks on screen (old / removed locks are deleted there).
  Future<void> _persistLocks() async {
    if (!_locksLoaded) return;
    try {
      await ApiClient.putJson('/timetable/locks', {
        'locks': _lockedSlots.values
            .map((v) => {
                  'class_name': v['className'],
                  'subject_name': v['subject'],
                  'faculty_name': v['faculty'] ?? '',
                  'day_name': v['day'],
                  'slot_number': v['slot'],
                })
            .toList(),
      });
    } catch (_) {}
  }

  void _syncLockedSlotsToProvider({bool persist = true}) {
    if (persist) {
      _persistLocks();
    }
    final provider = context.read<TimetableProvider>();
    // Clear old lock constraints first
    provider.clearLockConstraints();

    // Add current locked slots as constraints into provider
    _lockedSlots.forEach((key, val) {
      provider.addConstraint(
        TimetableConstraint(
          id: 'lock_$key',
          category: val['category'] ?? 'Fixed Slot | Locked (${val['subject']})',
          facultyNames: (val['faculty'] != null && val['faculty'].toString().trim().isNotEmpty)
              ? [val['faculty'].toString().trim()]
              : [],
          subjectNames: [val['subject'].toString().trim()],
          classNames: [val['className'].toString().trim()],
          days: [val['day'].toString().trim()],
          slotNumbers: [val['slot'] is int ? val['slot'] as int : int.parse(val['slot'].toString())],
        ),
      );
    });
  }

  static const _unassignedFaculty = {
    '', '-', '.', 'tba', 'tbd', 'staff', 'unassigned', 'unassigned faculty', 'n/a', 'na', 'none', 'visiting',
  };

  Set<String> _canonFacultySet(String raw) {
    final out = <String>{};
    for (final part in raw.split(RegExp(r'\s*[|&]\s*'))) {
      var s = part.trim().replaceAll(RegExp(r'\b(dr|prof|mr|mrs|ms|miss|shri|smt|sir|madam)\b\.?', caseSensitive: false), ' ');
      s = s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
      if (!_unassignedFaculty.contains(s)) {
        out.add(s);
      }
    }
    return out;
  }

  List<String> _detectLockedClashes() {
    final clashes = <String>[];
    final byFacSlot = <String, List<Map<String, dynamic>>>{};
    for (final entry in _lockedSlots.values) {
      final day = (entry['day'] ?? '').toString();
      final slot = entry['slot'];
      final facRaw = (entry['faculty'] ?? '').toString();
      for (final f in _canonFacultySet(facRaw)) {
        byFacSlot.putIfAbsent('${f}_${day}_$slot', () => []).add(entry);
      }
    }
    byFacSlot.forEach((k, list) {
      if (list.length < 2) return;
      final first = list.first;
      final firstCat = (first['category'] ?? '').toString().toLowerCase();
      final firstSub = (first['subject'] ?? '').toString().trim().toLowerCase();
      final isShared = firstCat.contains('institutional') || firstCat.contains('departmental');
      final allSameShared = isShared && list.every((e) =>
          (e['subject'] ?? '').toString().trim().toLowerCase() == firstSub &&
          ((e['category'] ?? '').toString().toLowerCase().contains('institutional') ||
           (e['category'] ?? '').toString().toLowerCase().contains('departmental')));
      if (!allSameShared) {
        final divs = list.map((e) => e['className']).toSet().join(', ');
        clashes.add('${first['faculty']} on ${first['day']} Period ${first['slot']} ($divs)');
      }
    });
    return clashes;
  }

  void _lockSlot(String div, String day, int slot, Map<String, dynamic> subjectData) {
    final provider = context.read<TimetableProvider>();
    final subjectName = subjectData['subjectName'] ?? subjectData['subject'] ?? 'Subject';
    final facultyName = subjectData['facultyName'] ?? subjectData['faculty'] ?? '';
    final type = subjectData['type'] ?? 'Theory';
    final subjectCategory = provider.getSubjectCategory(subjectName);

    // Multi-class cohort sync for Institutional & Departmental subjects
    List<String> targetDivs = [div];
    if (subjectCategory == 'institutional' || subjectCategory == 'departmental') {
      // every sibling division of the cohort that really has this subject (never a class that does not teach it)
      final sub = subjectName.toString().trim().toLowerCase();
      String norm(String c) => c.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
      targetDivs = provider.getCohortSiblingClasses(div).where((d) =>
          d == div ||
          provider.assignments.any((a) => a.subjectName.trim().toLowerCase() == sub && norm(a.className) == norm(d))).toList();
      if (targetDivs.isEmpty) targetDivs = [div];
    }

    // Check for faculty clash against already-locked slots in other divisions at the same day & period
    final newFacs = _canonFacultySet(facultyName.toString());
    if (newFacs.isNotEmpty) {
      final targetSet = targetDivs.toSet();
      final isSharedSubject = subjectCategory == 'institutional' || subjectCategory == 'departmental';
      for (final existing in _lockedSlots.values) {
        if ((existing['day'] ?? '') != day || existing['slot'] != slot) continue;
        final otherDiv = (existing['className'] ?? '').toString();
        if (targetSet.contains(otherDiv)) continue;

        final existingFacs = _canonFacultySet((existing['faculty'] ?? '').toString());
        final overlap = newFacs.intersection(existingFacs);
        if (overlap.isEmpty) continue;

        final otherSubj = (existing['subject'] ?? '').toString();
        final otherCat = (existing['category'] ?? '').toString().toLowerCase();
        final bothSameShared = isSharedSubject &&
            (otherCat.contains('institutional') || otherCat.contains('departmental')) &&
            otherSubj.trim().toLowerCase() == subjectName.toString().trim().toLowerCase();
        if (!bothSameShared) {
          _showLockAlert(
            'Faculty Clash: $facultyName is already locked for "$otherSubj" in $otherDiv on $day Period $slot. Unlock that slot or choose another period.',
            isBlocking: true,
          );
          return;
        }
      }
    }

    // Check if locking a shared (institutional/departmental) subject would overwrite another locked subject in a sibling division
    final normSubj = subjectName.toString().trim().toLowerCase();
    for (final d in targetDivs) {
      if (d == div) continue;
      final existing = _lockedSlots['${d}_${day}_$slot'];
      if (existing != null &&
          (existing['subject'] ?? '').toString().trim().toLowerCase() != normSubj) {
        _showLockAlert(
          'Division Clash: $d already has "${existing['subject']}" locked on $day Period $slot. Unlock it first or pick another period for "$subjectName".',
          isBlocking: true,
        );
        return;
      }
    }

    // Live soft conflict warnings (notify right away while locking)
    final warnings = <String>[];
    String normCls(String c) => c.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    final matchingAssignments = provider.assignments
        .where((a) =>
            a.subjectName.trim().toLowerCase() == normSubj &&
            normCls(a.className) == normCls(div))
        .toList();
    final isLab = type.toString().toLowerCase() == 'lab';

    if (matchingAssignments.isNotEmpty) {
      final weeklyHours = matchingAssignments
          .map((a) => a.weeklyHours)
          .reduce((a, b) => a > b ? a : b);
      final alreadyLockedForSubj = _lockedSlots.values.where((e) {
        final keyClass = (e['className'] ?? '').toString();
        final keySubj = (e['subject'] ?? '').toString().trim().toLowerCase();
        final isThisSlot = normCls(keyClass) == normCls(div) && e['day'] == day && e['slot'] == slot;
        return !isThisSlot && normCls(keyClass) == normCls(div) && keySubj == normSubj;
      }).toList();

      if (!isLab && alreadyLockedForSubj.length + 1 > weeklyHours) {
        warnings.add(
          '"$subjectName" is only $weeklyHours h/week for $div — this will be lock #${alreadyLockedForSubj.length + 1} (extra lecture added).',
        );
      }
      final workingDays = provider.days.isNotEmpty ? provider.days.length : 6;
      if (!isLab && weeklyHours <= workingDays) {
        final sameDayCount = alreadyLockedForSubj.where((e) => e['day'] == day).length;
        if (sameDayCount >= 1) {
          warnings.add(
            '"$subjectName" is already locked on $day for $div — solver allows max 1 lecture/day for this subject.',
          );
        }
      }
    }

    // Check if a Lab lock sits on an isolated period with no adjacent non-break period
    if (isLab) {
      final ordered = provider.timeSlots;
      final idx = ordered.indexWhere((s) => !s.isBreak && s.lectureNumber == slot);
      if (idx != -1) {
        final hasPrev = idx > 0 && !ordered[idx - 1].isBreak;
        final hasNext = idx < ordered.length - 1 && !ordered[idx + 1].isBreak;
        if (!hasPrev && !hasNext) {
          warnings.add(
            'Period $slot has no adjacent period without a break — a 2-period lab cannot fit here.',
          );
        }
      }
    }

    setState(() {
      for (final d in targetDivs) {
        final key = '${d}_${day}_$slot';
        _lockedSlots[key] = {
          'subject': subjectName,
          'faculty': facultyName,
          'className': d,
          'day': day,
          'slot': slot,
          'isLocked': true,
          'type': type,
          'category': subjectCategory == 'institutional'
              ? 'Fixed Slot | Locked Institutional ($subjectName)'
              : (subjectCategory == 'departmental'
                  ? 'Fixed Slot | Locked Departmental ($subjectName)'
                  : 'Fixed Slot | Locked ($subjectName)'),
        };
      }
      _hasUnsavedChanges = true;
    });

    _syncLockedSlotsToProvider();

    if (warnings.isNotEmpty) {
      _showLockAlert(warnings.join(' '), isBlocking: false);
    } else if (targetDivs.length > 1) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Locked "$subjectName" across all ${targetDivs.length} ${provider.getCohort(div)} classes (${targetDivs.join(", ")}) on $day Period $slot'),
          backgroundColor: const Color(0xFF0F172A),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  void _showLockAlert(String message, {required bool isBlocking}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            Icon(
              isBlocking ? Icons.block_rounded : Icons.warning_amber_rounded,
              color: isBlocking ? const Color(0xFFFCA5A5) : const Color(0xFFFCD34D),
              size: 22,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                message,
                style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 12.5),
              ),
            ),
          ],
        ),
        backgroundColor: isBlocking ? const Color(0xFF7F1D1D) : const Color(0xFF78350F),
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: isBlocking ? 5 : 4),
      ),
    );
  }

  void _unlockSlot(String div, String day, int slot) {
    final provider = context.read<TimetableProvider>();
    final key = '${div}_${day}_$slot';
    final slotData = _lockedSlots[key];
    if (slotData == null) return;

    final subjectName = slotData['subject'] ?? '';
    final subjectCategory = provider.getSubjectCategory(subjectName);

    setState(() {
      if (subjectCategory == 'institutional' || subjectCategory == 'departmental') {
        final siblingDivs = provider.getCohortSiblingClasses(div);
        for (final d in siblingDivs) {
          _lockedSlots.remove('${d}_${day}_$slot');
        }
      } else {
        _lockedSlots.remove(key);
      }
      _hasUnsavedChanges = true;
    });

    _syncLockedSlotsToProvider();
  }

  /// Removes EVERY lock: on screen, in the provider and in the database. The count goes back to 0.
  Future<void> _clearAllLocks() async {
    if (_lockedSlots.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('There are no locks to clear.'), backgroundColor: Color(0xFF0F172A)),
      );
      return;
    }
    final n = _lockedSlots.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear all locks?'),
        content: Text('This removes all $n locked slots from the screen and from the database. '
            'The timetable generator will no longer keep them fixed.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFB91C1C), foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Clear All Locks'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _lockedSlots.clear();
      _isSavingLocks = true;
    });
    final provider = context.read<TimetableProvider>();
    provider.clearLockConstraints();
    bool saved = true;
    try {
      final res = await ApiClient.putJson('/timetable/locks', {'locks': []});
      saved = res.statusCode < 300;
    } catch (_) {
      saved = false;
    }
    if (!mounted) return;
    setState(() {
      _isSavingLocks = false;
      _hasUnsavedChanges = !saved;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(saved
            ? 'All $n locks cleared (screen and database). Locked slots: 0.'
            : 'Locks cleared on screen, but the server could not be reached. Press Save to retry.'),
        backgroundColor: saved ? const Color(0xFF0F172A) : const Color(0xFFB91C1C),
      ),
    );
  }

  Future<void> _saveLockedSlots({bool showSuccessMessage = true}) async {
    setState(() => _isSavingLocks = true);

    _syncLockedSlotsToProvider(persist: false);

    // The database is replaced by exactly these locks (no duplicates, no old locks).
    await _persistLocks();

    setState(() {
      _isSavingLocks = false;
      _hasUnsavedChanges = false;
    });

    if (showSuccessMessage && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.check_circle_rounded, color: Color(0xFF10B981), size: 22),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  '${_lockedSlots.length} subject slot(s) locked & confirmed! They will strictly apply during timetable generation.',
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
                ),
              ),
            ],
          ),
          backgroundColor: const Color(0xFF0F172A),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: const BorderSide(color: Color(0xFF10B981), width: 1.2),
          ),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _saveAndExecuteSolver() async {
    final clashes = _detectLockedClashes();
    if (clashes.isNotEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Cannot generate with clashing locks: ${clashes.join("; ")}. Unlock one of the conflicting slots first.',
            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
          ),
          backgroundColor: const Color(0xFF7F1D1D),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 5),
        ),
      );
      return;
    }
    await _saveLockedSlots(showSuccessMessage: false);

    // Navigate to GenerateTimetableScreen to run CP-SAT with locked anchors
    if (!mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => const GenerateTimetableScreen(),
      ),
    );
  }

  Widget _buildCategoryPill({
    required String label,
    required bool isSelected,
    required Color activeBgColor,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? activeBgColor : const Color(0xFF0F172A),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: isSelected ? activeBgColor : const Color(0xFF475569),
            width: isSelected ? 1.5 : 1,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: isSelected ? Colors.white : const Color(0xFF94A3B8),
            fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
            fontSize: 11,
          ),
        ),
      ),
    );
  }

  void _showSubjectClassificationDialog() {
    final provider = context.read<TimetableProvider>();
    final allSubjects = provider.assignments
        .map((a) => a.subjectName.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList()
      ..sort();

    final Map<String, String> localCategories = {
      for (final s in allSubjects) s: provider.getSubjectCategory(s),
    };

    String searchQuery = '';

    showDialog(
      context: context,
      barrierDismissible: true,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final filteredSubjects = allSubjects
                .where((s) => s.toLowerCase().contains(searchQuery.toLowerCase()))
                .toList();

            return Dialog(
              backgroundColor: const Color(0xFF0F172A),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: const BorderSide(color: Color(0xFF334155)),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 620,
                  maxHeight: 580,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF97316).withOpacity(0.15),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Icon(Icons.category_rounded, color: Color(0xFFF97316), size: 22),
                        ),
                        const SizedBox(width: 12),
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Subject Category Classification',
                                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17, color: Colors.white),
                              ),
                              Text(
                                'Tap a category badge to instantly classify. Changes sync across sibling divisions.',
                                style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close, color: Colors.white60, size: 20),
                          onPressed: () => Navigator.pop(dialogCtx),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      onChanged: (val) => setDialogState(() => searchQuery = val),
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                      decoration: InputDecoration(
                        hintText: 'Search subjects from workload sheet...',
                        hintStyle: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
                        prefixIcon: const Icon(Icons.search, color: Color(0xFF94A3B8), size: 18),
                        filled: true,
                        fillColor: const Color(0xFF1E293B),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(color: Color(0xFF334155)),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(color: Color(0xFF334155)),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(color: Color(0xFFF97316)),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Expanded(
                      child: filteredSubjects.isEmpty
                          ? Center(
                              child: Text(
                                allSubjects.isEmpty
                                    ? 'No workload subjects found yet. Tap "+ Add Subject" to create subjects.'
                                    : 'No subjects matching "$searchQuery"',
                                style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
                              ),
                            )
                          : ListView.builder(
                              itemCount: filteredSubjects.length,
                              itemBuilder: (context, index) {
                                final sub = filteredSubjects[index];
                                final currentCat = localCategories[sub] ?? 'class';

                                return Container(
                                  margin: const EdgeInsets.only(bottom: 8),
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF1E293B),
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(color: const Color(0xFF334155)),
                                  ),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        sub,
                                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      const SizedBox(height: 6),
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 4,
                                        children: [
                                          _buildCategoryPill(
                                            label: '🌐 Inst (OE)',
                                            isSelected: currentCat == 'institutional',
                                            activeBgColor: const Color(0xFFEA580C),
                                            onTap: () => setDialogState(() => localCategories[sub] = 'institutional'),
                                          ),
                                          _buildCategoryPill(
                                            label: '🏛️ Dept (MDM)',
                                            isSelected: currentCat == 'departmental',
                                            activeBgColor: const Color(0xFFD97706),
                                            onTap: () => setDialogState(() => localCategories[sub] = 'departmental'),
                                          ),
                                          _buildCategoryPill(
                                            label: '📚 Class Core',
                                            isSelected: currentCat == 'class',
                                            activeBgColor: const Color(0xFF1E3A8A),
                                            onTap: () => setDialogState(() => localCategories[sub] = 'class'),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        TextButton(
                          onPressed: () {
                            setDialogState(() {
                              for (final s in allSubjects) {
                                localCategories[s] = 'class';
                              }
                            });
                          },
                          child: const Text('Reset All to Class Core', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12)),
                        ),
                        Row(
                          children: [
                            TextButton(
                              onPressed: () => Navigator.pop(dialogCtx),
                              child: const Text('Cancel', style: TextStyle(color: Colors.white60)),
                            ),
                            const SizedBox(width: 8),
                            ElevatedButton(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFFF97316),
                                foregroundColor: Colors.white,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                              ),
                              onPressed: () {
                                for (final entry in localCategories.entries) {
                                  provider.setSubjectCategory(entry.key, entry.value);
                                }
                                Navigator.pop(dialogCtx);
                                setState(() {});
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text('Subject categories updated successfully!'),
                                    backgroundColor: Color(0xFF0F172A),
                                    duration: Duration(seconds: 2),
                                  ),
                                );
                              },
                              child: const Text('Save Classification', style: TextStyle(fontWeight: FontWeight.bold)),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  void _showAddSubjectDialog() {
    final provider = context.read<TimetableProvider>();
    final divisions = provider.divisions;

    final nameCtrl = TextEditingController();
    final facultyCtrl = TextEditingController();
    final hoursCtrl = TextEditingController(text: '3');
    String selectedType = 'Theory';
    bool continuous = false; // theory lecture of several periods in a row
    int blockLen = 2;
    bool parallelLab = false; // Batch 1 and Batch 2 of this lab run at the same time in different labs
    final faculty2Ctrl = TextEditingController();
    String selectedCategory = 'class'; // 'institutional', 'departmental', 'class'
    final Set<String> selectedDivs = _selectedDivision != null ? {_selectedDivision!} : (divisions.isNotEmpty ? {divisions.first} : {});

    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              backgroundColor: const Color(0xFF0F172A),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: const BorderSide(color: Color(0xFF334155)),
              ),
              title: const Row(
                children: [
                  Icon(Icons.add_circle_outline, color: Color(0xFFF97316), size: 22),
                  SizedBox(width: 8),
                  Text(
                    'Quick-Add Subject / Lab',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: Colors.white),
                  ),
                ],
              ),
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TextField(
                        controller: nameCtrl,
                        style: const TextStyle(color: Colors.white, fontSize: 13.5),
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: const Color(0xFF1E293B),
                          isDense: true,
                          labelText: 'Subject / Lab Name',
                          labelStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                          floatingLabelStyle: const TextStyle(color: Color(0xFFFB923C), fontWeight: FontWeight.bold),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: facultyCtrl,
                        style: const TextStyle(color: Colors.white, fontSize: 13.5),
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: const Color(0xFF1E293B),
                          isDense: true,
                          labelText: 'Faculty In-Charge (e.g. Dr. Sharma)',
                          labelStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                          floatingLabelStyle: const TextStyle(color: Color(0xFFFB923C), fontWeight: FontWeight.bold),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        'Session Type:',
                        style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Expanded(
                            child: _buildCategoryPill(
                              label: '📖 Theory Lecture',
                              isSelected: selectedType == 'Theory',
                              activeBgColor: const Color(0xFF1E3A8A),
                              onTap: () => setDialogState(() {
                                selectedType = 'Theory';
                                hoursCtrl.text = '3';
                              }),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _buildCategoryPill(
                              label: '🔬 Lab Practical (2-Hr)',
                              isSelected: selectedType == 'Lab',
                              activeBgColor: const Color(0xFFEA580C),
                              onTap: () => setDialogState(() {
                                selectedType = 'Lab';
                                hoursCtrl.text = '2';
                              }),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: hoursCtrl,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(color: Colors.white, fontSize: 13.5),
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: const Color(0xFF1E293B),
                          isDense: true,
                          labelText: 'Weekly Hours',
                          labelStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                      ),
                      if (selectedType == 'Lab') ...[
                        const SizedBox(height: 8),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          activeColor: const Color(0xFFF97316),
                          title: const Text('Run all batches in parallel',
                              style: TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.bold)),
                          subtitle: Text(
                            parallelLab
                                ? 'Every batch gets the SAME day and time, in different labs, with a different teacher each.'
                                : 'Off: batches may be on different days / times.',
                            style: const TextStyle(color: Colors.white54, fontSize: 11),
                          ),
                          value: parallelLab,
                          onChanged: (v) => setDialogState(() => parallelLab = v),
                        ),
                        if (parallelLab) ...[
                          const SizedBox(height: 6),
                          TextField(
                            controller: faculty2Ctrl,
                            style: const TextStyle(color: Colors.white, fontSize: 13.5),
                            decoration: InputDecoration(
                              filled: true,
                              fillColor: const Color(0xFF1E293B),
                              isDense: true,
                              labelText: 'Other batches\' faculty, separated by ; (Batch 2; Batch 3 ...). The field above is Batch 1.',
                              labelStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                              floatingLabelStyle: const TextStyle(color: Color(0xFFFB923C), fontWeight: FontWeight.bold),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                            ),
                          ),
                        ],
                      ],
                      if (selectedType == 'Theory') ...[
                        const SizedBox(height: 8),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          activeColor: const Color(0xFFF97316),
                          title: const Text('Continuous lecture (periods in a row)',
                              style: TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.bold)),
                          subtitle: Text(
                            continuous
                                ? 'Every lecture is $blockLen periods back-to-back (e.g. 4 weekly hours = ${(int.tryParse(hoursCtrl.text) ?? 0) ~/ blockLen} blocks).'
                                : 'Off: ordinary 1-hour lectures.',
                            style: const TextStyle(color: Colors.white54, fontSize: 11),
                          ),
                          value: continuous,
                          onChanged: (v) => setDialogState(() => continuous = v),
                        ),
                        if (continuous)
                          Row(
                            children: [
                              const Text('Periods in a row:', style: TextStyle(color: Colors.white70, fontSize: 12)),
                              const SizedBox(width: 10),
                              for (final n in [2, 3, 4])
                                Padding(
                                  padding: const EdgeInsets.only(right: 6),
                                  child: ChoiceChip(
                                    label: Text('$n'),
                                    selected: blockLen == n,
                                    selectedColor: const Color(0xFFEA580C),
                                    labelStyle: TextStyle(color: blockLen == n ? Colors.white : Colors.white70, fontWeight: FontWeight.bold),
                                    backgroundColor: const Color(0xFF1E293B),
                                    onSelected: (_) => setDialogState(() => blockLen = n),
                                  ),
                                ),
                            ],
                          ),
                      ],
                      const SizedBox(height: 14),
                      const Text(
                        'Category:',
                        style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          _buildCategoryPill(
                            label: '🌐 Institutional (OE)',
                            isSelected: selectedCategory == 'institutional',
                            activeBgColor: const Color(0xFFEA580C),
                            onTap: () => setDialogState(() => selectedCategory = 'institutional'),
                          ),
                          _buildCategoryPill(
                            label: '🏛️ Dept (MDM/PE)',
                            isSelected: selectedCategory == 'departmental',
                            activeBgColor: const Color(0xFFD97706),
                            onTap: () => setDialogState(() => selectedCategory = 'departmental'),
                          ),
                          _buildCategoryPill(
                            label: '📚 Class Core Subject',
                            isSelected: selectedCategory == 'class',
                            activeBgColor: const Color(0xFF1E3A8A),
                            onTap: () => setDialogState(() => selectedCategory = 'class'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        'Assign to Class(es):',
                        style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: divisions.map((div) {
                          final isSel = selectedDivs.contains(div);
                          return FilterChip(
                            label: Text(div),
                            selected: isSel,
                            selectedColor: const Color(0xFFEA580C),
                            checkmarkColor: Colors.white,
                            labelStyle: TextStyle(
                              color: isSel ? Colors.white : Colors.white70,
                              fontWeight: isSel ? FontWeight.bold : FontWeight.normal,
                              fontSize: 11,
                            ),
                            backgroundColor: const Color(0xFF1E293B),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(6),
                              side: BorderSide(color: isSel ? const Color(0xFFEA580C) : const Color(0xFF475569)),
                            ),
                            onSelected: (selected) {
                              setDialogState(() {
                                if (selected) {
                                  selectedDivs.add(div);
                                } else {
                                  selectedDivs.remove(div);
                                }
                              });
                            },
                          );
                        }).toList(),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel', style: TextStyle(color: Colors.white60)),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFF97316),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: () {
                    final sName = nameCtrl.text.trim();
                    if (sName.isEmpty) return;
                    final fName = facultyCtrl.text.trim();
                    final hrs = int.tryParse(hoursCtrl.text.trim()) ?? (selectedType == 'Lab' ? 2 : 3);
                    final divs = selectedDivs.isNotEmpty ? selectedDivs.toList() : (divisions.isNotEmpty ? [divisions.first] : ['Class 1']);
                    final isParallel = selectedType == 'Lab' && parallelLab;
                    final others = faculty2Ctrl.text.split(RegExp(r'[;\n]')).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
                    final batchFaculty = <String>[fName, ...others];
                    final distinct = batchFaculty.map((e) => e.toLowerCase()).toSet();
                    if (isParallel && (fName.isEmpty || others.isEmpty || distinct.length != batchFaculty.length)) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Parallel batches need a different teacher for every batch (Batch 1, Batch 2, ...).'),
                          backgroundColor: Color(0xFFB91C1C),
                        ),
                      );
                      return;
                    }

                    provider.setSubjectCategory(sName, selectedCategory);

                    for (final div in divs) {
                      final batchNames = isParallel
                          ? [for (var bi = 1; bi <= batchFaculty.length; bi++) 'Batch $bi']
                          : [selectedType == 'Lab' ? 'Batch 1' : 'All'];
                      for (final b in batchNames) {
                        provider.addManualAssignment(
                          TeachingAssignment(
                            facultyName: isParallel ? batchFaculty[batchNames.indexOf(b)] : fName,
                            subjectName: sName,
                            subjectCode: sName.toUpperCase(),
                            className: div,
                            weeklyHours: hrs,
                            type: selectedType,
                            batch: b,
                            blockSize: (selectedType == 'Theory' && continuous) ? blockLen : 1,
                            parallelBatches: isParallel,
                          ),
                        );
                      }
                    }

                    Navigator.pop(context);
                    setState(() {});
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('Added "$sName" ($selectedType, $hrs hrs/wk${(selectedType == 'Theory' && continuous) ? ", $blockLen periods in a row" : ""}${isParallel ? ", all batches in parallel" : ""}) to ${divs.join(", ")}'),
                        backgroundColor: const Color(0xFF0F172A),
                      ),
                    );
                  },
                  child: const Text('Add to Workbench', style: TextStyle(fontWeight: FontWeight.bold)),
                ),
              ],
            );
          },
        );
      },
    );
  }

  // ── Edit Subject: search -> pick -> edit / update / delete (screen + database) ──────────────
  void _showEditSubjectsDialog() {
    final provider = context.read<TimetableProvider>();
    final searchCtrl = TextEditingController();
    String query = '';
    showDialog(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setD) {
          final rows = provider.assignments.where((a) {
            if (query.isEmpty) return true;
            final q = query.toLowerCase();
            return a.subjectName.toLowerCase().contains(q) ||
                a.facultyName.toLowerCase().contains(q) ||
                a.className.toLowerCase().contains(q) ||
                a.subjectCode.toLowerCase().contains(q);
          }).toList()
            ..sort((x, y) => '${x.subjectName}${x.className}'.compareTo('${y.subjectName}${y.className}'));
          return AlertDialog(
            title: const Text('Edit Subject'),
            content: SizedBox(
              width: 520,
              height: 440,
              child: Column(
                children: [
                  TextField(
                    controller: searchCtrl,
                    decoration: const InputDecoration(
                      prefixIcon: Icon(Icons.search),
                      hintText: 'Search subject, faculty or class',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (v) => setD(() => query = v.trim()),
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text('${rows.length} subject row(s)', style: const TextStyle(fontSize: 12, color: Colors.black54)),
                  ),
                  Expanded(
                    child: rows.isEmpty
                        ? const Center(child: Text('No subjects match your search.'))
                        : ListView.separated(
                            itemCount: rows.length,
                            separatorBuilder: (_, __) => const Divider(height: 1),
                            itemBuilder: (_, i) {
                              final a = rows[i];
                              return ListTile(
                                dense: true,
                                title: Text('${a.subjectName}  (${a.type}${a.type.toLowerCase() == 'lab' ? ' · ${a.batch}' : ''})',
                                    style: const TextStyle(fontWeight: FontWeight.w600)),
                                subtitle: Text('${a.className} · ${a.facultyName.isEmpty ? "no faculty" : a.facultyName} · ${a.weeklyHours} hrs/week'),
                                trailing: const Icon(Icons.edit_outlined, size: 18),
                                onTap: () async {
                                  final changed = await _showEditOneSubjectDialog(a);
                                  if (changed == true) setD(() {});
                                },
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
            actions: [TextButton(onPressed: () => Navigator.pop(dialogCtx), child: const Text('Close'))],
          );
        },
      ),
    );
  }

  /// Edit form for ONE workload row. Returns true when something was saved or deleted.
  Future<bool?> _showEditOneSubjectDialog(TeachingAssignment a) {
    final provider = context.read<TimetableProvider>();
    final nameCtrl = TextEditingController(text: a.subjectName);
    final codeCtrl = TextEditingController(text: a.subjectCode);
    final facCtrl = TextEditingController(text: a.facultyName);
    final hoursCtrl = TextEditingController(text: '${a.weeklyHours}');
    final batchCtrl = TextEditingController(text: a.batch);
    String cls = a.className;
    final classes = {...provider.divisions, a.className}.toList();
    String type = a.type;
    int blockLen = a.blockSize;
    bool parallel = a.parallelBatches;
    bool busy = false;
    // Every batch row of this lab (same division + subject). The parallel switch belongs to the whole lab, so it is
    // offered whenever the lab has TWO OR MORE batches and is saved on all of its batch rows.
    List<TeachingAssignment> siblingRows() => provider.assignments
        .where((x) => x.type.toLowerCase() == 'lab' && x.className == a.className && x.subjectName == a.subjectName)
        .toList();
    final batchRows = siblingRows().length;
    return showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setE) {
          Future<void> save() async {
            final name = nameCtrl.text.trim();
            final hrs = int.tryParse(hoursCtrl.text.trim());
            if (name.isEmpty || hrs == null || hrs <= 0) {
              ScaffoldMessenger.of(ctx).showSnackBar(
                const SnackBar(content: Text('Enter a subject name and a valid number of weekly hours.')),
              );
              return;
            }
            setE(() => busy = true);
            final isLab = type.toLowerCase() == 'lab';
            final updated = a.copyWith(
              subjectName: name,
              subjectCode: codeCtrl.text.trim().isEmpty ? name.toUpperCase() : codeCtrl.text.trim(),
              facultyName: facCtrl.text.trim(),
              className: cls,
              type: type,
              weeklyHours: hrs,
              batch: isLab ? (batchCtrl.text.trim().isEmpty ? 'Batch 1' : batchCtrl.text.trim()) : 'All',
              blockSize: isLab ? 1 : blockLen,
              parallelBatches: isLab && parallel && batchRows >= 2,
            );
            final err = await provider.updateAssignment(a, updated);
            if (!ctx.mounted) return;
            if (err != null) {
              setE(() => busy = false);
              ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text(err), backgroundColor: const Color(0xFFB91C1C)));
              return;
            }
            // keep the other batches of the same lab in step with the switch (2 or more batches run together)
            if (isLab && batchRows >= 2) {
              for (final sib in siblingRows()) {
                if (identical(sib, a) || sib.batch == updated.batch && sib.facultyName == updated.facultyName && sib.className == updated.className) continue;
                if (sib.parallelBatches != parallel) {
                  await provider.updateAssignment(sib, sib.copyWith(parallelBatches: parallel));
                }
              }
            }
            Navigator.pop(ctx, true);
            if (mounted) {
              setState(() {});
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Updated "$name" (${updated.className}).')));
            }
          }

          Future<void> remove() async {
            final sure = await showDialog<bool>(
              context: ctx,
              builder: (c2) => AlertDialog(
                title: const Text('Delete this subject?'),
                content: Text('"${a.subjectName}" for ${a.className}${a.type.toLowerCase() == 'lab' ? ' (${a.batch})' : ''} '
                    'will be removed from the workload and the database. Other subjects are not touched.'),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(c2, false), child: const Text('Cancel')),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFB91C1C), foregroundColor: Colors.white),
                    onPressed: () => Navigator.pop(c2, true),
                    child: const Text('Delete'),
                  ),
                ],
              ),
            );
            if (sure != true) return;
            setE(() => busy = true);
            final err = await provider.deleteAssignmentRow(a);
            if (!ctx.mounted) return;
            if (err != null) {
              setE(() => busy = false);
              ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text(err), backgroundColor: const Color(0xFFB91C1C)));
              return;
            }
            Navigator.pop(ctx, true);
            if (mounted) {
              setState(() {});
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Deleted "${a.subjectName}" (${a.className}).')));
            }
          }

          InputDecoration dec(String l) => InputDecoration(labelText: l, isDense: true, border: const OutlineInputBorder());
          return AlertDialog(
            title: const Text('Edit Subject'),
            content: SizedBox(
              width: 440,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(controller: nameCtrl, decoration: dec('Subject name')),
                    const SizedBox(height: 10),
                    TextField(controller: codeCtrl, decoration: dec('Subject code')),
                    const SizedBox(height: 10),
                    TextField(controller: facCtrl, decoration: dec('Faculty')),
                    const SizedBox(height: 10),
                    DropdownButtonFormField<String>(
                      value: cls,
                      decoration: dec('Class / division'),
                      items: classes.map((c) => DropdownMenuItem(value: c, child: Text(c))).toList(),
                      onChanged: (v) => setE(() => cls = v ?? cls),
                    ),
                    const SizedBox(height: 10),
                    DropdownButtonFormField<String>(
                      value: type.toLowerCase() == 'lab' ? 'Lab' : 'Theory',
                      decoration: dec('Type'),
                      items: const [
                        DropdownMenuItem(value: 'Theory', child: Text('Theory')),
                        DropdownMenuItem(value: 'Lab', child: Text('Lab')),
                      ],
                      onChanged: (v) => setE(() => type = v ?? type),
                    ),
                    const SizedBox(height: 10),
                    TextField(controller: hoursCtrl, keyboardType: TextInputType.number, decoration: dec('Weekly hours')),
                    if (type.toLowerCase() == 'lab') ...[
                      const SizedBox(height: 10),
                      TextField(controller: batchCtrl, decoration: dec('Batch (e.g. Batch 1)')),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Run all batches in parallel'),
                        subtitle: Text(
                          batchRows >= 2
                              ? 'All $batchRows batches of this lab run at the same time in different labs (needs a different teacher for each batch).'
                              : 'Needs 2 or more batches: add the other batch rows of this lab first.',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        value: parallel && batchRows >= 2,
                        onChanged: batchRows >= 2 ? (v) => setE(() => parallel = v) : null,
                      ),
                    ] else ...[
                      const SizedBox(height: 10),
                      DropdownButtonFormField<int>(
                        value: blockLen < 1 ? 1 : (blockLen > 4 ? 4 : blockLen),
                        decoration: dec('Periods in a row (1 = ordinary lecture)'),
                        items: [1, 2, 3, 4].map((n) => DropdownMenuItem(value: n, child: Text('$n'))).toList(),
                        onChanged: (v) => setE(() => blockLen = v ?? 1),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: busy ? null : remove,
                child: const Text('Delete', style: TextStyle(color: Color(0xFFB91C1C))),
              ),
              TextButton(onPressed: busy ? null : () => Navigator.pop(ctx, false), child: const Text('Cancel')),
              ElevatedButton(onPressed: busy ? null : save, child: Text(busy ? 'Saving...' : 'Update')),
            ],
          );
        },
      ),
    );
  }

  void _showQuickAssignSlotDialog(String div, String day, int slotNum) {
    final provider = context.read<TimetableProvider>();
    final allSubjectNames = provider.assignments
        .map((a) => a.subjectName.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList()
      ..sort();
    final allFacultyNames = provider.assignments
        .map((a) => a.facultyName.trim())
        .where((f) => f.isNotEmpty)
        .toSet()
        .toList()
      ..sort();

    final nameCtrl = TextEditingController();
    final facultyCtrl = TextEditingController();
    String selectedType = 'Theory';
    String selectedCategory = 'class';

    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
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
                      color: const Color(0xFFEA580C).withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.lock_clock_rounded, color: Color(0xFFEA580C), size: 22),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Lock & Assign Slot: $day Period $slotNum',
                          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: Colors.white),
                        ),
                        Text(
                          'Class: $div',
                          style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Select / Type Subject Name:', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 6),
                      Autocomplete<String>(
                        optionsBuilder: (textEditingValue) {
                          if (textEditingValue.text.isEmpty) return allSubjectNames;
                          return allSubjectNames.where((s) => s.toLowerCase().contains(textEditingValue.text.toLowerCase()));
                        },
                        onSelected: (val) {
                          nameCtrl.text = val;
                          final match = provider.assignments.firstWhere(
                            (a) => a.subjectName.trim().toLowerCase() == val.toLowerCase(),
                            orElse: () => provider.assignments.first,
                          );
                          if (match.facultyName.isNotEmpty && facultyCtrl.text.isEmpty) {
                            facultyCtrl.text = match.facultyName;
                          }
                          setDialogState(() {
                            selectedCategory = provider.getSubjectCategory(val);
                            selectedType = match.type;
                          });
                        },
                        fieldViewBuilder: (ctx, controller, focusNode, onFieldSubmitted) {
                          return TextField(
                            controller: controller,
                            focusNode: focusNode,
                            style: const TextStyle(color: Colors.white, fontSize: 13.5),
                            decoration: InputDecoration(
                              hintText: 'e.g. Operating Systems / PE-1: NLP',
                              hintStyle: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
                              filled: true,
                              fillColor: const Color(0xFF1E293B),
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFF334155))),
                              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFF334155))),
                              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFEA580C))),
                            ),
                            onChanged: (v) => nameCtrl.text = v,
                          );
                        },
                      ),
                      const SizedBox(height: 14),
                      const Text('Faculty Name:', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 6),
                      Autocomplete<String>(
                        optionsBuilder: (textEditingValue) {
                          if (textEditingValue.text.isEmpty) return allFacultyNames;
                          return allFacultyNames.where((f) => f.toLowerCase().contains(textEditingValue.text.toLowerCase()));
                        },
                        onSelected: (val) => facultyCtrl.text = val,
                        fieldViewBuilder: (ctx, controller, focusNode, onFieldSubmitted) {
                          return TextField(
                            controller: controller,
                            focusNode: focusNode,
                            style: const TextStyle(color: Colors.white, fontSize: 13.5),
                            decoration: InputDecoration(
                              hintText: 'e.g. Dr. A. Sharma',
                              hintStyle: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
                              filled: true,
                              fillColor: const Color(0xFF1E293B),
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFF334155))),
                              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFF334155))),
                              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFEA580C))),
                            ),
                            onChanged: (v) => facultyCtrl.text = v,
                          );
                        },
                      ),
                      const SizedBox(height: 14),
                      const Text('Category (Controls Cohort Auto-Sync):', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          _buildCategoryPill(
                            label: '🌐 Institutional (OE)',
                            isSelected: selectedCategory == 'institutional',
                            activeBgColor: const Color(0xFFEA580C),
                            onTap: () => setDialogState(() => selectedCategory = 'institutional'),
                          ),
                          _buildCategoryPill(
                            label: '🏛️ Dept (MDM/PE)',
                            isSelected: selectedCategory == 'departmental',
                            activeBgColor: const Color(0xFFD97706),
                            onTap: () => setDialogState(() => selectedCategory = 'departmental'),
                          ),
                          _buildCategoryPill(
                            label: '📚 Class Core',
                            isSelected: selectedCategory == 'class',
                            activeBgColor: const Color(0xFF1E3A8A),
                            onTap: () => setDialogState(() => selectedCategory = 'class'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel', style: TextStyle(color: Colors.white60)),
                ),
                ElevatedButton.icon(
                  icon: const Icon(Icons.lock, size: 16),
                  label: const Text('Lock into Slot', style: TextStyle(fontWeight: FontWeight.bold)),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFEA580C),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: () {
                    final sName = nameCtrl.text.trim();
                    if (sName.isEmpty) return;
                    final fName = facultyCtrl.text.trim();
                    provider.setSubjectCategory(sName, selectedCategory);
                    final subjectData = {
                      'subjectName': sName,
                      'facultyName': fName,
                      'type': selectedType,
                      'category': selectedCategory,
                    };
                    Navigator.pop(context);
                    _lockSlot(div, day, slotNum, subjectData);
                  },
                ),
              ],
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TimetableProvider>();
    final divisions = provider.divisions;
    final assignments = provider.assignments;
    final days = provider.days;
    final timeSlots = provider.timeSlots;

    if (_selectedDivision == null && divisions.isNotEmpty) {
      _selectedDivision = divisions.first;
    }

    final selectedClass = _selectedDivision;
    final cohort = selectedClass != null ? provider.getCohort(selectedClass) : 'TY';
    final siblingDivs = selectedClass != null ? provider.getCohortSiblingClasses(selectedClass) : divisions;

    // Robust class matching helper for dash/space variations (e.g. "TY-A" vs "TY A")
    bool classesMatch(String c1, String c2) {
      if (c1.isEmpty || c2.isEmpty) return true;
      final s1 = c1.trim().toLowerCase();
      final s2 = c2.trim().toLowerCase();
      if (s1 == s2 || s1 == 'all' || s2 == 'all') return true;
      final clean1 = s1.replaceAll(RegExp(r'[^a-z0-9]'), '');
      final clean2 = s2.replaceAll(RegExp(r'[^a-z0-9]'), '');
      if (clean1 == clean2) return true;
      if (clean1.contains(clean2) || clean2.contains(clean1)) return true;
      return false;
    }

    // Filter assignments dynamically by category
    final Map<String, Map<String, dynamic>> oeMap = {};
    final Map<String, Map<String, dynamic>> mdmMap = {};
    final Map<String, Map<String, dynamic>> classMap = {};
    final Map<String, Map<String, dynamic>> fallbackClassMap = {};
    // subjects (lower-case name) that really belong to the selected class: only these are shown in the tray
    final Set<String> oeForClass = {};
    final Set<String> mdmForClass = {};

    for (final a in assignments) {
      final s = a.subjectName.trim();
      if (s.isEmpty) continue;
      final cat = provider.getSubjectCategory(s);

      final isExactClassMatch = classesMatch(a.className, selectedClass ?? '');

      if (cat == 'institutional') {
        final key = s.toLowerCase();
        if (a.className.isNotEmpty && isExactClassMatch) oeForClass.add(key);
        if (oeMap.containsKey(key)) {
          final curDivs = oeMap[key]!['divisions'] as List<String>;
          if (a.className.isNotEmpty && !curDivs.contains(a.className)) {
            curDivs.add(a.className);
          }
        } else {
          oeMap[key] = {
            'subjectName': s,
            'facultyName': a.facultyName.trim(),
            'type': a.type,
            'weeklyHours': a.weeklyHours,
            'category': 'Institutional Elective',
            'divisions': a.className.isNotEmpty && a.className != 'All' ? [a.className] : siblingDivs,
          };
        }
      } else if (cat == 'departmental') {
        final key = s.toLowerCase();
        if (a.className.isNotEmpty && isExactClassMatch) mdmForClass.add(key);
        if (mdmMap.containsKey(key)) {
          final curDivs = mdmMap[key]!['divisions'] as List<String>;
          if (a.className.isNotEmpty && !curDivs.contains(a.className)) {
            curDivs.add(a.className);
          }
        } else {
          mdmMap[key] = {
            'subjectName': s,
            'facultyName': a.facultyName.trim(),
            'type': a.type,
            'weeklyHours': a.weeklyHours,
            'category': 'Departmental Elective',
            'divisions': a.className.isNotEmpty && a.className != 'All' ? [a.className] : siblingDivs,
          };
        }
      } else {
        // Class-Level Core Subject
        final key = '${s.toLowerCase()}_${a.type}_${a.batch}';
        final itemData = {
          'subjectName': s,
          'facultyName': a.facultyName.trim(),
          'type': a.type,
          'weeklyHours': a.weeklyHours,
          'category': 'Class Core Subject',
          'divisions': [a.className.isNotEmpty ? a.className : (selectedClass ?? 'All')],
          'batch': a.batch,
        };
        fallbackClassMap[key] = itemData;

        if (isExactClassMatch) {
          if (!classMap.containsKey(key)) {
            classMap[key] = itemData;
          }
        }
      }
    }

    // class-wise filtering: a subject is listed only for a class it is actually assigned to
    // (its 'divisions' still lists every class it spans, so locking keeps syncing across the cohort)
    final openElectivesList = oeMap.entries.where((e) => oeForClass.contains(e.key)).map((e) => e.value).toList();
    final mdmElectivesList = mdmMap.entries.where((e) => mdmForClass.contains(e.key)).map((e) => e.value).toList();
    final classAssignmentsList = classMap.values.toList();

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        elevation: 0,
        backgroundColor: const Color(0xFF0F172A),
        foregroundColor: Colors.white,
        title: const Row(
          children: [
            Icon(Icons.lock_clock_outlined, color: Color(0xFFF97316), size: 20),
            SizedBox(width: 6),
            Flexible(
              child: Text(
                'Pre-Assignment & Locking Workbench',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14, color: Colors.white),
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: Badge(
              isLabelVisible: _lockedSlots.isNotEmpty,
              label: Text('${_lockedSlots.length}', style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold)),
              backgroundColor: _hasUnsavedChanges ? const Color(0xFFF59E0B) : const Color(0xFF10B981),
              child: const Icon(Icons.save_rounded, color: Colors.white, size: 22),
            ),
            tooltip: 'Save Locked Slots',
            onPressed: _lockedSlots.isEmpty ? null : () => _saveLockedSlots(),
          ),
          IconButton(
            icon: const Icon(Icons.lock_reset_rounded, color: Colors.white, size: 22),
            tooltip: 'Clear All Locks',
            onPressed: _lockedSlots.isEmpty ? null : _clearAllLocks,
          ),
          IconButton(
            icon: const Icon(Icons.edit_note_rounded, color: Color(0xFFFB923C), size: 22),
            tooltip: 'Edit Subject',
            onPressed: _showEditSubjectsDialog,
          ),
          IconButton(
            icon: const Icon(Icons.category, color: Color(0xFFFB923C), size: 20),
            tooltip: 'Classify Subjects',
            onPressed: _showSubjectClassificationDialog,
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // ── TOP WORKBENCH BANNER ─────────────────────────────────────────
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF0F172A), Color(0xFF1E293B)],
                ),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0xFF334155)),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF0F172A).withValues(alpha: 0.14),
                    blurRadius: 10,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFEA580C).withValues(alpha: 0.25),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Icon(Icons.touch_app, color: Color(0xFFFB923C), size: 24),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Visual Slot Placement & Priority Cohort Locking',
                              style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 14),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              'Locking an Institutional (OE) or Dept (MDM) subject on $selectedClass auto-syncs across all $cohort classes. CP-SAT optimizes remaining lectures conflict-free.',
                              style: TextStyle(color: const Color(0xFFFB923C).withValues(alpha: 0.9), fontSize: 11.5),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ElevatedButton.icon(
                        icon: _isSavingLocks
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                              )
                            : const Icon(Icons.check_circle_rounded, size: 18),
                        label: Text(
                          _isSavingLocks
                              ? 'Saving Locks...'
                              : 'Save Locked Slots (${_lockedSlots.length})',
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF10B981),
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                          elevation: 2,
                        ),
                        onPressed: _isSavingLocks ? null : () => _saveLockedSlots(),
                      ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.lock_open_rounded, size: 18),
                        label: const Text('Clear All Locks', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: const Color(0xFFFCA5A5),
                          side: const BorderSide(color: Color(0xFFB91C1C)),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        ),
                        onPressed: _isSavingLocks || _lockedSlots.isEmpty ? null : _clearAllLocks,
                      ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.edit_note_rounded, size: 20),
                        label: const Text('Edit Subject', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.white,
                          side: const BorderSide(color: Color(0xFF64748B)),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        ),
                        onPressed: _showEditSubjectsDialog,
                      ),
                      ElevatedButton.icon(
                        icon: const Icon(Icons.play_arrow_rounded, size: 20),
                        label: const Text('Auto-Generate', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFFF97316),
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        ),
                        onPressed: _saveAndExecuteSolver,
                      ),
                      if (_lockedSlots.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                          decoration: BoxDecoration(
                            color: _hasUnsavedChanges
                                ? const Color(0xFFF59E0B).withValues(alpha: 0.18)
                                : const Color(0xFF10B981).withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: _hasUnsavedChanges ? const Color(0xFFF59E0B) : const Color(0xFF10B981),
                              width: 1,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _hasUnsavedChanges ? Icons.info_outline : Icons.verified_rounded,
                                color: _hasUnsavedChanges ? const Color(0xFFF59E0B) : const Color(0xFF10B981),
                                size: 15,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                _hasUnsavedChanges ? 'Unsaved Locks (Click Save)' : 'All Locks Confirmed',
                                style: TextStyle(
                                  color: _hasUnsavedChanges ? const Color(0xFFF59E0B) : const Color(0xFF10B981),
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.bold,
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

            const SizedBox(height: 18),

            // ── DIVISION SELECTOR & HOME CLASSROOM BADGE ─────────────────────
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFCBD5E1)),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: _selectedDivision,
                      isExpanded: true,
                      hint: const Text('Select Division to Inspect'),
                      items: divisions.map((d) {
                        return DropdownMenuItem(
                          value: d,
                          child: Text(
                            d,
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5),
                            overflow: TextOverflow.ellipsis,
                          ),
                        );
                      }).toList(),
                      onChanged: (val) => setState(() => _selectedDivision = val),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                  decoration: BoxDecoration(
                    color: const Color(0xFF0F172A),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFF334155)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.meeting_room, color: Color(0xFFF97316), size: 16),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          'Home Classroom: ${_selectedDivision != null ? provider.getHomeClassroomForDivision(_selectedDivision!) : "Assigned"}',
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),

            const SizedBox(height: 18),

            // ── SUBJECT PALETTES (TRAY) ──────────────────────────────────────
            _buildSubjectPalettes(
              openElectives: openElectivesList,
              mdmElectives: mdmElectivesList,
              classAssignments: classAssignmentsList,
            ),

            const SizedBox(height: 20),

            // ── INTERACTIVE TIMETABLE GRID WITH LOCKS ────────────────────────
            _buildInteractiveLockingGrid(
              days: days,
              timeSlots: timeSlots,
              selectedDivision: _selectedDivision ?? (divisions.isNotEmpty ? divisions.first : 'Division A'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSubjectPalettes({
    required List<Map<String, dynamic>> openElectives,
    required List<Map<String, dynamic>> mdmElectives,
    required List<Map<String, dynamic>> classAssignments,
  }) {
    final provider = context.watch<TimetableProvider>();
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.03),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Subject tray header — wraps on narrow screens
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6,
            runSpacing: 6,
            children: [
              const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.palette_outlined, color: Color(0xFFEA580C), size: 18),
                  SizedBox(width: 6),
                  Text(
                    'Subject Tray',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: Color(0xFF0F172A)),
                  ),
                ],
              ),
              TextButton.icon(
                icon: const Icon(Icons.category, size: 14, color: Color(0xFF0F172A)),
                label: const Text('Classify', style: TextStyle(color: Color(0xFF0F172A), fontWeight: FontWeight.bold, fontSize: 11)),
                style: TextButton.styleFrom(
                  backgroundColor: const Color(0xFFF1F5F9),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: _showSubjectClassificationDialog,
              ),
              TextButton.icon(
                icon: const Icon(Icons.add, size: 14, color: Color(0xFFEA580C)),
                label: const Text('Add Subject', style: TextStyle(color: Color(0xFFEA580C), fontWeight: FontWeight.bold, fontSize: 11)),
                style: TextButton.styleFrom(
                  backgroundColor: const Color(0xFFFFF7ED),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: _showAddSubjectDialog,
              ),
              InkWell(
                onTap: _lockedSlots.isEmpty ? null : () => _saveLockedSlots(),
                borderRadius: BorderRadius.circular(6),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: _hasUnsavedChanges
                        ? const Color(0xFFF59E0B).withValues(alpha: 0.15)
                        : const Color(0xFF10B981).withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: _hasUnsavedChanges ? const Color(0xFFF59E0B) : const Color(0xFF10B981),
                      width: 1,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _hasUnsavedChanges ? Icons.lock_clock : Icons.check_circle_rounded,
                        color: _hasUnsavedChanges ? const Color(0xFFF59E0B) : const Color(0xFF10B981),
                        size: 13,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        _hasUnsavedChanges
                            ? '${_lockedSlots.length} Locked (Click to Save)'
                            : '${_lockedSlots.length} Locked (Saved ✓)',
                        style: TextStyle(
                          color: _hasUnsavedChanges ? const Color(0xFFD97706) : const Color(0xFF059669),
                          fontWeight: FontWeight.bold,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              // ✅ Reload button for refreshing assignments from backend
              if (provider.isLoading)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFEA580C)),
                )
              else
                InkWell(
                  onTap: () async {
                    await provider.refreshAssignments();
                    if (mounted) setState(() {});
                  },
                  borderRadius: BorderRadius.circular(6),
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.refresh, size: 13, color: Color(0xFF475569)),
                        SizedBox(width: 3),
                        Text('Reload', style: TextStyle(fontSize: 10, color: Color(0xFF475569))),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          DefaultTabController(
            length: 3,
            child: Column(
              children: [
                const TabBar(
                  isScrollable: true,
                  tabAlignment: TabAlignment.start,
                  labelColor: Color(0xFF4F46E5),
                  unselectedLabelColor: Color(0xFF64748B),
                  indicatorColor: Color(0xFF4F46E5),
                  labelStyle: TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                  tabs: [
                    Tab(text: '🌐 Institutional (OE)'),
                    Tab(text: '🏛️ Departmental (MDM/PE)'),
                    Tab(text: '📚 Class Core Subjects & Labs'),
                  ],
                ),
                const SizedBox(height: 12),
                SizedBox(
                  height: 106,
                  child: TabBarView(
                    children: [
                      _buildChipList(openElectives, 'Institutional Elective', const Color(0xFF064E3B), const Color(0xFFECFDF5), const Color(0xFF10B981)),
                      _buildChipList(mdmElectives, 'Departmental Elective', const Color(0xFF581C87), const Color(0xFFFAF5FF), const Color(0xFFA855F7)),
                      _buildChipList(classAssignments, 'Class Core Subject', const Color(0xFF3730A3), const Color(0xFFEEF2FF), const Color(0xFF818CF8)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildChipList(List<Map<String, dynamic>> items, String category, Color textColor, Color bgColor, Color borderColor) {
    if (items.isEmpty) {
      final provider = context.read<TimetableProvider>();
      return Center(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'No $category records found.',
                style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
              ),
              const SizedBox(width: 8),
              TextButton.icon(
                icon: const Icon(Icons.refresh, size: 13, color: Color(0xFFEA580C)),
                label: const Text('Reload Workload', style: TextStyle(fontSize: 11, color: Color(0xFFEA580C), fontWeight: FontWeight.bold)),
                onPressed: () async {
                  await provider.refreshAssignments();
                  if (mounted) setState(() {});
                },
              ),
              const SizedBox(width: 4),
              TextButton.icon(
                icon: const Icon(Icons.category, size: 13, color: Color(0xFF4F46E5)),
                label: const Text('Classify', style: TextStyle(fontSize: 11, color: Color(0xFF4F46E5))),
                onPressed: _showSubjectClassificationDialog,
              ),
              const SizedBox(width: 4),
              TextButton.icon(
                icon: const Icon(Icons.add, size: 13, color: Color(0xFF10B981)),
                label: const Text('+ Add Subject', style: TextStyle(fontSize: 11, color: Color(0xFF10B981), fontWeight: FontWeight.bold)),
                onPressed: _showAddSubjectDialog,
              ),
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      scrollDirection: Axis.horizontal,
      itemCount: items.length,
      separatorBuilder: (_, __) => const SizedBox(width: 10),
      itemBuilder: (context, index) {
        final a = items[index];
        final subName = a['subjectName'] as String? ?? 'Subject';
        final facName = a['facultyName'] as String? ?? '';
        final hrs = a['weeklyHours'] as int? ?? 3;
        final type = a['type'] as String? ?? 'Theory';
        final divs = (a['divisions'] is List) ? (a['divisions'] as List).join(', ') : '';

        final subjectData = {
          'subjectName': subName,
          'facultyName': facName,
          'weeklyHours': hrs,
          'type': type,
          'category': category,
          'divisions': a['divisions'],
        };

        return Draggable<Map<String, dynamic>>(
          data: subjectData,
          feedback: Material(
            elevation: 6,
            borderRadius: BorderRadius.circular(10),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF0F172A),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: borderColor, width: 1.5),
              ),
              child: Text(
                '$subName (${facName.isNotEmpty ? facName : "All"})',
                style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12),
              ),
            ),
          ),
          child: InkWell(
            onTap: () {
              setState(() => _draggedSubject = subjectData);
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text('Selected "$subName". Tap any grid cell below to lock it!'),
                  duration: const Duration(seconds: 2),
                ),
              );
            },
            child: Container(
              width: 195,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: bgColor,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: borderColor),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    subName,
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: textColor),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    facName.isNotEmpty ? facName : '$type • $hrs hrs/wk',
                    style: const TextStyle(fontSize: 10.5, color: Color(0xFF475569)),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (divs.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                      decoration: BoxDecoration(
                        color: borderColor.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        'Div: $divs',
                        style: TextStyle(fontSize: 9, fontWeight: FontWeight.bold, color: textColor),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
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

  Widget _buildInteractiveLockingGrid({
    required List<String> days,
    required List<TimeSlot> timeSlots,
    required String selectedDivision,
  }) {
    if (days.isEmpty || timeSlots.isEmpty) {
      return const Center(child: Text('Please configure working days and time slots first.'));
    }

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.grid_on, color: Color(0xFF0F172A), size: 17),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        'Weekly Schedule Grid: $selectedDivision',
                        style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: Color(0xFF0F172A)),
                        overflow: TextOverflow.ellipsis,
                        maxLines: 1,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                const Text(
                  'Tap or drop a subject card into a slot to lock it 🔒',
                  style: TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: DataTable(
              headingRowColor: WidgetStateProperty.all(const Color(0xFF0F172A)),
              columns: [
                const DataColumn(label: Text('Day', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.white))),
                ...timeSlots.map((ts) {
                  final sNum = ts.lectureNumber;
                  final sTime = ts.startTime;
                  final isBreak = ts.isBreak;
                  return DataColumn(
                    label: Text(
                      isBreak ? 'Break\n($sTime)' : 'Period $sNum\n$sTime',
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 11, color: Colors.white),
                      textAlign: TextAlign.center,
                    ),
                  );
                }),
              ],
              rows: days.map((day) {
                return DataRow(
                  cells: [
                    DataCell(Text(day, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFF0F172A)))),
                    ...timeSlots.map((ts) {
                      final slotNum = ts.lectureNumber;
                      final isBreak = ts.isBreak;
                      final key = '${selectedDivision}_${day}_$slotNum';
                      final lockedData = _lockedSlots[key];

                      if (isBreak) {
                        return DataCell(
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: const Color(0xFFCBD5E1), width: 1.0),
                            ),
                            child: const Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.coffee_rounded, size: 11, color: Color(0xFF64748B)),
                                SizedBox(width: 3),
                                Text(
                                  'BREAK',
                                  style: TextStyle(color: Color(0xFF475569), fontSize: 9.5, fontWeight: FontWeight.w800),
                                ),
                              ],
                            ),
                          ),
                        );
                      }

                      return DataCell(
                        DragTarget<Map<String, dynamic>>(
                          onAcceptWithDetails: (details) {
                            _lockSlot(selectedDivision, day, slotNum, details.data);
                          },
                          builder: (context, candidateData, rejectedData) {
                            if (lockedData != null) {
                              return InkWell(
                                onTap: () => _unlockSlot(selectedDivision, day, slotNum),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFEEF2FF),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: const Color(0xFF818CF8), width: 1.5),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(Icons.lock, color: Color(0xFF4F46E5), size: 14),
                                      const SizedBox(width: 4),
                                      Flexible(
                                        child: Text(
                                          lockedData['subject'],
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w800,
                                            fontSize: 11,
                                            color: Color(0xFF3730A3),
                                          ),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            }

                            return InkWell(
                              onTap: () {
                                if (_draggedSubject != null) {
                                  _lockSlot(selectedDivision, day, slotNum, _draggedSubject!);
                                } else {
                                  _showQuickAssignSlotDialog(selectedDivision, day, slotNum);
                                }
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                decoration: BoxDecoration(
                                  color: candidateData.isNotEmpty ? const Color(0xFFF0FDF4) : Colors.transparent,
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(color: candidateData.isNotEmpty ? const Color(0xFF22C55E) : Colors.grey.shade200),
                                ),
                                child: const Center(
                                  child: Text(
                                    '+ Assign',
                                    style: TextStyle(color: Color(0xFF94A3B8), fontSize: 10.5),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      );
                    }),
                  ],
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}
