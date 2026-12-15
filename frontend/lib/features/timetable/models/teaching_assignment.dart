class TeachingAssignment {
  final String facultyName;
  final String subjectName;
  final String subjectCode;
  final String className;
  final String batch;
  final int weeklyHours;
  final String type;
  final String jointGroupId; // ✅ NEW FIELD FOR COMBINED CLASSES
  /// Added by hand with the "Add" button: used for generation in this session only,
  /// never saved to the database, and gone after a refresh or a new workload upload.
  final bool isManual;
  /// Theory only: this many consecutive periods form ONE lecture (1 = ordinary 1-hour lectures).
  final int blockSize;
  /// Lab only: Batch 1 and Batch 2 of this lab course must run at the SAME time (in different labs, with different teachers).
  final bool parallelBatches;

  TeachingAssignment({
    required this.facultyName,
    required this.subjectName,
    required this.subjectCode,
    required this.className,
    required this.batch,
    required this.weeklyHours,
    required this.type,
    this.jointGroupId = '', // Defaults to empty (no joint group)
    this.isManual = false,
    this.blockSize = 1,
    this.parallelBatches = false,
  });

  /// Same row with some fields changed (used by the Edit Subject screen).
  TeachingAssignment copyWith({
    String? facultyName,
    String? subjectName,
    String? subjectCode,
    String? className,
    String? batch,
    int? weeklyHours,
    String? type,
    String? jointGroupId,
    bool? isManual,
    int? blockSize,
    bool? parallelBatches,
  }) =>
      TeachingAssignment(
        facultyName: facultyName ?? this.facultyName,
        subjectName: subjectName ?? this.subjectName,
        subjectCode: subjectCode ?? this.subjectCode,
        className: className ?? this.className,
        batch: batch ?? this.batch,
        weeklyHours: weeklyHours ?? this.weeklyHours,
        type: type ?? this.type,
        jointGroupId: jointGroupId ?? this.jointGroupId,
        isManual: isManual ?? this.isManual,
        blockSize: blockSize ?? this.blockSize,
        parallelBatches: parallelBatches ?? this.parallelBatches,
      );

  /// The row as the server's /timetable/workload/save and /delete expect it.
  Map<String, dynamic> toWorkloadJson() => {
        'facultyName': facultyName,
        'subjectName': subjectName,
        'subjectCode': subjectCode,
        'className': className,
        'type': type,
        'batch': batch,
        'weeklyHours': weeklyHours,
        'jointGroupId': jointGroupId,
        'blockSize': blockSize,
        'parallelBatches': parallelBatches,
      };
}