import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../../../core/network/api_client.dart';
import '../models/time_slot.dart';


/// Room Data Model with full attributes
class RoomModel {
  final String? id;
  final String name;
  final String type; // 'Classroom' or 'Lab'
  final int capacity;
  final String? building;
  final String? department;
  final String? equipment;
  final bool isActive;

  RoomModel({
    this.id,
    required this.name,
    required this.type,
    required this.capacity,
    this.building,
    this.department,
    this.equipment,
    this.isActive = true,
  });

  factory RoomModel.fromJson(Map<String, dynamic> json) => RoomModel(
        id: json['id']?.toString(),
        name: json['name'] as String? ?? '',
        type: json['type'] as String? ?? 'Classroom',
        capacity: json['capacity'] as int? ?? 60,
        building: json['building'] as String?,
        department: json['department'] as String?,
        equipment: json['equipment'] is List
            ? (json['equipment'] as List).join(', ')
            : json['equipment'] as String?,
        isActive: json['is_active'] as bool? ?? true,
      );

  Map<String, dynamic> toJson() => {
        if (id != null) 'id': id,
        'name': name,
        'type': type.toLowerCase() == 'lab' ? 'lab' : 'lecture',
        'capacity': capacity,
        'building': building,
        'department': department,
        'equipment': equipment != null && equipment!.isNotEmpty
            ? equipment!.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toList()
            : [],
        'is_active': isActive,
      };
}

class SubjectModel {
  final String name;
  final String? code;
  final String? type;
  SubjectModel({required this.name, this.code, this.type});
  factory SubjectModel.fromJson(Map<String, dynamic> json) => SubjectModel(
        name: json['name'] as String? ?? '',
        code: json['code'] as String?,
        type: json['type'] as String?,
      );
}

class DivisionModel {
  final int year;
  final String divisionCode;
  DivisionModel({required this.year, required this.divisionCode});
  factory DivisionModel.fromJson(Map<String, dynamic> json) => DivisionModel(
        year: json['year'] as int? ?? 1,
        divisionCode: json['division_code'] as String? ?? '',
      );
}

class FacultyOption {
  final String fullName;
  FacultyOption({required this.fullName});
  factory FacultyOption.fromJson(Map<String, dynamic> json) => FacultyOption(
        fullName: json['full_name'] as String? ?? '',
      );
}


String _fmtClock(int totalMins) {
  final h = (totalMins ~/ 60) % 24;
  final m = totalMins % 60;
  final period = h >= 12 ? 'PM' : 'AM';
  final h12 = h % 12 == 0 ? 12 : h % 12;
  return '${h12.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')} $period';
}

int _parseHm(String v, int fallback) {
  final p = v.split(':');
  if (p.length < 2) return fallback;
  return (int.tryParse(p[0]) ?? fallback ~/ 60) * 60 + (int.tryParse(p[1]) ?? 0);
}

extension ScheduleSlotBuilder on ScheduleConfigModel {
  /// Builds the day structure from the config: teaching slots of
  /// `lectureDurationMinutes`, with EVERY configured break rule inserted after
  /// its N-th teaching slot. One source of truth for the screen preview and
  /// for the payload sent to the solver.
  List<TimeSlot> buildTimeSlots() {
    final slots = <TimeSlot>[];
    final end = _parseHm(endTime, 17 * 60);
    var cur = _parseHm(startTime, 9 * 60);
    final rules = allBreakRules;
    var lec = 1;
    final dur = lectureDurationMinutes > 0 ? lectureDurationMinutes : 50;
    while (cur < end) {
      for (final r in rules.where((r) => r.afterLectures + 1 == lec)) {
        if (slots.isEmpty || slots.last.isBreak) continue;
        var bEnd = cur + r.durationMinutes;
        if (bEnd > end) bEnd = end;
        slots.add(TimeSlot(lectureNumber: 0, startTime: _fmtClock(cur), endTime: _fmtClock(bEnd), isBreak: true, label: r.label));
        cur = bEnd;
      }
      if (cur >= end) break;
      var lEnd = cur + dur;
      if (lEnd > end) lEnd = end;
      slots.add(TimeSlot(lectureNumber: lec, startTime: _fmtClock(cur), endTime: _fmtClock(lEnd), isBreak: false));
      cur = lEnd;
      lec++;
    }
    return slots;
  }
}

