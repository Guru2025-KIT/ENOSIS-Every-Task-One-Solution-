/// Builds the Faculty, Lab and Classroom views of a timetable from its class grids.
///
/// A class grid is `{ "Monday_1": [subject, faculty, room, batch], ... }` (parallel parts joined by " | ",
/// co-teachers by "&"). The returned maps use the same cell layout the timetable screens and the PDF
/// renderer already expect:
///   faculty view : [subject, class, room, batch]
///   lab / room   : [subject, faculty, class, batch]
class TimetableViews {
  final Map<String, Map<String, List<String>>> faculty;
  final Map<String, Map<String, List<String>>> lab;
  final Map<String, Map<String, List<String>>> room;
  const TimetableViews(this.faculty, this.lab, this.room);

  Map<String, Map<String, List<String>>> byKind(String kind) {
    switch (kind) {
      case 'faculty':
        return faculty;
      case 'lab':
        return lab;
      case 'room':
        return room;
      default:
        return const {};
    }
  }
}

const _skip = {'free', 'break', 'holiday', ''};

TimetableViews buildTimetableViews(Map<String, Map<String, List<String>>> classGrids) {
  final faculty = <String, Map<String, List<String>>>{};
  final lab = <String, Map<String, List<String>>>{};
  final room = <String, Map<String, List<String>>>{};

  List<String> parts(String s, String sep) =>
      s.split(sep).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();

  void put(Map<String, Map<String, List<String>>> m, String who, String slot, List<String> cell) {
    final grid = m.putIfAbsent(who, () => {});
    final old = grid[slot];
    if (old == null) {
      grid[slot] = cell;
    } else if (old.join('|') != cell.join('|')) {
      // two sessions in one slot of the same teacher/room (combined lecture of several classes): show both classes
      final classIdx = identical(m, faculty) ? 1 : 2;
      if (!old[classIdx].split(', ').contains(cell[classIdx])) {
        grid[slot] = List<String>.from(old)..[classIdx] = '${old[classIdx]}, ${cell[classIdx]}';
      }
    }
  }

  for (final ce in classGrids.entries) {
    final cls = ce.key;
    for (final se in ce.value.entries) {
      final cell = se.value;
      if (cell.isEmpty || _skip.contains(cell[0].trim().toLowerCase())) continue;
      final slot = se.key;
      final subjs = cell[0].split(' | ');
      final facs = (cell.length > 1 ? cell[1] : '').split(' | ');
      final rms = (cell.length > 2 ? cell[2] : '').split(' | ');
      final bats = (cell.length > 3 ? cell[3] : '').split(' | ');
      final n = [subjs.length, facs.length, rms.length, bats.length].reduce((a, b) => a > b ? a : b);
      for (var i = 0; i < n; i++) {
        final subj = (i < subjs.length ? subjs[i] : subjs.first).trim();
        final facText = (i < facs.length ? facs[i] : (facs.isNotEmpty ? facs.first : '')).trim();
        final rmText = (i < rms.length ? rms[i] : (rms.isNotEmpty ? rms.first : '')).trim();
        final batch = (i < bats.length ? bats[i] : (bats.isNotEmpty ? bats.first : '')).trim();
        final isLabSession = subj.toLowerCase().contains('lab') || batch.toLowerCase().startsWith('batch');
        // every co-teacher gets the session in his / her own timetable
        for (final f in parts(facText, '&').expand((p) => parts(p, ','))) {
          if (f.toLowerCase() == 'unknown' || f == '-' || f.toLowerCase() == 'tba') continue;
          put(faculty, f, slot, [subj, cls, rmText, batch]);
        }
        for (final r in parts(rmText, ',')) {
          if (r.toLowerCase() == 'to be assigned') continue;
          final isLab = r.toLowerCase().contains('lab') || isLabSession;
          put(isLab ? lab : room, r, slot, [subj, facText, cls, batch]);
        }
      }
    }
  }
  return TimetableViews(faculty, lab, room);
}
