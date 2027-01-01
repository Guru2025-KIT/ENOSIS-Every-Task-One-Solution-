import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/network/api_client.dart';
import '../data/timetable_repository.dart';
import '../models/teaching_assignment.dart';
import '../models/time_slot.dart';
import '../models/timetable_constraint.dart';
import '../models/room.dart';

class SaveTimetableResult {
  final bool success;
  final bool savedLocallyOnly;
  final String message;

  const SaveTimetableResult({
    required this.success,
    required this.savedLocallyOnly,
    required this.message,
  });
}

class TimetableProvider extends ChangeNotifier {
  final TimetableRepository _repository = TimetableRepository();

  List<TimeSlot> _timeSlots = [];
  final List<TeachingAssignment> _assignments = [];
  final List<TimetableConstraint> _constraints = [];
  final Map<String, Map<String, List<String>>> _generatedTimetable = {};
  final Map<String, Map<String, List<String>>> _publishedTimetable = {};

  ScheduleConfigModel? _scheduleConfig;
  List<RoomModel> _roomModels = [];

  bool isTimetableSaved = false;
  bool _isGenerating = false;
  bool _isLoading = false;
  String? _generationError;
  List<String> _conflictingConstraints = [];
  // Working days sent to the backend solver (matches schedule config day_names)
  List<String> _workingDays = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];

  // Getters
  List<TimeSlot> get timeSlots => _timeSlots;
  List<TeachingAssignment> get assignments => _assignments;
  List<TimetableConstraint> get constraints => _constraints;
  Map<String, Map<String, List<String>>> get generatedTimetable => _generatedTimetable;
  Map<String, Map<String, List<String>>> get publishedTimetable => _publishedTimetable;
  ScheduleConfigModel? get scheduleConfig => _scheduleConfig;
  List<RoomModel> get roomModels => _roomModels;
  List<Room> get rooms => _roomModels.map((rm) => Room(name: rm.name, type: rm.type, capacity: rm.capacity)).toList();

  bool get isGenerating => _isGenerating;
  bool get isLoading => _isLoading;
  String? get generationError => _generationError;
  List<String> get conflictingConstraints => _conflictingConstraints;
  List<String> get workingDays => _workingDays;

  List<String> get facultyNames => _assignments.map((a) => a.facultyName).toSet().toList()..sort();
  List<String> get subjectNames => _assignments.map((a) => a.subjectName).toSet().toList()..sort();
  List<String> get classesAndBatches => _assignments.map((a) => a.className).where((c) => c.isNotEmpty).toSet().toList()..sort();
  List<String> get divisions => classesAndBatches;
  List<String> get days {
    if (_scheduleConfig != null && _scheduleConfig!.dayNames.isNotEmpty) {
      return sortWeekdays(_scheduleConfig!.dayNames);
    }
    return const ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
  }

  String getHomeClassroomForDivision(String divisionName) {
    if (divisionName.isEmpty) return 'Room 101';
    final classrooms = _roomModels.where((r) => r.type.toLowerCase() != 'lab').toList();
    if (classrooms.isNotEmpty) {
      final idx = divisionName.hashCode.abs() % classrooms.length;
      return classrooms[idx].name;
    }
    return 'Room 101';
  }

  // Initialization & Data Loading
  Future<void> initializeData() async {
    _isLoading = true;
    notifyListeners();
    try {
      _scheduleConfig = await _repository.fetchScheduleConfig();
      _roomModels = await _repository.fetchRooms();
      _generateTimeSlotsFromConfig();
      // ✅ CRITICAL FIX: Load teaching assignments so Step 4 workbench can show subjects
      if (_assignments.isEmpty) {
        await _fetchAssignmentsFromBackend();
      }
      await fetchSavedConstraints();
      await fetchPublishedTimetable();
    } catch (e) {
      debugPrint('Error initializing timetable provider: $e');
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// Fetches all teaching assignments from the backend workload sheet
  /// and populates _assignments so the Step 4 workbench can display subjects.
  Future<void> _fetchAssignmentsFromBackend() async {
    try {
      final rawList = await _repository.fetchAssignments();
      final loaded = <TeachingAssignment>[];
      for (final raw in rawList) {
        if (raw is! Map) continue;
        final m = Map<String, dynamic>.from(raw);
        final faculty = (m['faculty_name'] ?? m['facultyName'] ?? 'Faculty').toString().trim();
        final subject = (m['subject_name'] ?? m['subjectName'] ?? '').toString().trim();
        final code = (m['subject_code'] ?? m['subjectCode'] ?? '').toString().trim();
        final rawClass = (m['class_name'] ?? m['className'] ?? m['division_name'] ?? '').toString().trim();
        final className = rawClass.isEmpty ? 'All' : rawClass;
        final batch = (m['batch'] ?? '-').toString().trim();
        final type = (m['type'] ?? 'Theory').toString().trim();
        final hours = int.tryParse((m['weekly_hours'] ?? m['weeklyHours'] ?? 3).toString()) ?? 3;
        var jointId = (m['joint_group_id'] ?? '').toString().trim();
        final parallelLab = jointId == 'PARALLEL_BATCHES';
        if (parallelLab) jointId = '';
        final blockMatch = RegExp(r'^\s*block\s*(\d+)\s*$', caseSensitive: false).firstMatch(batch);
        final rawCat = (m['category'] ?? '').toString().trim().toLowerCase();

        if (subject.isEmpty) continue;

        loaded.add(TeachingAssignment(
          facultyName: faculty.isEmpty ? 'Faculty' : faculty,
          subjectName: subject,
          subjectCode: code.isEmpty ? subject.toUpperCase() : code,
          className: className,
          batch: batch.isEmpty ? '-' : batch,
          weeklyHours: hours,
          type: type,
          jointGroupId: jointId,
          blockSize: blockMatch != null ? (int.tryParse(blockMatch.group(1)!) ?? 1) : 1,
          parallelBatches: parallelLab,
        ));

        // Auto-classify based on category payload or subject name keywords
        final lo = subject.toLowerCase();
        if (rawCat == 'institutional' || lo.contains('(oe)') || lo.contains('open elective') ||
            lo.contains('institute') || lo.contains('honours') || lo.contains('minors') ||
            lo.startsWith('oe:') || lo.startsWith('oe-') || lo.startsWith('oe ')) {
          _institutionalSubjectNames.add(subject);
        } else if (rawCat == 'departmental' || lo.contains('(mdm)') || lo.contains('mdm') ||
            lo.contains('(pe)') || lo.contains('pe-') || lo.startsWith('pe ') || lo.startsWith('pe:') ||
            lo.contains('dept elective') || lo.contains('program elective') || lo.contains('professional elective')) {
          _departmentalSubjectNames.add(subject);
        }
      }
      if (loaded.isNotEmpty) {
        _assignments.clear();
        final seenRows = <String>{};
        for (final a in loaded) {
          // identical rows (same teacher, subject, class, type, batch, hours) are one workload line
          final k = '${a.facultyName}|${a.subjectName}|${a.className}|${a.type}|${a.batch}|${a.weeklyHours}'.toLowerCase();
          if (seenRows.add(k)) _assignments.add(a);
        }
        debugPrint('Loaded ${loaded.length} assignments from backend for workbench.');
      }
    } catch (e) {
      debugPrint('fetchAssignmentsFromBackend error: $e');
    }
  }

  void setWorkingDays(List<String> days) { _workingDays = List<String>.from(days); notifyListeners(); }

  void setTimeSlots(List<TimeSlot> slots) {
    _timeSlots = List.from(slots);
    notifyListeners();
  }

    void addManualSlot(TimeSlot slot) {
    _timeSlots.add(slot);
    _recomputeTimeSlots();
  }

  void removeSlotAt(int index) {
    if (index < 0 || index >= _timeSlots.length) return;
    _timeSlots.removeAt(index);
    _recomputeTimeSlots();
  }

  void removeManualSlot(int lectureNumber) {
    _timeSlots.removeWhere((s) => s.lectureNumber == lectureNumber);
    _recomputeTimeSlots();
  }

  void _recomputeTimeSlots() {
    // Sort slots chronologically based on start time
    _timeSlots.sort((a, b) {
      int aMins = _parseTimeToMins(a.startTime);
      int bMins = _parseTimeToMins(b.startTime);
      return aMins.compareTo(bMins);
    });
    
    // Re-number the lecture slots (ignoring breaks)
    int lecNum = 1;
    final newList = <TimeSlot>[];
    for (var s in _timeSlots) {
      if (s.isBreak) {
        newList.add(TimeSlot(
          lectureNumber: 0,
          startTime: s.startTime,
          endTime: s.endTime,
          isBreak: true,
          label: s.label,
        ));
      } else {
        newList.add(TimeSlot(
          lectureNumber: lecNum,
          startTime: s.startTime,
          endTime: s.endTime,
          isBreak: false,
        ));
        lecNum++;
      }
    }
    _timeSlots = newList;
    notifyListeners();
  }

  // Helper to parse "09:00 AM" to minutes for sorting
  int _parseTimeToMins(String timeStr) {
    try {
      final parts = timeStr.split(' ');
      final timeParts = parts[0].split(':');
      int h = int.parse(timeParts[0]);
      int m = int.parse(timeParts[1]);
      if (parts[1] == 'PM' && h != 12) h += 12;
      return h * 60 + m;
    } catch (_) {
      return 0;
    }
  }

  void setAssignments(List<TeachingAssignment> assignments) {
    _assignments.clear();
    _assignments.addAll(assignments);
    notifyListeners();
  }

  TeachingAssignment _asManual(TeachingAssignment a) => TeachingAssignment(
        facultyName: a.facultyName,
        subjectName: a.subjectName,
        subjectCode: a.subjectCode,
        className: a.className,
        batch: a.batch,
        weeklyHours: a.weeklyHours,
        type: a.type,
        jointGroupId: a.jointGroupId,
        isManual: true,
        blockSize: a.blockSize,
        parallelBatches: a.parallelBatches,
      );

  /// Drops everything that was added by hand (called on refresh / new workload).
  void clearManualAssignments() {
    _assignments.removeWhere((a) => a.isManual);
    notifyListeners();
  }

  void addAssignment(TeachingAssignment assignment) {
    _assignments.add(_asManual(assignment));
    notifyListeners();
  }

  void addConstraint(TimetableConstraint constraint) {
    _constraints.add(constraint);
    notifyListeners();
  }

  void removeConstraint(String id) {
    _constraints.removeWhere((c) => c.id == id);
    notifyListeners();
  }

  // Schedule Config
  Future<bool> saveScheduleConfig(ScheduleConfigModel config) async {
    _scheduleConfig = config;
    _generateTimeSlotsFromConfig();
    notifyListeners();
    return await _repository.updateScheduleConfig(config);
  }

  void _generateTimeSlotsFromConfig() {
    if (_scheduleConfig == null) return;
    // Single source of truth: includes Break 1, Lunch and all user-added breaks.
    _timeSlots = _scheduleConfig!.buildTimeSlots();
  }

  String _formatMins(int totalMins) {
    int h = (totalMins ~/ 60) % 24;
    int m = totalMins % 60;
    String period = h >= 12 ? 'PM' : 'AM';
    int h12 = h % 12 == 0 ? 12 : h % 12;
    return '${h12.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')} $period';
  }

  // Rooms
  Future<void> loadRooms() async {
    try {
      final fetched = await _repository.fetchRooms();
      if (fetched.isNotEmpty) {
        final Map<String, RoomModel> merged = {};
        for (final r in _roomModels) {
          merged[r.name.toLowerCase().trim()] = r;
        }
        for (final r in fetched) {
          merged[r.name.toLowerCase().trim()] = r;
        }
        _roomModels = merged.values.toList();
        notifyListeners();
      }
    } catch (e) {
      debugPrint('loadRooms note: $e');
    }
  }

  Future<bool> addRoom(Room room, {String? building, String? department, String? equipment, bool isActive = true}) async {
    final localId = 'room_${DateTime.now().millisecondsSinceEpoch}';
    final model = RoomModel(
      id: localId,
      name: room.name.trim(),
      type: room.type,
      capacity: room.capacity > 0 ? room.capacity : 60,
      building: building,
      department: department,
      equipment: equipment,
      isActive: isActive,
    );
    final existingIdx = _roomModels.indexWhere((r) => r.name.toLowerCase().trim() == model.name.toLowerCase().trim());
    if (existingIdx != -1) {
      _roomModels[existingIdx] = model;
    } else {
      _roomModels.add(model);
    }
    notifyListeners();

    try {
      final saved = await _repository.saveRoom(model);
      if (saved != null) {
        final idx = _roomModels.indexWhere((r) => r.name.toLowerCase().trim() == saved.name.toLowerCase().trim() || r.id == localId);
        if (idx != -1) {
          _roomModels[idx] = saved;
        }
        notifyListeners();
      }
    } catch (e) {
      debugPrint('addRoom sync note: $e');
    }
    return true;
  }

  Future<void> bulkAddRooms(List<RoomModel> newRooms) async {
    final Map<String, RoomModel> map = {};
    for (final r in _roomModels) {
      map[r.name.toLowerCase().trim()] = r;
    }
    for (final r in newRooms) {
      map[r.name.toLowerCase().trim()] = r;
    }
    _roomModels = map.values.toList();
    notifyListeners();

    for (final r in newRooms) {
      try {
        _repository.saveRoom(r).catchError((_) => null);
      } catch (_) {}
    }
  }

  Future<bool> updateRoom(String id, Room room, {String? building, String? department, String? equipment, bool isActive = true}) async {
    final model = RoomModel(
      id: id,
      name: room.name.trim(),
      type: room.type,
      capacity: room.capacity > 0 ? room.capacity : 60,
      building: building,
      department: department,
      equipment: equipment,
      isActive: isActive,
    );
    final idx = _roomModels.indexWhere((r) => r.id == id || r.name.toLowerCase().trim() == model.name.toLowerCase().trim());
    if (idx != -1) {
      _roomModels[idx] = model;
    } else {
      _roomModels.add(model);
    }
    notifyListeners();

    try {
      final updated = await _repository.updateRoom(id, model);
      if (updated != null) {
        final uIdx = _roomModels.indexWhere((r) => r.id == id);
        if (uIdx != -1) _roomModels[uIdx] = updated;
        notifyListeners();
      }
    } catch (_) {}
    return true;
  }

  Future<bool> removeRoom(String name) async {
    final idx = _roomModels.indexWhere((r) => r.name == name);
    if (idx != -1) {
      final id = _roomModels[idx].id;
      _roomModels.removeAt(idx);
      notifyListeners();
      if (id != null) {
        try {
          return await _repository.deleteRoom(id);
        } catch (_) {}
      }
    }
    return true;
  }

  Future<void> clearAllRooms() async {
    _roomModels.clear();
    notifyListeners();
    try {
      await _repository.clearAllRooms();
    } catch (_) {}
  }

    // ✅ Dynamic Division & Batch Structure Configuration
  Map<String, List<Map<String, dynamic>>> _divisionStructure = {
    'SY': [
      {'division': 'A', 'batches': 2, 'aliases': ['A1, A2', 'A3, A4']},
      {'division': 'B', 'batches': 2, 'aliases': ['B1, B2', 'B3, B4']},
    ],
    'TY': [
      {'division': 'A', 'batches': 2, 'aliases': ['A1, A2', 'A3, A4']},
      {'division': 'B', 'batches': 2, 'aliases': ['B1, B2', 'B3, B4']},
    ],
  };
  Map<String, List<Map<String, dynamic>>> get divisionStructure => _divisionStructure;

  void addDivision(String year, String divisionName) {
    if (!_divisionStructure.containsKey(year)) {
      _divisionStructure[year] = [];
    }
    if (_divisionStructure[year]!.every((d) => d['division'] != divisionName)) {
      _divisionStructure[year]!.add({
        'division': divisionName,
        'batches': 1,
        'aliases': ['All']
      });
      notifyListeners();
    }
  }

  void removeDivision(String year, String divisionName) {
    _divisionStructure[year]?.removeWhere((d) => d['division'] == divisionName);
    if (_divisionStructure[year]?.isEmpty ?? false) {
      _divisionStructure.remove(year);
    }
    notifyListeners();
  }

  void updateDivisionBatches(String year, String division, int batches) {
    final divList = _divisionStructure[year];
    if (divList != null) {
      final idx = divList.indexWhere((d) => d['division'] == division);
      if (idx != -1) {
        _divisionStructure[year]![idx]['batches'] = batches;
        List<dynamic> currentAliases = _divisionStructure[year]![idx]['aliases'];
        if (currentAliases.length < batches) {
          for (int i = currentAliases.length; i < batches; i++) {
            currentAliases.add('Batch ${i + 1}');
          }
        } else if (currentAliases.length > batches) {
          currentAliases.removeRange(batches, currentAliases.length);
        }
        notifyListeners();
      }
    }
  }

  void updateBatchAlias(String year, String division, int batchIndex, String alias) {
    final divList = _divisionStructure[year];
    if (divList != null) {
      final idx = divList.indexWhere((d) => d['division'] == division);
      if (idx != -1) {
        List<dynamic> aliases = _divisionStructure[year]![idx]['aliases'];
        if (batchIndex < aliases.length) {
          aliases[batchIndex] = alias;
          notifyListeners();
        }
      }
    }
  }

  String getBatchAlias(String className, String batchName) {
    if (batchName.isEmpty || batchName == 'All' || batchName == '-') return '';
    try {
      var parts = className.split('-');
      if (parts.length >= 3) {
        String year = parts[0]; 
        String div = parts[2];  
        var divInfo = _divisionStructure[year]?.firstWhere((d) => d['division'] == div);
        if (divInfo != null) {
          int idx = int.tryParse(batchName.replaceAll(RegExp(r'[^0-9]'), '')) ?? 1;
          idx--; 
          var aliases = divInfo['aliases'] as List<dynamic>;
          if (idx >= 0 && idx < aliases.length) {
            return aliases[idx];
          }
        }
      }
    } catch (_) {}
    return batchName; 
  }
  // Natural Language Rule Parsing
  bool _stringMatches(String a, String b) {
    if (a.isEmpty || b.isEmpty) return false;
    final t1 = a.toLowerCase().trim();
    final t2 = b.toLowerCase().trim();
    if (t1 == t2) return true;
    final abbrRe = RegExp(r'\(([^)]+)\)');
    for (final m in [abbrRe.firstMatch(t1), abbrRe.firstMatch(t2)]) {
      if (m == null) continue;
      final inner = m.group(1)!.toLowerCase().trim();
      if (inner.length >= 2 && (t1 == inner || t2 == inner || RegExp('\\b$inner\\b').hasMatch(t1) || RegExp('\\b$inner\\b').hasMatch(t2))) {
        return true;
      }
    }
    const stopWords = {
      'the', 'and', 'for', 'all', 'should', 'keep', 'lectures', 'lecture',
      'slot', 'slots', 'between', 'rule', 'have', 'on', 'in', 'at', 'to', 'of',
      'with', 'if', 'is', 'present', 'free', 'replace', 'fill', 'as',
      'set', 'from', 'first', 'last', 'only', 'not', 'no', 'avoid'
    };
    final w1 = t1.split(RegExp(r'[\s\-_,.]')).map((w) => w.trim()).where((w) => w.length >= 3 && !stopWords.contains(w)).toSet();
    final w2 = t2.split(RegExp(r'[\s\-_,.]')).map((w) => w.trim()).where((w) => w.length >= 3 && !stopWords.contains(w)).toSet();
    for (final wa in w1) {
      if (w2.contains(wa)) return true;
    }
    return false;
  }

  String _detectNlpIntent(String text) {
    final t = text.toLowerCase();
    if (t.contains('replace') || t.contains('fill')) return 'fill';
    if (t.contains('between') || t.contains('only in') || t.contains('only at')) return 'whitelist';
    if (t.contains('not ') || t.contains("don't") || t.contains('unavailable') || t.contains('avoid') || t.contains('no lecture') || t.contains("shouldn't") || t.contains('no theory after lunch') || t.contains('off') || t.contains('leave')) return 'blacklist';
    if (t.contains('1st') || t.contains('first') || t.contains('last') || t.contains('keep') || t.contains('fix') || t.contains('assign') || t.contains('schedule') || t.contains('always') || t.contains('set')) return 'fixed';
    return 'fixed';
  }

  TimetableConstraint? parseNaturalLanguageRule(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return null;

    final lower = trimmed.toLowerCase();
    final intent = _detectNlpIntent(trimmed);

    final foundFaculties = intent == 'fill'
        ? <String>[]
        : facultyNames.where((f) => f.isNotEmpty && (lower.contains(f.toLowerCase()) || _stringMatches(f, trimmed))).toList();
    final foundSubjects = intent == 'fill'
        ? <String>[]
        : subjectNames.where((s) => s.isNotEmpty && (lower.contains(s.toLowerCase()) || _stringMatches(s, trimmed))).toList();
    final foundClasses = intent == 'fill'
        ? <String>[]
        : classesAndBatches.where((c) {
            if (c.isEmpty) return false;
            final cNorm = c.toLowerCase().replaceAll(RegExp(r'[-_]'), ' ');
            return lower.contains(cNorm) || _stringMatches(c, trimmed);
          }).toSet().toList();

    const dayNames = ['monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday'];
    final foundDays = dayNames.where((d) => lower.contains(d)).map((d) => '${d[0].toUpperCase()}${d.substring(1)}').toList();

    final foundSlots = <int>[];
    final rangeRe = RegExp(r'(?:lecture|slot|period)?\s*([1-8])\s*(?:to|-|and)\s*([1-8])');
    final rm = rangeRe.firstMatch(lower);
    if (rm != null) {
      final start = int.parse(rm.group(1)!);
      final end = int.parse(rm.group(2)!);
      if (start <= end) { for (int s = start; s <= end; s++) { foundSlots.add(s); } }
    }
    if (foundSlots.isEmpty) {
      const ords = {'1st': 1, 'first': 1, '2nd': 2, 'second': 2, '3rd': 3, 'third': 3, '4th': 4, 'fourth': 4, '5th': 5, 'fifth': 5, '6th': 6, 'sixth': 6, '7th': 7, 'seventh': 7, '8th': 8, 'eighth': 8};
      for (final e in ords.entries) {
        if (lower.contains(e.key) || lower.contains('slot ${e.value}') || lower.contains('period ${e.value}') || lower.contains('lecture ${e.value}')) {
          foundSlots.add(e.value);
        }
      }
      if (lower.contains('last')) {
        final last = _timeSlots.where((s) => !s.isBreak).length;
        if (last > 0) foundSlots.add(last);
      }
    }

    // Strict check: if no entities were matched at all, treat as unrecognized
    if (foundFaculties.isEmpty && foundSubjects.isEmpty && foundClasses.isEmpty && foundDays.isEmpty && foundSlots.isEmpty) {
      return null;
    }

    return TimetableConstraint(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      category: 'NLP|$intent|$trimmed',
      facultyNames: foundFaculties,
      subjectNames: foundSubjects,
      classNames: foundClasses,
      days: foundDays,
      slotNumbers: foundSlots.toSet().toList()..sort(),
    );
  }

  bool addNaturalLanguageConstraint(String text) {
    final constraint = parseNaturalLanguageRule(text);
    if (constraint == null) return false;
    _constraints.add(constraint);
    notifyListeners();
    return true;
  }

  /// Fetches saved active constraints from backend database and merges into _constraints
  Future<void> fetchSavedConstraints() async {
    try {
      final res = await ApiClient.get('/timetable/constraints');
      if (res.statusCode == 200) {
        final list = jsonDecode(res.body) as List<dynamic>;
        _constraints.removeWhere((c) => c.id.startsWith('db_lock_'));
        for (final item in list) {
          final cType = item['constraint_type']?.toString().toLowerCase() ?? '';
          final rType = item['rule_type']?.toString().toLowerCase() ?? '';
          final desc = item['description']?.toString() ?? '';
          final isActive = item['is_active'] != false;
          if (!isActive) continue;
          if (cType.contains('fixed') || rType.contains('fixed') || desc.toLowerCase().contains('lock')) {
            final p = item['payload'] is Map ? item['payload'] as Map<String, dynamic> : <String, dynamic>{};
            String cls = p['class_name']?.toString() ?? p['className']?.toString() ?? item['class_name']?.toString() ?? '';
            String day = p['day_name']?.toString() ?? p['day']?.toString() ?? item['day_name']?.toString() ?? '';
            var slotRaw = p['slot_number'] ?? p['slot'] ?? item['slot_number'];
            String subj = p['subject_name']?.toString() ?? p['subject']?.toString() ?? item['subject_name']?.toString() ?? '';
            String fac = p['faculty_name']?.toString() ?? p['faculty']?.toString() ?? item['faculty_name']?.toString() ?? '';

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
              final alreadyExists = _constraints.any((c) =>
                  c.classNames.contains(cls) &&
                  c.days.contains(day) &&
                  c.slotNumbers.contains(slot));
              if (!alreadyExists) {
                _constraints.add(
                  TimetableConstraint(
                    id: 'db_lock_${item['id'] ?? key}',
                    category: 'Fixed Slot | Locked ($subj)',
                    facultyNames: fac.isNotEmpty ? [fac] : [],
                    subjectNames: [subj],
                    classNames: [cls],
                    days: [day],
                    slotNumbers: [slot],
                  ),
                );
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('fetchSavedConstraints error: $e');
    }
  }

  // Generation
  Future<void> generateTimetable() async {
    _generatedTimetable.clear();
    _generationError = null;
    _conflictingConstraints = [];
    isTimetableSaved = false;
    _isGenerating = true;
    notifyListeners();

    try {
      // Filter to the selected department when one is chosen (never mix AIML / ETC / DS data)
      final activeDept = _selectedDepartment;
      final scopedAssignments = (activeDept == 'ALL')
          ? _assignments
          : _assignments.where((a) => getDepartment(a.className) == activeDept).toList();
      final effectiveAssignments = scopedAssignments.isNotEmpty ? scopedAssignments : _assignments;
      final scopedClasses = effectiveAssignments.map((a) => _normClass(a.className)).toSet();

      // locks are exactly what is in _constraints now (never re-read from the database here),
      // scoped to the active department's classes when filtering by department.
      final assignmentsPayload = effectiveAssignments.map((a) => {
        'facultyName': a.facultyName,
        'subjectName': a.subjectName,
        'subjectCode': a.subjectCode,
        'className': a.className,
        'type': a.type,
        'batch': a.batch,
        'weeklyHours': a.weeklyHours,
        'joint_group_id': a.jointGroupId,
        'block_size': a.blockSize,
        'parallelBatches': a.parallelBatches,
      }).toList();

      final timeSlotsPayload = _timeSlots.map((s) => {
        'slot_number': s.lectureNumber,
        'slotNumber': s.lectureNumber,
        'lectureNumber': s.lectureNumber,
        'startTime': s.startTime,
        'start_time': s.startTime,
        'endTime': s.endTime,
        'end_time': s.endTime,
        'isBreak': s.isBreak,
        'is_break': s.isBreak,
        'label': s.label,
      }).toList();

      final scopedConstraints = (activeDept == 'ALL')
          ? _constraints
          : _constraints.where((c) {
              if (c.classNames.isEmpty) return true;
              return c.classNames.any((cn) => scopedClasses.contains(_normClass(cn)));
            }).toList();

      final constraintsPayload = scopedConstraints.map((c) => {
        'id': c.id,
        'category': c.category,
        'intent': _resolveIntent(c),
        'facultyNames': c.facultyNames,
        'subjectNames': c.subjectNames,
        'classNames': activeDept == 'ALL'
            ? c.classNames
            : c.classNames.where((cn) => scopedClasses.contains(_normClass(cn))).toList(),
        'days': c.days,
        'slotNumbers': c.slotNumbers,
      }).toList();

      // Distinct divisions (e.g. TY-AIML-A vs TY-AIML-B) have independent timetables.
      // Do not auto-combine them into shared slots.
      final List<List<String>> combinedGroups = [];

      final chosenDays = (_scheduleConfig?.dayNames != null && _scheduleConfig!.dayNames.isNotEmpty)
          ? sortWeekdays(_scheduleConfig!.dayNames)
          : ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];

      final payload = <String, dynamic>{
        'assignments': assignmentsPayload,
        'time_slots': timeSlotsPayload,
        'constraints': constraintsPayload,
        'combined_groups': combinedGroups,
        'working_days': chosenDays,
        'schedule_config': _scheduleConfig?.toJson(),
        'lecture_duration_minutes': _scheduleConfig?.lectureDurationMinutes ?? 60,
        'lab_duration_minutes': _scheduleConfig?.labDurationMinutes ?? 120,
        'time_limit_seconds': 80,
        // ✅ SEND THE DIVISION STRUCTURE TO THE BACKEND
        'division_structure': _divisionStructure, 
      };

      final response = await ApiClient.postJson(
        '/timetable/generate',
        payload,
        timeout: const Duration(seconds: 170),
      );
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      final status = body['status'] as String? ?? 'UNKNOWN';

      if (status == 'OPTIMAL' || status == 'FEASIBLE') {
        final raw = body['timetable'] as Map<String, dynamic>? ?? {};
        for (final entry in raw.entries) {
          final className = entry.key;
          final slots = entry.value as Map<String, dynamic>;
          final grid = <String, List<String>>{};
          for (final slot in slots.entries) {
            final cellList = slot.value as List<dynamic>;
            grid[slot.key] = cellList.map((e) => e.toString()).toList();
          }
          _generatedTimetable[className] = grid;
        }
        _publishedTimetable.clear();
        _publishedTimetable.addAll(_generatedTimetable);
        isTimetableSaved = true;
        _generationError = null;
        _conflictingConstraints = [];
      } else {
        // ── 4b. INFEASIBLE / UNKNOWN ──────────────────────────────────────
        _generatedTimetable.clear(); // #6: prevent stale data showing after failure
        final conflicts = body['conflictingConstraints'];
        if (conflicts is List) {
          _conflictingConstraints = conflicts.map((e) => e.toString()).toList();
        }
        final msg = body['message'] as String?;
        _generationError = msg?.isNotEmpty == true
            ? msg!
            : 'The solver could not find a valid timetable ($status) with the current constraints.';
      }
    } catch (e) {
      _generationError = 'Network or server error: $e';
    } finally {
      _isGenerating = false;
      notifyListeners();
    }
  }

   String _resolveIntent(TimetableConstraint con) {
    final cat = con.category.toLowerCase();
    
    // Explicit keywords matching - ALWAYS prioritize lock / fixed anchors
    if (cat.contains('lock') || cat.contains('fixed') || cat.contains('force')) return 'fixed';
    if (cat.contains('parallel') || cat.contains('combined') || cat.contains('joint session') || cat.contains('elective')) return 'parallel';
    if (cat.contains('replacement') || cat.contains('substitute free') || cat.contains('fill')) return 'fill';
    if (cat.contains('holiday') || cat.contains('closed')) return 'holiday';
    if (cat.contains('unavailable') || cat.contains('block') || cat.contains('avoid') || cat.contains('not ')) return 'blacklist';
    if (cat.contains('preferred') || cat.contains('only') || cat.contains('whitelist')) return 'preferred';
    if (cat.contains('avoid first period')) return 'avoid_first_period';
    if (cat.contains('avoid last period')) return 'avoid_last_period';
    if (cat.contains('workload balance')) return 'workload_balance';
    if (cat.contains('no theory after lunch')) return 'no_theory_after_lunch';

    // Check if category has '|' separated parts with an explicit intent code
    final parts = con.category.split('|');
    if (parts.length >= 2) {
      final lastPart = parts.last.trim().toLowerCase();
      if (['fixed', 'blacklist', 'whitelist', 'fill', 'holiday', 'parallel', 'joint',
           'preferred', 'avoid_first_period', 'avoid_last_period',
           'no_theory_after_lunch', 'workload_balance'].contains(lastPart)) {
        return lastPart;
      }
      final firstPart = parts.first.trim().toLowerCase();
      if (['fixed', 'blacklist', 'whitelist', 'fill', 'holiday', 'parallel', 'joint'].contains(firstPart)) {
        return firstPart;
      }
    }
    // Structured categories
    if (cat.contains('fixed session') || cat.contains('lab continuity') || cat.contains('fixed institutional')) return 'fixed';
    if (cat.contains('parallel') || cat.contains('elective')) return 'parallel';
    if (cat.contains('combined') || cat.contains('joint session') || cat.contains('joint')) return 'joint';
    if (cat.contains('replacement') || cat.contains('substitute free')) return 'fill';
    
    // Soft preferences
    if (cat.contains('preferred day') || cat.contains('preferred slot')) return 'preferred';
    if (cat.contains('avoid first period')) return 'avoid_first_period';
    if (cat.contains('avoid last period')) return 'avoid_last_period';
    if (cat.contains('workload balance')) return 'workload_balance';
    if (cat.contains('no theory after lunch')) return 'no_theory_after_lunch';

    // Handle NLP rules
    if (cat.startsWith('nlp|')) {
      final nlpParts = con.category.split('|');
      if (nlpParts.length >= 2) return nlpParts[1].toLowerCase();
    }
    
    return 'blacklist';
  }

  // Dynamic Subject Categorization (Institutional / Departmental / Class-Level)
  final Set<String> _institutionalSubjectNames = {};
  final Set<String> _departmentalSubjectNames = {};

  Set<String> get institutionalSubjectNames => _institutionalSubjectNames;
  Set<String> get departmentalSubjectNames => _departmentalSubjectNames;

  void setSubjectCategory(String subjectName, String category) {
    final clean = subjectName.trim();
    if (category == 'institutional') {
      _institutionalSubjectNames.add(clean);
      _departmentalSubjectNames.remove(clean);
    } else if (category == 'departmental') {
      _departmentalSubjectNames.add(clean);
      _institutionalSubjectNames.remove(clean);
    } else {
      _institutionalSubjectNames.remove(clean);
      _departmentalSubjectNames.remove(clean);
    }
    notifyListeners();
  }

  String getSubjectCategory(String subjectName) {
    final s = subjectName.trim();
    final lo = s.toLowerCase();
    if (_institutionalSubjectNames.contains(s) || lo.contains('(oe)') || lo.contains('open elective') || lo.contains('institute') || lo.contains('honours') || lo.contains('minors')) {
      return 'institutional';
    }
    if (_departmentalSubjectNames.contains(s) || lo.contains('(mdm)') || lo.contains('mdm') || lo.contains('dept elective') || lo.contains('program elective') || lo.contains('professional elective') || lo.contains('(pe)') || lo.contains('pe-') || lo.contains('pe ') || lo.contains('pe:') || lo.startsWith('pe')) {
      return 'departmental';
    }
    return 'class';
  }

  // Department filter for generation (prevents mixing AIML, ETC, DS, etc.)
  String _selectedDepartment = 'ALL';
  String get selectedDepartment => _selectedDepartment;

  String getDepartment(String className) {
    if (className.trim().isEmpty) return '';
    final tokens = className.trim().split(RegExp(r'[\s\-_/]+')).where((t) => t.isNotEmpty).map((t) => t.toUpperCase()).toList();
    const yearTokens = {
      'FY', 'FE', 'SY', 'SE', 'TY', 'TE', 'BE', 'BTECH', 'MTECH', 'ME',
      'FINAL', 'FIRST', 'SECOND', 'THIRD', 'FOURTH', 'YEAR', '1ST', '2ND', '3RD', '4TH',
      'DIV', 'DIVISION', 'SEC', 'SECTION',
    };
    for (final tok in tokens) {
      if (yearTokens.contains(tok)) continue;
      if (RegExp(r'^[1-4]$').hasMatch(tok)) continue;
      if (RegExp(r'^[A-Z]$').hasMatch(tok)) continue;
      if (RegExp(r'^\d+$').hasMatch(tok)) continue;
      if (RegExp(r'^[1-4][A-Z]$').hasMatch(tok)) continue;
      return tok;
    }
    return '';
  }

  List<String> get availableDepartments {
    final depts = _assignments
        .map((a) => getDepartment(a.className))
        .where((d) => d.isNotEmpty)
        .toSet()
        .toList()
      ..sort();
    return depts;
  }

  void setSelectedDepartment(String dept) {
    final next = dept.trim().isEmpty ? 'ALL' : dept.trim().toUpperCase();
    if (_selectedDepartment == next) return;
    _selectedDepartment = next;
    notifyListeners();
  }

  // Dynamic Year+Department Cohort Detection from class name (e.g. "TY AIML A" -> "TY-AIML")
  // Classes from different departments NEVER share a cohort, even in the same year.
  String getCohort(String className) {
    if (className.trim().isEmpty) return 'COHORT';
    final lower = className.trim().toLowerCase();
    String year;
    if (RegExp(r'\b(fy|fe|1st\s*year|first\s*year)\b').hasMatch(lower) || lower.startsWith('fy') || RegExp(r'^1[a-z\s\-_]').hasMatch(lower)) {
      year = 'FY';
    } else if (RegExp(r'\b(sy|se|2nd\s*year|second\s*year)\b').hasMatch(lower) || lower.startsWith('sy') || RegExp(r'^2[a-z\s\-_]').hasMatch(lower)) {
      year = 'SY';
    } else if (RegExp(r'\b(ty|te|3rd\s*year|third\s*year)\b').hasMatch(lower) || lower.startsWith('ty') || RegExp(r'^3[a-z\s\-_]').hasMatch(lower)) {
      year = 'TY';
    } else if (RegExp(r'\b(be|btech|final\s*year|4th\s*year|fourth\s*year|b\.?tech)\b').hasMatch(lower) || lower.startsWith('be') || lower.startsWith('btech') || lower.startsWith('final') || RegExp(r'^4[a-z\s\-_]').hasMatch(lower)) {
      year = 'FINAL';
    } else if (RegExp(r'\b(mtech|me|pg)\b').hasMatch(lower) || lower.startsWith('mtech')) {
      year = 'PG';
    } else {
      final parts = className.trim().split(RegExp(r'[\s\-_]+'));
      year = parts.isNotEmpty ? parts.first.toUpperCase() : 'COHORT';
    }
    final dept = getDepartment(className);
    if (dept.isNotEmpty && dept != year) {
      return '$year-$dept';
    }
    return year;
  }

  List<String> getCohortSiblingClasses(String className) {
    if (className.trim().isEmpty) return [];
    final targetCohort = getCohort(className);
    final siblings = divisions.where((c) => getCohort(c) == targetCohort).toList();
    return siblings.isNotEmpty ? siblings : [className];
  }

  String _normClass(String c) => c.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

  /// True when [key] ("Day_slot") of [className] is a locked slot. Locked slots can never be moved or swapped.
  bool isSlotLocked(String className, String key, {String? cellSubject}) {
    final i = key.lastIndexOf('_');
    if (i <= 0) return false;
    final day = key.substring(0, i);
    final slot = int.tryParse(key.substring(i + 1));
    if (slot == null) return false;
    final cn = _normClass(className);
    for (final c in _constraints) {
      final cat = c.category.toLowerCase();
      if (!(cat.contains('lock') || cat.contains('fixed'))) continue;
      if (!c.days.any((d) => d.toLowerCase() == day.toLowerCase())) continue;
      if (!c.slotNumbers.contains(slot)) continue;
      if (!c.classNames.any((x) => _normClass(x) == cn)) continue;
      // a lock only protects the slot while that subject is really in it (a stale lock over another course
      // or an empty slot must never block swapping)
      if (cellSubject == null) return true;
      final cell = _normClass(cellSubject);
      if (cell.isEmpty || cell == 'free' || cell == 'break') continue;
      if (c.subjectNames.isEmpty) return true;
      // parallel cells hold several subjects ("A | B"): compare part by part. A lab and its theory course
      // ("Deep Learning" / "Deep Learning Lab") are different subjects.
      final parts = cellSubject.split('|').map((p) => p.trim()).where((p) => p.isNotEmpty).toList();
      bool isLabName(String t) => RegExp(r'\b(lab|laboratory|practical|practicals)\b').hasMatch(t.toLowerCase());
      if (c.subjectNames.any((sn) {
        final n = _normClass(sn);
        if (n.isEmpty) return false;
        return parts.any((part) {
          final pn = _normClass(part);
          if (pn.isEmpty || isLabName(part) != isLabName(sn)) return false;
          return pn.contains(n) || n.contains(pn);
        });
      })) {
        return true;
      }
    }
    return false;
  }

  String _cellSubject(String className, String key) {
    final m = _generatedTimetable.containsKey(className) ? _generatedTimetable : _publishedTimetable;
    final cell = m[className]?[key];
    return (cell == null || cell.isEmpty) ? '' : cell[0];
  }

  /// Why a move/swap is not allowed (a locked slot is involved), or null when it is allowed.
  String? lockedMoveError(String className, String sourceKey, String targetKey) {
    if (isSlotLocked(className, sourceKey, cellSubject: _cellSubject(className, sourceKey))) {
      return 'Locked: the subject at ${sourceKey.replaceAll('_', ' Period ')} is locked for $className and cannot be moved. Unlock it in the lock screen first.';
    }
    if (isSlotLocked(className, targetKey, cellSubject: _cellSubject(className, targetKey))) {
      return 'Locked: ${targetKey.replaceAll('_', ' Period ')} is locked for $className, so nothing can be dropped there or swapped with it.';
    }
    return null;
  }

  // ---------------------------------------------------------------------------------------------
  // Edit / delete / save one workload row (Workbench "Edit Subject", "Fill All Empty Slots")
  // The row changes on screen AND in the database (hand-added temporary rows only on screen).
  // ---------------------------------------------------------------------------------------------
  int _indexOfAssignment(TeachingAssignment a) => _assignments.indexWhere((x) =>
      x.facultyName == a.facultyName &&
      x.subjectName == a.subjectName &&
      x.className == a.className &&
      x.type == a.type &&
      x.batch == a.batch &&
      x.weeklyHours == a.weeklyHours);

  /// Replaces exactly one row. Returns an error text, or null when saved.
  Future<String?> updateAssignment(TeachingAssignment original, TeachingAssignment updated) async {
    final i = _indexOfAssignment(original);
    if (i < 0) return 'That subject is no longer in the workload.';
    if (!original.isManual) {
      try {
        final res = await ApiClient.postJson('/timetable/workload/save',
            {'assignment': updated.toWorkloadJson(), 'original': original.toWorkloadJson()});
        if (res.statusCode >= 300) return 'Could not save to the database (HTTP ${res.statusCode}).';
      } catch (_) {
        return 'Could not reach the server, nothing was changed.';
      }
    }
    _assignments[i] = updated.copyWith(isManual: original.isManual);
    notifyListeners();
    return null;
  }

  /// Removes exactly one row (screen + database). Returns an error text, or null when removed.
  Future<String?> deleteAssignmentRow(TeachingAssignment a) async {
    final i = _indexOfAssignment(a);
    if (i < 0) return 'That subject is no longer in the workload.';
    if (!a.isManual) {
      try {
        final res = await ApiClient.postJson('/timetable/workload/delete', a.toWorkloadJson());
        if (res.statusCode >= 300) return 'Could not delete from the database (HTTP ${res.statusCode}).';
      } catch (_) {
        return 'Could not reach the server, nothing was changed.';
      }
    }
    _assignments.removeAt(i);
    notifyListeners();
    return null;
  }

  /// Adds a NEW permanent subject row (screen + database). Returns an error text, or null when saved.
  Future<String?> saveNewAssignment(TeachingAssignment a) async {
    try {
      final res = await ApiClient.postJson('/timetable/workload/save', {'assignment': a.toWorkloadJson()});
      if (res.statusCode >= 300) return 'Could not save to the database (HTTP ${res.statusCode}).';
    } catch (_) {
      return 'Could not reach the server, the subject was not saved.';
    }
    if (_indexOfAssignment(a) < 0) _assignments.add(a.copyWith(isManual: false));
    notifyListeners();
    return null;
  }

  /// Shows a timetable read from an uploaded PDF on the generated screen. After this it behaves exactly like a
  /// generated timetable (drag/swap, Fill Empty Slots, locks, PDF export, Publish).
  /// Returns the server answer: {ok, error, format, classes, warnings, unmatched, clashes, missing_classes, class_teachers}.
  Future<Map<String, dynamic>> importTimetablePdf(List<int> bytes, String fileName) async {
    final slots = _timeSlots.isNotEmpty ? _timeSlots : (_scheduleConfig?.buildTimeSlots() ?? <TimeSlot>[]);
    final dayList = (_scheduleConfig?.dayNames != null && _scheduleConfig!.dayNames.isNotEmpty)
        ? sortWeekdays(_scheduleConfig!.dayNames)
        : ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
    final classes = <String>{..._assignments.map((a) => a.className), ..._generatedTimetable.keys}
      ..removeWhere((c) => c.trim().isEmpty);
    final ctx = <String, dynamic>{
      'working_days': dayList,
      'time_slots': slots.map((s) => {
            'slot_number': s.lectureNumber,
            'start_time': s.startTime,
            'end_time': s.endTime,
            'is_break': s.isBreak,
            'label': s.label,
          }).toList(),
      'assignments': _assignments.map((a) => a.toWorkloadJson()).toList(),
      'rooms': _roomModels.where((r) => r.isActive).map((r) => {'name': r.name, 'type': r.type}).toList(),
      'classes': classes.toList(),
    };
    try {
      final res = await _repository.importTimetablePdf(bytes, fileName, ctx);
      if (res['ok'] != true) return res;
      final raw = (res['timetable'] as Map?) ?? const {};
      _generatedTimetable.clear();
      for (final entry in raw.entries) {
        final grid = <String, List<String>>{};
        for (final slot in (entry.value as Map).entries) {
          grid[slot.key.toString()] = (slot.value as List).map((e) => e.toString()).toList();
        }
        _generatedTimetable[entry.key.toString()] = grid;
      }
      _publishedTimetable.clear();
      _publishedTimetable.addAll(_generatedTimetable);
      isTimetableSaved = true;
      _generationError = null;
      _conflictingConstraints = [];
      notifyListeners();
      return res;
    } catch (e) {
      return {'ok': false, 'error': e is TimetableException ? e.toString() : 'Could not reach the server. Nothing was changed.'};
    }
  }

  /// Fill the empty periods of one class with the chosen subjects (checked and laid out by the server:
  /// alternate subjects, no teacher / room double booking, locked periods untouched).
  /// subjects: [{subject, faculty, lectures}]. Returns {error, notes, filled}.
  Future<Map<String, dynamic>> fillEmptySlots(String className, List<Map<String, dynamic>> subjects) async {
    final Map<String, Map<String, List<String>>> tm =
        _generatedTimetable.containsKey(className) ? _generatedTimetable : _publishedTimetable;
    if (!tm.containsKey(className)) return {'error': 'No timetable for $className.', 'notes': <String>[], 'filled': 0};
    final slots = _timeSlots.isNotEmpty ? _timeSlots : (_scheduleConfig?.buildTimeSlots() ?? <TimeSlot>[]);
    final dayList = (_scheduleConfig?.dayNames != null && _scheduleConfig!.dayNames.isNotEmpty)
        ? sortWeekdays(_scheduleConfig!.dayNames)
        : ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
    try {
      final res = await ApiClient.postJson('/timetable/fill-empty', {
        'timetable': tm,
        'class_name': className,
        'subjects': subjects,
        'working_days': dayList,
        'time_slots': slots.map((s) => {
              'slot_number': s.lectureNumber,
              'start_time': s.startTime,
              'end_time': s.endTime,
              'is_break': s.isBreak,
              'label': s.label,
            }).toList(),
        'locks': _constraints.where((c) {
          final cat = c.category.toLowerCase();
          return cat.contains('lock') || cat.contains('fixed');
        }).map((c) => {
              'subjectNames': c.subjectNames,
              'classNames': c.classNames,
              'days': c.days,
              'slotNumbers': c.slotNumbers,
            }).toList(),
        'rooms': _roomModels.where((r) => r.isActive).map((r) => {'name': r.name, 'type': r.type}).toList(),
      });
      if (res.statusCode != 200) return {'error': 'Server error ${res.statusCode}.', 'notes': <String>[], 'filled': 0};
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      if (body['ok'] != true) {
        return {'error': (body['error'] ?? 'Could not fill the empty periods.').toString(), 'notes': <String>[], 'filled': 0};
      }
      for (final ch in (body['changed'] as List? ?? const [])) {
        final m = ch as Map<String, dynamic>;
        final cls = m['class'].toString();
        final key = m['key'].toString();
        final cell = ((m['cell'] as List?) ?? const []).map((e) => e.toString()).toList();
        for (final target in [_generatedTimetable, _publishedTimetable]) {
          if (target.containsKey(cls)) target[cls]![key] = List<String>.from(cell);
        }
      }
      notifyListeners();
      return {
        'error': null,
        'notes': ((body['notes'] as List?) ?? const []).map((e) => e.toString()).toList(),
        'filled': body['filled'] ?? 0,
      };
    } catch (e) {
      return {'error': 'Could not reach the server. Nothing was changed.', 'notes': <String>[], 'filled': 0};
    }
  }

  /// Drag-and-drop with strict rules (checked by the server, see /timetable/move):
  /// the whole block moves (a 2-period lab or continuous lecture never splits), combined/parallel lectures move
  /// with their classes, the displaced lecture is swapped into the freed period, any other lecture that would
  /// double-book a teacher or room is relocated automatically, and locked slots are never touched.
  /// Returns {error: String?, conflicts: int, notes: List<String>}. On an error nothing has changed.
  Future<Map<String, dynamic>> smartMove(String className, String sourceKey, String targetKey) async {
    final Map<String, Map<String, List<String>>> tm =
        _generatedTimetable.containsKey(className) ? _generatedTimetable : _publishedTimetable;
    if (!tm.containsKey(className)) return {'error': null, 'conflicts': 0, 'notes': <String>[]};
    final local = lockedMoveError(className, sourceKey, targetKey);
    if (local != null) return {'error': local, 'conflicts': 0, 'notes': <String>[]};
    final slots = _timeSlots.isNotEmpty ? _timeSlots : (_scheduleConfig?.buildTimeSlots() ?? <TimeSlot>[]);
    final days = (_scheduleConfig?.dayNames != null && _scheduleConfig!.dayNames.isNotEmpty)
        ? sortWeekdays(_scheduleConfig!.dayNames)
        : ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
    try {
      final res = await _repository.smartMove({
        'timetable': tm,
        'class_name': className,
        'source_key': sourceKey,
        'target_key': targetKey,
        'working_days': days,
        'time_slots': slots.map((s) => {
              'slot_number': s.lectureNumber,
              'start_time': s.startTime,
              'end_time': s.endTime,
              'is_break': s.isBreak,
              'label': s.label,
            }).toList(),
        'locks': _constraints.where((c) {
          final cat = c.category.toLowerCase();
          return cat.contains('lock') || cat.contains('fixed');
        }).map((c) => {
              'subjectNames': c.subjectNames,
              'classNames': c.classNames,
              'days': c.days,
              'slotNumbers': c.slotNumbers,
            }).toList(),
        'rooms': _roomModels.where((r) => r.isActive).map((r) => {'name': r.name, 'type': r.type}).toList(),
      });
      if (res['ok'] != true) {
        return {'error': (res['error'] ?? 'This move is not possible.').toString(), 'conflicts': 0, 'notes': <String>[]};
      }
      final changed = (res['changed'] as List?) ?? const [];
      for (final ch in changed) {
        final m = ch as Map<String, dynamic>;
        final cls = m['class'].toString();
        final key = m['key'].toString();
        final cell = ((m['cell'] as List?) ?? const []).map((e) => e.toString()).toList();
        for (final target in [_generatedTimetable, _publishedTimetable]) {
          if (target.containsKey(cls)) target[cls]![key] = List<String>.from(cell);
        }
      }
      final notes = ((res['notes'] as List?) ?? const []).map((e) => e.toString()).toList();
      final others = notes.length > 1 ? notes.length - 1 : 0;
      notifyListeners();
      return {'error': null, 'conflicts': others, 'notes': notes};
    } catch (e) {
      return {'error': 'Could not verify the move (server not reachable). Nothing was changed.', 'conflicts': 0, 'notes': <String>[]};
    }
  }

  // Pre-publish & Post-publish Drag & Drop Swap/Move Support
  // Returns an error text (and changes nothing) when a locked slot is involved, otherwise null.
  String? moveOrSwapSlot(String className, String sourceKey, String targetKey) {
    final blocked = lockedMoveError(className, sourceKey, targetKey);
    if (blocked != null) return blocked;
    final Map<String, Map<String, List<String>>> targetMap =
        _generatedTimetable.containsKey(className) ? _generatedTimetable : _publishedTimetable;
    if (!targetMap.containsKey(className)) return null;

    final grid = targetMap[className]!;
    final sourceCell = grid[sourceKey] ?? ['Free', '', '', ''];
    final targetCell = grid[targetKey] ?? ['Free', '', '', ''];

    // Swap contents in memory
    grid[targetKey] = List<String>.from(sourceCell);
    grid[sourceKey] = (targetCell.isNotEmpty && targetCell[0] != 'Free' && targetCell[0] != 'Break')
        ? List<String>.from(targetCell)
        : ['Free', '', '', ''];

    _generatedTimetable[className] = grid;
    _publishedTimetable[className] = grid;
    notifyListeners();
    return null;
  }

  // Intelligent Local Conflict Resolver: Only resolves the affected conflicting class/room, leaves everything else frozen!
  Map<String, dynamic> resolveLocalConflicts({
    required String className,
    required String sourceKey,
    required String targetKey,
  }) {
    final Map<String, Map<String, List<String>>> targetMap =
        _generatedTimetable.containsKey(className) ? _generatedTimetable : _publishedTimetable;
    if (!targetMap.containsKey(className)) return {'resolved': false, 'conflicts': 0};

    final grid = targetMap[className]!;
    final targetCell = grid[targetKey];
    if (targetCell == null || targetCell.isEmpty || targetCell[0] == 'Free' || targetCell[0] == 'Break') {
      return {'resolved': true, 'conflicts': 0};
    }

    final faculty = targetCell.length > 1 ? targetCell[1].trim() : '';
    int conflictsFixed = 0;
    final List<String> resolutionNotes = [];

    if (faculty.isNotEmpty && faculty.toLowerCase() != 'unassigned faculty') {
      for (final otherClass in targetMap.keys) {
        if (otherClass == className) continue;
        final otherGrid = targetMap[otherClass]!;
        final otherCell = otherGrid[targetKey];

        if (otherCell != null && otherCell.isNotEmpty && otherCell[0] != 'Free' && otherCell[0] != 'Break') {
          final otherFac = otherCell.length > 1 ? otherCell[1].trim() : '';
          if (otherFac.isNotEmpty && otherFac.toLowerCase() == faculty.toLowerCase()) {
            if (isSlotLocked(otherClass, targetKey, cellSubject: _cellSubject(otherClass, targetKey)) || isSlotLocked(otherClass, sourceKey, cellSubject: _cellSubject(otherClass, sourceKey))) {
              resolutionNotes.add('FACULTY CONFLICT: $otherFac is also teaching "${otherCell[0]}" in $otherClass at $targetKey, which is a locked slot and was not moved. Change the faculty or the lock, then regenerate.');
              continue;
            }
            // Faculty clash at targetKey! Check if otherClass can take sourceKey (reciprocal swap)
            final otherSourceCell = otherGrid[sourceKey];
            if (otherSourceCell == null || otherSourceCell.isEmpty || otherSourceCell[0] == 'Free') {
              otherGrid[sourceKey] = List<String>.from(otherCell);
              otherGrid[targetKey] = ['Free', '', '', ''];
              conflictsFixed++;
              resolutionNotes.add('Shifted $otherFac in $otherClass from $targetKey to $sourceKey');
            } else {
              otherGrid[sourceKey] = List<String>.from(otherCell);
              otherGrid[targetKey] = List<String>.from(otherSourceCell);
              conflictsFixed++;
              resolutionNotes.add('Swapped $otherFac in $otherClass between $targetKey and $sourceKey');
            }
          }
        }
      }
    }

    _generatedTimetable[className] = grid;
    _publishedTimetable[className] = grid;
    notifyListeners();

    return {
      'resolved': true,
      'conflicts': conflictsFixed,
      'notes': resolutionNotes,
    };
  }

  // Quick Manual Assignment Creation
  void addManualAssignment(TeachingAssignment assignment) {
    _assignments.add(_asManual(assignment));
    notifyListeners();
  }

  /// Public method to force-refresh assignments from backend (called by Step 4 workbench)
  /// Start a NEW department: clears the published timetable, workload, locks, constraints, rooms/labs and
  /// divisions of the previous one - on screen, in the saved copy on this device AND in the database - so
  /// nothing of it can mix into the next generation. The schedule configuration (days, periods, breaks) is kept.
  /// Returns an error text, or null when everything was cleared.
  Future<String?> startNewDepartment({bool keepRooms = false}) async {
    try {
      final res = await ApiClient.postJson('/timetable/reset-workspace', {'keep_rooms': keepRooms});
      if (res.statusCode >= 300) return 'The server could not clear the previous department (HTTP ${res.statusCode}).';
    } catch (_) {
      return 'Could not reach the server, nothing was cleared.';
    }
    _assignments.clear();
    _constraints.clear();
    _generatedTimetable.clear();
    _publishedTimetable.clear();
    _conflictingConstraints = [];
    _generationError = null;
    isTimetableSaved = false;
    if (!keepRooms) _roomModels = [];
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('enosis_cached_published_timetable');
    } catch (_) {}
    notifyListeners();
    return null;
  }

  Future<void> refreshAssignments() async {
    await _fetchAssignmentsFromBackend();
    notifyListeners();
  }

  // Clear all lock constraints
  void clearLockConstraints() {
    _constraints.removeWhere((c) {
      final cat = c.category.toLowerCase();
      return cat.contains('lock') || cat.contains('fixed slot') || c.id.startsWith('lock_');
    });
    notifyListeners();
  }

  // Direct slot update/assign helper that keeps both published and generated tables synchronized
  void updateSlotLecture({
    required String className,
    required String day,
    required int slotNumber,
    required List<String> cellData,
  }) {
    final key = '${day}_$slotNumber';
    if (!_publishedTimetable.containsKey(className)) {
      _publishedTimetable[className] = {};
    }
    _publishedTimetable[className]![key] = List<String>.from(cellData);

    if (!_generatedTimetable.containsKey(className)) {
      _generatedTimetable[className] = {};
    }
    _generatedTimetable[className]![key] = List<String>.from(cellData);

    notifyListeners();
  }

  // Transactional Publish & Persistence with offline resilience and local caching
  Future<SaveTimetableResult> saveTimetableToBackendResult() async {
    // 1. Prioritize whichever table has entries and sync them
    final timetableSource = _publishedTimetable.isNotEmpty
        ? _publishedTimetable
        : _generatedTimetable;
    if (timetableSource.isEmpty) {
      debugPrint('[TimetableProvider] No timetable available to publish.');
      return const SaveTimetableResult(
        success: false,
        savedLocallyOnly: false,
        message: 'No timetable slots available to publish.',
      );
    }

    // Mirror to ensure both maps stay fully consistent
    for (final entry in timetableSource.entries) {
      _publishedTimetable[entry.key] = Map<String, List<String>>.from(entry.value);
      _generatedTimetable[entry.key] = Map<String, List<String>>.from(entry.value);
    }
    isTimetableSaved = true;
    notifyListeners();

    // Cache to SharedPreferences for permanent local offline backup
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('enosis_cached_published_timetable', jsonEncode(timetableSource));
    } catch (e) {
      debugPrint('[TimetableProvider] Local storage notice: $e');
    }

    // Attempt backend persistence
    try {
      final payload = {
        'timetable': timetableSource,
        'working_days': sortWeekdays(_scheduleConfig?.dayNames ?? days),
        'schedule_config': _scheduleConfig?.toJson(),
        // manually added subjects are temporary: they are used to generate, never stored
        'assignments': _assignments.where((a) => !a.isManual).map((a) => {
          'facultyName': a.facultyName,
          'subjectName': a.subjectName,
          'subjectCode': a.subjectCode,
          'className': a.className,
          'type': a.type,
          'batch': (a.type.toLowerCase() != 'lab' && a.blockSize > 1) ? 'Block ${a.blockSize}' : a.batch,
          'weeklyHours': a.weeklyHours,
          'joint_group_id': (a.type.toLowerCase() == 'lab' && a.parallelBatches) ? 'PARALLEL_BATCHES' : a.jointGroupId,
        'block_size': a.blockSize,
        'parallelBatches': a.parallelBatches,
        }).toList(),
      };
      final response = await ApiClient.postJson('/timetable/publish', payload, timeoutSeconds: 15);
      if (response.statusCode == 200) {
        isTimetableSaved = true;
        await fetchPublishedTimetable();
        notifyListeners();
        return const SaveTimetableResult(
          success: true,
          savedLocallyOnly: false,
          message: 'Changes saved and published to server successfully! 💾',
        );
      } else {
        debugPrint('[TimetableProvider] Publish error (${response.statusCode}): ${response.body}');
        return SaveTimetableResult(
          success: true, // Changes preserved safely in memory & local storage
          savedLocallyOnly: true,
          message: 'Changes saved locally! (Backend responded with HTTP ${response.statusCode}).',
        );
      }
    } catch (e) {
      debugPrint('[TimetableProvider] Backend offline during publish ($e). Preserved locally.');
      return const SaveTimetableResult(
        success: true, // Changes preserved safely in memory & local storage
        savedLocallyOnly: true,
        message: 'Changes saved locally! (Backend at 127.0.0.1:8000 is offline; edits will sync when backend is running).',
      );
    }
  }

  Future<bool> saveTimetableToBackend() async {
    final res = await saveTimetableToBackendResult();
    return res.success;
  }

  void saveTimetable() { saveTimetableToBackend(); }

  Future<void> fetchPublishedTimetable({String? viewType, String? target}) async {
    try {
      final raw = await _repository.fetchPublishedTimetable(viewType: viewType, target: target);
      if (raw.isNotEmpty) {
        _publishedTimetable.clear();
        for (final entry in raw.entries) {
          final className = entry.key;
          final slots = entry.value as Map<String, dynamic>;
          final grid = <String, List<String>>{};
          for (final slot in slots.entries) {
            final cellList = slot.value as List<dynamic>;
            grid[slot.key] = cellList.map((e) => e.toString()).toList();
          }
          _publishedTimetable[className] = grid;
          _generatedTimetable[className] = Map<String, List<String>>.from(grid);
        }
        isTimetableSaved = true;
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('enosis_cached_published_timetable', jsonEncode(_publishedTimetable));
        } catch (_) {}
        notifyListeners();
      } else {
        try {
          final prefs = await SharedPreferences.getInstance();
          final cached = prefs.getString('enosis_cached_published_timetable');
          if (cached != null && cached.isNotEmpty && _publishedTimetable.isEmpty) {
            final decoded = jsonDecode(cached) as Map<String, dynamic>;
            for (final entry in decoded.entries) {
              final className = entry.key;
              final slots = entry.value as Map<String, dynamic>;
              final grid = <String, List<String>>{};
              for (final slot in slots.entries) {
                final cellList = slot.value as List<dynamic>;
                grid[slot.key] = cellList.map((e) => e.toString()).toList();
              }
              _publishedTimetable[className] = grid;
              _generatedTimetable[className] = Map<String, List<String>>.from(grid);
            }
            isTimetableSaved = true;
            notifyListeners();
          }
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('Error fetching published timetable: $e');
    }
  }

  // PDF & Excel Export
  Future<List<int>> exportPdf({
    required String viewTitle,
    required String viewType,
    String target = '',
    List<String>? days,
    List<Map<String, dynamic>>? timeSlots,
    Map<String, dynamic>? gridData,
    bool allClasses = false,
    Map<String, dynamic>? multiGridData,
    Map<String, String>? header,
    Map<String, String>? classTeachers,
    List<Map<String, String>>? signatures,
    List<String>? classes,
  }) {
    return _repository.exportPdf(
      header: header,
      classTeachers: classTeachers,
      signatures: signatures,
      classes: classes,
      viewTitle: viewTitle,
      viewType: viewType,
      target: target,
      days: days,
      timeSlots: timeSlots,
      gridData: gridData,
      allClasses: allClasses,
      multiGridData: multiGridData,
    );
  }

  Future<List<int>> exportExcel({
    required String viewTitle,
    required String viewType,
    String target = '',
    List<String>? days,
    List<Map<String, dynamic>>? timeSlots,
    Map<String, dynamic>? gridData,
    bool allClasses = false,
    Map<String, dynamic>? multiGridData,
  }) {
    return _repository.exportExcel(
      viewTitle: viewTitle,
      viewType: viewType,
      target: target,
      days: days,
      timeSlots: timeSlots,
      gridData: gridData,
      allClasses: allClasses,
      multiGridData: multiGridData,
    );
  }
}