/// One configurable break: inserted after `afterLectures` teaching slots.
/// Any number of these can be defined (tea, lunch, snack, prayer, ...).
class BreakRule {
  final int afterLectures;
  final int durationMinutes;
  final String label;
  const BreakRule({required this.afterLectures, required this.durationMinutes, this.label = 'Break'});

  /// Serialised as "after:minutes:label" so it fits the existing
  /// `break_labels` JSON column (no database migration needed).
  String encode() => '$afterLectures:$durationMinutes:${label.replaceAll(RegExp(r'[|:]'), ' ')}';

  static BreakRule? decode(String raw) {
    final p = raw.split(':');
    if (p.length < 2) return null;
    final a = int.tryParse(p[0]);
    final d = int.tryParse(p[1]);
    if (a == null || d == null || a < 1 || d < 1) return null;
    return BreakRule(afterLectures: a, durationMinutes: d, label: p.length > 2 && p[2].trim().isNotEmpty ? p.sublist(2).join(':').trim() : 'Break');
  }
}

/// Canonical weekday order (Monday first). Used everywhere days are listed so the
/// timetable never shows e.g. Tuesday in the middle because it was ticked last.
List<String> sortWeekdays(Iterable<String> days) {
  const order = ['monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday', 'sunday'];
  int rank(String d) {
    final i = order.indexOf(d.trim().toLowerCase());
    return i < 0 ? 99 : i;
  }
  final list = days.toList();
  list.sort((a, b) => rank(a).compareTo(rank(b)));
  return list;
}

class ScheduleConfigModel {
  final int workingDays;
  final List<String> dayNames;
  final int periodsPerDay;
  final int periodDurationMinutes;
  final int lectureDurationMinutes;
  final int labDurationMinutes;
  final int tutorialDurationMinutes;
  final String startTime;
  final String endTime;
  final bool break1Enabled;
  final int break1AfterLectures;
  final int break1DurationMinutes;
  final bool break2Enabled;
  final int break2AfterLectures;
  final int break2DurationMinutes;
  final List<int> breakSlots;
  final Map<String, String> breakLabels;
  final String collegeName;
  final String departmentName;
  final String academicYear;
  final String semester;
  final String hodName;
  final int timeLimitSeconds;
  final int? maxLecturesPerDayPerFaculty;
  /// Additional breaks beyond Break 1 / Lunch (user-defined, unlimited).
  final List<BreakRule> extraBreaks;

  ScheduleConfigModel({
    required this.workingDays,
    required this.dayNames,
    required this.periodsPerDay,
    required this.periodDurationMinutes,
    required this.lectureDurationMinutes,
    required this.labDurationMinutes,
    required this.tutorialDurationMinutes,
    required this.startTime,
    this.endTime = '17:00',
    this.break1Enabled = true,
    this.break1AfterLectures = 2,
    this.break1DurationMinutes = 15,
    this.break2Enabled = true,
    this.break2AfterLectures = 5,
    this.break2DurationMinutes = 30,
    required this.breakSlots,
    required this.breakLabels,
    this.collegeName = '',
    this.departmentName = '',
    this.academicYear = '',
    this.semester = '',
    this.hodName = '',
    this.timeLimitSeconds = 30,
    this.maxLecturesPerDayPerFaculty,
    this.extraBreaks = const [],
  });

  static List<BreakRule> _decodeExtraBreaks(dynamic raw) {
    if (raw is! String || raw.trim().isEmpty) return const [];
    return raw.split('|').map(BreakRule.decode).whereType<BreakRule>().toList();
  }

  /// Every break rule (Break 1, Lunch and all user-added ones) in one list.
  List<BreakRule> get allBreakRules => [
        if (break1Enabled) BreakRule(afterLectures: break1AfterLectures, durationMinutes: break1DurationMinutes, label: 'Short Break'),
        if (break2Enabled) BreakRule(afterLectures: break2AfterLectures, durationMinutes: break2DurationMinutes, label: 'Lunch Break'),
        ...extraBreaks,
      ];

