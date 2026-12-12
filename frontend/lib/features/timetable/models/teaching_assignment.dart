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
  });
}