  factory ScheduleConfigModel.fromJson(Map<String, dynamic> json) {
    return ScheduleConfigModel(
      workingDays: json['working_days'] as int? ?? 6,
      dayNames: sortWeekdays((json['day_names'] as List?)?.cast<String>() ?? ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday']),
      periodsPerDay: json['periods_per_day'] as int? ?? 8,
      periodDurationMinutes: json['period_duration_minutes'] as int? ?? 50,
      lectureDurationMinutes: json['lecture_duration_minutes'] as int? ?? 50,
      labDurationMinutes: json['lab_duration_minutes'] as int? ?? 120,
      tutorialDurationMinutes: json['tutorial_duration_minutes'] as int? ?? 50,
      startTime: json['start_time'] as String? ?? '09:00',
      endTime: json['end_time'] as String? ?? '17:00',
      break1Enabled: json['break1_enabled'] as bool? ?? true,
      break1AfterLectures: json['break1_after_lectures'] as int? ?? 2,
      break1DurationMinutes: json['break1_duration_minutes'] as int? ?? 15,
      break2Enabled: json['break2_enabled'] as bool? ?? true,
      break2AfterLectures: json['break2_after_lectures'] as int? ?? 5,
      break2DurationMinutes: json['break2_duration_minutes'] as int? ?? 30,
      breakSlots: (json['break_slots'] as List?)?.cast<int>() ?? [],
      breakLabels: ((json['break_labels'] as Map?) ?? {}).map((k, v) => MapEntry(k.toString(), v.toString())),
      collegeName: json['college_name'] as String? ?? '',
      departmentName: json['department_name'] as String? ?? '',
      academicYear: json['academic_year'] as String? ?? '',
      semester: json['semester'] as String? ?? '',
      hodName: json['hod_name'] as String? ?? '',
      timeLimitSeconds: json['time_limit_seconds'] as int? ?? 30,
      maxLecturesPerDayPerFaculty: json['max_lectures_per_day_per_faculty'] as int?,
      extraBreaks: _decodeExtraBreaks((json['break_labels'] as Map?)?['extra_breaks']),
    );
  }

  Map<String, dynamic> toJson() => {
        'working_days': workingDays,
        'day_names': dayNames,
        'periods_per_day': periodsPerDay,
        'period_duration_minutes': periodDurationMinutes,
        'lecture_duration_minutes': lectureDurationMinutes,
        'lab_duration_minutes': labDurationMinutes,
        'tutorial_duration_minutes': tutorialDurationMinutes,
        'start_time': startTime,
        'end_time': endTime,
        'break1_enabled': break1Enabled,
        'break1_after_lectures': break1AfterLectures,
        'break1_duration_minutes': break1DurationMinutes,
        'break2_enabled': break2Enabled,
        'break2_after_lectures': break2AfterLectures,
        'break2_duration_minutes': break2DurationMinutes,
        'break_slots': breakSlots,
        'break_labels': {
          ...breakLabels,
          if (extraBreaks.isNotEmpty) 'extra_breaks': extraBreaks.map((b) => b.encode()).join('|'),
        },
        'college_name': collegeName,
        'department_name': departmentName,
        'academic_year': academicYear,
        'semester': semester,
        'hod_name': hodName,
        'time_limit_seconds': timeLimitSeconds,
        'max_lectures_per_day_per_faculty': maxLecturesPerDayPerFaculty,
      };
}

class TimetableEntryModel {
  final String subjectName;
  final String facultyName;
  final String roomName;
  final String divisionCode;
  final int divisionYear;
  final String day;
  final int slot;
  final String startTime;
  final String endTime;
  final String sessionType;
  final String? batchName;

  TimetableEntryModel({
    required this.subjectName,
    required this.facultyName,
    required this.roomName,
    required this.divisionCode,
    required this.divisionYear,
    required this.day,
    required this.slot,
    this.startTime = '',
    this.endTime = '',
    this.sessionType = 'Theory',
    this.batchName,
  });

  factory TimetableEntryModel.fromJson(Map<String, dynamic> json) {
    return TimetableEntryModel(
      subjectName: json['subject_name'] as String? ?? '',
      facultyName: json['faculty_name'] as String? ?? '',
      roomName: json['room_name'] as String? ?? '',
      divisionCode: json['division_code'] as String? ?? '',
      divisionYear: json['division_year'] as int? ?? 1,
      day: json['day'] as String? ?? '',
      slot: json['slot'] as int? ?? 0,
      startTime: json['start_time'] as String? ?? '',
      endTime: json['end_time'] as String? ?? '',
      sessionType: json['session_type'] as String? ?? 'Theory',
      batchName: json['batch_name'] as String?,
    );
  }
}

class GenerateResult {
  final int totalEntries;
  final double solveTimeSeconds;
  final String status;
  final String? message;
  final String? batchId;
  final List<Map<String, dynamic>> stageProgress;

  GenerateResult({
    required this.totalEntries,
    required this.solveTimeSeconds,
    this.status = 'OPTIMAL',
    this.message,
    this.batchId,
    this.stageProgress = const [],
  });

  factory GenerateResult.fromJson(Map<String, dynamic> json) => GenerateResult(
        totalEntries: json['total_entries'] as int? ?? 0,
        solveTimeSeconds: (json['solve_time_seconds'] as num?)?.toDouble() ?? 0,
        status: json['status'] as String? ?? 'OPTIMAL',
        message: json['message'] as String?,
        batchId: json['batch_id'] as String?,
        stageProgress: (json['stage_progress'] as List<dynamic>?)
                ?.map((e) => Map<String, dynamic>.from(e as Map))
                .toList() ??
            [],
      );
}

class TimetableException implements Exception {
  final String message;
  final List<dynamic>? conflicts;
  final List<dynamic>? suggestions;
  TimetableException(this.message, {this.conflicts, this.suggestions});
  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// TimetableRepository — Live Backend Connection
// ---------------------------------------------------------------------------

class TimetableRepository {
  Future<List<RoomModel>> fetchRooms() async {
    final response = await ApiClient.get('/timetable/rooms');
    if (response.statusCode == 200) {
      final list = jsonDecode(response.body) as List;
      return list.map((e) => RoomModel.fromJson(e as Map<String, dynamic>)).toList();
    }
    return [];
  }

  Future<RoomModel?> saveRoom(RoomModel room) async {
    final response = await ApiClient.postJson('/timetable/rooms', room.toJson());
    if (response.statusCode == 200 || response.statusCode == 201) {
      return RoomModel.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
    }
    return null;
  }

  Future<RoomModel?> updateRoom(String roomId, RoomModel room) async {
    final response = await ApiClient.putJson('/timetable/rooms/$roomId', room.toJson());
    if (response.statusCode == 200) {
      return RoomModel.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
    }
    return null;
  }

  Future<bool> deleteRoom(String roomId) async {
    final response = await ApiClient.delete('/timetable/rooms/$roomId');
    return response.statusCode == 200;
  }

  Future<bool> clearAllRooms() async {
    final response = await ApiClient.delete('/timetable/rooms/clear-all');
    return response.statusCode == 200;
  }

  Future<List<int>> downloadRoomExcelTemplate() async {
    final response = await ApiClient.get('/timetable/rooms/template-excel');
    if (response.statusCode == 200) {
      return response.bodyBytes;
    }
    throw TimetableException('Failed to download room template');
  }

  /// Blank structured workload template (Regular / Parallel Groups / Labs).
  Future<List<int>> downloadWorkloadTemplate() async {
    final response = await ApiClient.get('/timetable/workload/template');
    if (response.statusCode == 200) {
      return response.bodyBytes;
    }
    throw TimetableException('Failed to download workload template');
  }

  /// Reads a workbook in the structured template. `structured == false` means: not in that format.
  Future<Map<String, dynamic>> parseWorkloadExcel(List<int> bytes, String filename) async {
    final streamedResponse = await ApiClient.uploadFile(
      '/timetable/workload/parse',
      fileBytes: bytes,
      fileName: filename,
      fieldName: 'file',
    );
    final response = await http.Response.fromStream(streamedResponse);
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    final body = jsonDecode(response.body);
    throw TimetableException(body['detail'] ?? 'Workload import failed');
  }

  /// Upload a finished timetable as a PDF (ENOSIS PDF or the department table layout). Nothing is saved on the server.
  Future<Map<String, dynamic>> importTimetablePdf(List<int> bytes, String filename, Map<String, dynamic> context) async {
    final streamedResponse = await ApiClient.uploadFile(
      '/timetable/import/pdf',
      fileBytes: bytes,
      fileName: filename,
      fieldName: 'file',
      fields: {'context': jsonEncode(context)},
      timeoutSeconds: 90,
    );
    final response = await http.Response.fromStream(streamedResponse);
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    String detail = 'The PDF could not be uploaded (server error ${response.statusCode}).';
    try {
      final body = jsonDecode(response.body);
      if (body is Map && body['detail'] != null) detail = body['detail'].toString();
    } catch (_) {}
    throw TimetableException(detail);
  }

  Future<Map<String, dynamic>> importRoomsExcel(List<int> bytes, String filename) async {
    final streamedResponse = await ApiClient.uploadFile(
      '/timetable/rooms/import-excel',
      fileBytes: bytes,
      fileName: filename,
      fieldName: 'file',
    );
    final response = await http.Response.fromStream(streamedResponse);
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    final body = jsonDecode(response.body);
    throw TimetableException(body['detail'] ?? 'Excel import failed');
  }



  Future<List<SubjectModel>> fetchSubjects() async {
    final response = await ApiClient.get('/timetable/subjects');
    if (response.statusCode == 200) {
      final list = jsonDecode(response.body) as List;
      return list.map((e) => SubjectModel.fromJson(e as Map<String, dynamic>)).toList();
    }
    return [];
  }

  Future<List<DivisionModel>> fetchDivisions() async {
    final response = await ApiClient.get('/timetable/divisions');
    if (response.statusCode == 200) {
      final list = jsonDecode(response.body) as List;
      return list.map((e) => DivisionModel.fromJson(e as Map<String, dynamic>)).toList();
    }
    return [];
  }

  Future<List<dynamic>> fetchAssignments() async {
    final response = await ApiClient.get('/timetable/assignments-detailed');
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as List;
    }
    return [];
  }

  Future<List<FacultyOption>> fetchFacultyList() async {
    final response = await ApiClient.get('/timetable/faculty-list');
    if (response.statusCode == 200) {
      final list = jsonDecode(response.body) as List;
      return list.map((e) => FacultyOption.fromJson(e as Map<String, dynamic>)).toList();
    }
    return [];
  }

  Future<GenerateResult> generate() async {
    try {
      final response = await ApiClient.postJson('/timetable/generate', {});
      if (response.statusCode == 200) {
        return GenerateResult.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
      }
      // Handle 422 (staged solver infeasible) with structured error
      if (response.statusCode == 422) {
        final detail = jsonDecode(response.body) as Map<String, dynamic>;
        final inner = detail['detail'] as Map<String, dynamic>? ?? detail;
        throw TimetableException(
          inner['message'] as String? ?? 'Solver could not find a valid timetable.',
          conflicts: inner['conflicts'] as List?,
          suggestions: inner['suggestions'] as List?,
        );
      }
    } on TimetableException {
      rethrow;
    } catch (e) {
      throw TimetableException('Network or server error: $e');
    }
    return GenerateResult(totalEntries: 0, solveTimeSeconds: 0);
  }

  Future<List<TimetableEntryModel>> fetchDivisionTimetable(String division) async {
    try {
      final response = await ApiClient.get('/timetable/published?view_type=class&target=$division');
      if (response.statusCode == 200) {
        final raw = jsonDecode(response.body) as Map<String, dynamic>;
        final list = <TimetableEntryModel>[];
        final slots = raw[division] as Map<String, dynamic>? ?? {};
        for (final entry in slots.entries) {
          final parts = entry.key.split('_');
          if (parts.length == 2) {
            final day = parts[0];
            final slot = int.tryParse(parts[1]) ?? 1;
            final cellList = entry.value as List<dynamic>;
            final subj = cellList.isNotEmpty ? cellList[0].toString() : '';
            final fac = cellList.length > 1 ? cellList[1].toString() : '';
            final room = cellList.length > 2 ? cellList[2].toString() : '';
            list.add(TimetableEntryModel(
              subjectName: subj,
              facultyName: fac,
              roomName: room,
              divisionCode: division,
              divisionYear: 1,
              day: day,
              slot: slot,
            ));
          }
        }
        return list;
      }
    } catch (_) {}
    return [];
  }

  Future<ScheduleConfigModel> fetchScheduleConfig() async {

    final response = await ApiClient.get('/timetable/schedule-config');
    if (response.statusCode == 200) {
      return ScheduleConfigModel.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
    }
    return ScheduleConfigModel(
      workingDays: 6,
      dayNames: ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'],
      periodsPerDay: 8,
      periodDurationMinutes: 50,
      lectureDurationMinutes: 50,
      labDurationMinutes: 120,
      tutorialDurationMinutes: 50,
      startTime: '09:00',
      endTime: '17:00',
      breakSlots: [2, 5],
      breakLabels: {'2': 'Short Break', '5': 'Lunch Break'},
    );
  }

  Future<bool> updateScheduleConfig(ScheduleConfigModel config) async {
    try {
      final response = await ApiClient.postJson('/timetable/schedule-config', config.toJson());
      return response.statusCode == 200 || response.statusCode == 201;
    } catch (e) {
      debugPrint('[TimetableRepository] updateScheduleConfig error: $e');
      return false;
    }
  }

  Future<Map<String, dynamic>> fetchPublishedTimetable({String? viewType, String? target}) async {
    final query = (viewType != null && target != null) ? '?view_type=$viewType&target=$target' : '';
    final response = await ApiClient.get('/timetable/published$query');
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    return {};
  }

  /// Drag-and-drop check/repair on the server: moves the whole block, swaps clashing lectures, never touches locks.
  Future<Map<String, dynamic>> smartMove(Map<String, dynamic> body) async {
    final response = await ApiClient.postJson('/timetable/move', body);
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw TimetableException('Could not check the move (server error ${response.statusCode}).');
  }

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
  }) async {
    final response = await ApiClient.postJson('/timetable/export/pdf', {
      if (header != null) 'header': header,
      if (classTeachers != null) 'class_teachers': classTeachers,
      if (signatures != null) 'signatures': signatures,
      if (classes != null) 'classes': classes,
      'view_title': viewTitle,
      'view_type': viewType,
      'target': target,
      'all_classes': allClasses,
      if (days != null) 'days': days,
      if (timeSlots != null) 'time_slots': timeSlots,
      if (gridData != null) 'grid_data': gridData,
      if (multiGridData != null) 'multi_grid_data': multiGridData,
    });
    if (response.statusCode == 200) {
      return response.bodyBytes;
    }
    throw TimetableException('Failed to export PDF');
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
  }) async {
    final response = await ApiClient.postJson('/timetable/export/excel', {
      'view_title': viewTitle,
      'view_type': viewType,
      'target': target,
      'all_classes': allClasses,
      if (days != null) 'days': days,
      if (timeSlots != null) 'time_slots': timeSlots,
      if (gridData != null) 'grid_data': gridData,
      if (multiGridData != null) 'multi_grid_data': multiGridData,
    });
    if (response.statusCode == 200) {
      return response.bodyBytes;
    }
    throw TimetableException('Failed to export Excel');
  }

  Future<Map<String, dynamic>> fetchAiAdvisor({
    required List<dynamic> assignments,
    required List<dynamic> lockedSlots,
    required List<dynamic> divisions,
    required List<String> workingDays,
    required int periodsPerDay,
  }) async {
    final response = await ApiClient.postJson('/timetable/ai-advisor', {
      'assignments': assignments,
      'locked_slots': lockedSlots,
      'divisions': divisions,
      'working_days': workingDays,
      'periods_per_day': periodsPerDay,
    });
    if (response.statusCode == 200) {
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    throw TimetableException('Failed to fetch AI Advisor recommendations');
  }
}

