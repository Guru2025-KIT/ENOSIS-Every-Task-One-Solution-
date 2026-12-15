import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../../core/theme/app_colors.dart';
import '../../data/timetable_repository.dart';
import '../../models/time_slot.dart';
import '../../providers/timetable_provider.dart';

class TimeSlotSetupScreen extends StatefulWidget {
  const TimeSlotSetupScreen({super.key});

  @override
  State<TimeSlotSetupScreen> createState() => _TimeSlotSetupScreenState();
}

class _TimeSlotSetupScreenState extends State<TimeSlotSetupScreen> {
  TimeOfDay _collegeStartTime = const TimeOfDay(hour: 9, minute: 0);
  TimeOfDay _collegeEndTime = const TimeOfDay(hour: 17, minute: 0);

  int _lectureDurationMinutes = 50;
  int _labDurationMinutes = 120;

  // Break 1 Configuration
  bool _break1Enabled = true;
  int _break1AfterLectures = 2;
  int _break1DurationMinutes = 15;

  // Break 2 Configuration (Lunch)
  bool _break2Enabled = true;
  int _break2AfterLectures = 5;
  int _break2DurationMinutes = 30;

  // Any number of additional breaks (tea, snack, prayer, ...).
  final List<BreakRule> _extraBreaks = [];
  final TextEditingController _newBreakLabelCtrl = TextEditingController(text: 'Break');
  int _newBreakAfter = 3;
  int _newBreakMinutes = 10;

  final List<String> _allDays = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
  final Set<String> _selectedDays = {'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'};

  late final TextEditingController _lectureDurationController;
  late final TextEditingController _labDurationController;


  bool _isSaving = false;

  @override
  void initState() {
    super.initState();
    _lectureDurationController = TextEditingController(text: _lectureDurationMinutes.toString());
    _labDurationController = TextEditingController(text: _labDurationMinutes.toString());

    WidgetsBinding.instance.addPostFrameCallback((_) {
      final config = context.read<TimetableProvider>().scheduleConfig;
      if (config != null) {
        _loadConfig(config);
      } else {
        context.read<TimetableProvider>().initializeData().then((_) {
          final cfg = context.read<TimetableProvider>().scheduleConfig;
          if (cfg != null && mounted) {
            setState(() => _loadConfig(cfg));
          }
        });
      }
    });
  }

  @override
  void dispose() {
    _lectureDurationController.dispose();
    _labDurationController.dispose();
    _newBreakLabelCtrl.dispose();
    super.dispose();
  }

  void _loadConfig(ScheduleConfigModel config) {
    final startParts = config.startTime.split(':');
    if (startParts.length >= 2) {
      _collegeStartTime = TimeOfDay(
        hour: int.tryParse(startParts[0]) ?? 9,
        minute: int.tryParse(startParts[1]) ?? 0,
      );
    }
    final endParts = config.endTime.split(':');
    if (endParts.length >= 2) {
      _collegeEndTime = TimeOfDay(
        hour: int.tryParse(endParts[0]) ?? 17,
        minute: int.tryParse(endParts[1]) ?? 0,
      );
    }

    _lectureDurationMinutes = config.lectureDurationMinutes;
    _labDurationMinutes = config.labDurationMinutes;
    _lectureDurationController.text = _lectureDurationMinutes.toString();
    _labDurationController.text = _labDurationMinutes.toString();

    _break1Enabled = config.break1Enabled;
    _break1AfterLectures = config.break1AfterLectures;
    _break1DurationMinutes = config.break1DurationMinutes;
    _break2Enabled = config.break2Enabled;
    _break2AfterLectures = config.break2AfterLectures;
    _break2DurationMinutes = config.break2DurationMinutes;

    _extraBreaks
      ..clear()
      ..addAll(config.extraBreaks);

    _selectedDays.clear();
    _selectedDays.addAll(config.dayNames);
  }

  String _formatTimeOfDay(TimeOfDay time) {
    final hour = time.hourOfPeriod == 0 ? 12 : time.hourOfPeriod;
    final minute = time.minute.toString().padLeft(2, '0');
    final period = time.period == DayPeriod.am ? 'AM' : 'PM';
    return '${hour.toString().padLeft(2, '0')}:$minute $period';
  }

  String _formatMinsToWallClock(int totalMins) {
    int h = (totalMins ~/ 60) % 24;
    int m = totalMins % 60;
    String period = h >= 12 ? 'PM' : 'AM';
    int h12 = h % 12 == 0 ? 12 : h % 12;
    return '${h12.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')} $period';
  }

  String _hm(TimeOfDay t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  /// Config reflecting the current screen inputs (used for preview and save).
  ScheduleConfigModel _draftConfig() {
    final lec = int.tryParse(_lectureDurationController.text) ?? _lectureDurationMinutes;
    final lab = int.tryParse(_labDurationController.text) ?? _labDurationMinutes;
    final days = _selectedDays.isNotEmpty
        ? _allDays.where(_selectedDays.contains).toList() // always Monday -> Sunday, whatever order they were ticked in
        : ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
    final tmp = ScheduleConfigModel(
      workingDays: days.length,
      dayNames: days,
      periodsPerDay: 8,
      periodDurationMinutes: lec,
      lectureDurationMinutes: lec,
      labDurationMinutes: lab,
      tutorialDurationMinutes: lec,
      startTime: _hm(_collegeStartTime),
      endTime: _hm(_collegeEndTime),
      break1Enabled: _break1Enabled,
      break1AfterLectures: _break1AfterLectures,
      break1DurationMinutes: _break1DurationMinutes,
      break2Enabled: _break2Enabled,
      break2AfterLectures: _break2AfterLectures,
      break2DurationMinutes: _break2DurationMinutes,
      breakSlots: const [],
      breakLabels: const {},
      extraBreaks: List.of(_extraBreaks),
    );
    final periods = tmp.buildTimeSlots().where((x) => !x.isBreak).length.clamp(1, 20);
    return ScheduleConfigModel(
      workingDays: days.length,
      dayNames: days,
      periodsPerDay: periods,
      periodDurationMinutes: lec,
      lectureDurationMinutes: lec,
      labDurationMinutes: lab,
      tutorialDurationMinutes: lec,
      startTime: tmp.startTime,
      endTime: tmp.endTime,
      break1Enabled: _break1Enabled,
      break1AfterLectures: _break1AfterLectures,
      break1DurationMinutes: _break1DurationMinutes,
      break2Enabled: _break2Enabled,
      break2AfterLectures: _break2AfterLectures,
      break2DurationMinutes: _break2DurationMinutes,
      breakSlots: const [],
      breakLabels: const {},
      extraBreaks: List.of(_extraBreaks),
    );
  }

  List<TimeSlot> _generatePreviewSlots() => _draftConfig().buildTimeSlots();

  Future<void> _saveConfig() async {
    setState(() => _isSaving = true);
    final provider = context.read<TimetableProvider>();

    _lectureDurationMinutes = int.tryParse(_lectureDurationController.text) ?? _lectureDurationMinutes;
    _labDurationMinutes = int.tryParse(_labDurationController.text) ?? _labDurationMinutes;
    final updatedConfig = _draftConfig();

    final success = await provider.saveScheduleConfig(updatedConfig);
    setState(() => _isSaving = false);

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(success ? 'Configuration Saved! Slots updated successfully.' : 'Failed to save configuration.'),
          backgroundColor: success ? Colors.green : Colors.red,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final provider = context.watch<TimetableProvider>();
    final actualSlots = provider.timeSlots;
    
    // ✅ Generate live preview based on current UI inputs
    final previewSlots = _generatePreviewSlots();

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        elevation: 0,
        backgroundColor: const Color(0xFF0F172A),
        foregroundColor: Colors.white,
        title: const Text('Time Structure', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18, color: Colors.white)),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 10.0),
            child: ElevatedButton.icon(
              icon: _isSaving
                  ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                  : const Icon(Icons.check, size: 16),
              label: const Text('Save', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFF97316),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: _isSaving ? null : _saveConfig,
            ),
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── GLOBAL COLLEGE TIMINGS ──────────────────────────────────────
            Card(
              elevation: 1,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              color: isDark ? const Color(0xFF1E293B) : Colors.white,
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.school_outlined, color: Color(0xFF1E3A8A)),
                        const SizedBox(width: 8),
                        Text('Global College Timings', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            icon: const Icon(Icons.access_time, size: 18),
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text('Start: ${_formatTimeOfDay(_collegeStartTime)}'),
                            ),
                            onPressed: () async {
                              final picked = await showTimePicker(context: context, initialTime: _collegeStartTime);
                              if (picked != null) setState(() => _collegeStartTime = picked);
                            },
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: OutlinedButton.icon(
                            icon: const Icon(Icons.access_time_filled, size: 18),
                            label: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text('End: ${_formatTimeOfDay(_collegeEndTime)}'),
                            ),
                            onPressed: () async {
                              final picked = await showTimePicker(context: context, initialTime: _collegeEndTime);
                              if (picked != null) setState(() => _collegeEndTime = picked);
                            },
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),

            // ── INDEPENDENT LECTURE & LAB DURATIONS ─────────────────────────
            Card(
              elevation: 2,
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Session Durations (Independent)', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: TextFormField(
                            controller: _lectureDurationController,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(labelText: 'Lecture (mins)', border: OutlineInputBorder(), prefixIcon: Icon(Icons.menu_book, size: 20)),
                            onChanged: (val) {
                              final v = int.tryParse(val);
                              if (v != null && v > 0) setState(() => _lectureDurationMinutes = v);
                            },
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: TextFormField(
                            controller: _labDurationController,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(labelText: 'Lab (mins)', border: OutlineInputBorder(), prefixIcon: Icon(Icons.science, size: 20)),
                            onChanged: (val) {
                              final v = int.tryParse(val);
                              if (v != null && v > 0) setState(() => _labDurationMinutes = v);
                            },
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),

            // ── DYNAMIC BREAKS & LUNCH MANAGEMENT ───────────────────────────
            Card(
              elevation: 2,
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Break & Lunch Management', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 16),

                    // BREAK 1
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.amber.shade50.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.amber.shade300),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Expanded(
                                child: Text('Break 1 (Morning / Tea Break)', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                              ),
                              Switch(
                                value: _break1Enabled,
                                activeThumbColor: AppColors.primary,
                                onChanged: (v) => setState(() => _break1Enabled = v),
                              ),
                            ],
                          ),
                          if (_break1Enabled) ...[
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Expanded(
                                  child: DropdownButtonFormField<int>(
                                    initialValue: _break1AfterLectures,
                                    decoration: const InputDecoration(labelText: 'After Lectures', border: OutlineInputBorder(), isDense: true),
                                    items: List.generate(6, (i) => i + 1)
                                        .map((n) => DropdownMenuItem(value: n, child: Text('After $n slot${n > 1 ? "s" : ""}')))
                                        .toList(),
                                    onChanged: (val) => setState(() => _break1AfterLectures = val!),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: DropdownButtonFormField<int>(
                                    initialValue: _break1DurationMinutes,
                                    decoration: const InputDecoration(labelText: 'Duration', border: OutlineInputBorder(), isDense: true),
                                    items: [10, 15, 20, 25, 30]
                                        .map((d) => DropdownMenuItem(value: d, child: Text('$d mins')))
                                        .toList(),
                                    onChanged: (val) => setState(() => _break1DurationMinutes = val!),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),

                    const SizedBox(height: 12),

                    // BREAK 2 (LUNCH)
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.orange.shade50.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.orange.shade300),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Expanded(
                                child: Text('Break 2 (Lunch Break)', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                              ),
                              Switch(
                                value: _break2Enabled,
                                activeThumbColor: AppColors.primary,
                                onChanged: (v) => setState(() => _break2Enabled = v),
                              ),
                            ],
                          ),
                          if (_break2Enabled) ...[
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Expanded(
                                  child: DropdownButtonFormField<int>(
                                    initialValue: _break2AfterLectures,
                                    decoration: const InputDecoration(labelText: 'After Lectures', border: OutlineInputBorder(), isDense: true),
                                    items: List.generate(8, (i) => i + 1)
                                        .map((n) => DropdownMenuItem(value: n, child: Text('After $n slot${n > 1 ? "s" : ""}')))
                                        .toList(),
                                    onChanged: (val) => setState(() => _break2AfterLectures = val!),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: DropdownButtonFormField<int>(
                                    initialValue: _break2DurationMinutes,
                                    decoration: const InputDecoration(labelText: 'Duration', border: OutlineInputBorder(), isDense: true),
                                    items: [30, 40, 45, 50, 60]
                                        .map((d) => DropdownMenuItem(value: d, child: Text('$d mins')))
                                        .toList(),
                                    onChanged: (val) => setState(() => _break2DurationMinutes = val!),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),

            // ── ADDITIONAL BREAKS (unlimited) ───────────────────────────────
            Card(
              elevation: 2,
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Additional Breaks', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 4),
                    Text('Add as many extra breaks as you need. Labs and lectures are never placed across a break.',
                        style: TextStyle(fontSize: 12, color: Colors.grey.shade700)),
                    const SizedBox(height: 12),
                    for (int i = 0; i < _extraBreaks.length; i++)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.free_breakfast_outlined),
                        title: Text(_extraBreaks[i].label),
                        subtitle: Text('After slot ${_extraBreaks[i].afterLectures} · ${_extraBreaks[i].durationMinutes} min'),
                        trailing: IconButton(
                          icon: const Icon(Icons.close, size: 18, color: Colors.red),
                          onPressed: () => setState(() => _extraBreaks.removeAt(i)),
                        ),
                      ),
                    const Divider(),
                    TextField(
                      controller: _newBreakLabelCtrl,
                      decoration: const InputDecoration(labelText: 'Break name', border: OutlineInputBorder(), isDense: true),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: DropdownButtonFormField<int>(
                            initialValue: _newBreakAfter,
                            decoration: const InputDecoration(labelText: 'After slot', border: OutlineInputBorder(), isDense: true),
                            items: List.generate(12, (i) => i + 1).map((n) => DropdownMenuItem(value: n, child: Text('After slot $n'))).toList(),
                            onChanged: (v) => setState(() => _newBreakAfter = v ?? _newBreakAfter),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: DropdownButtonFormField<int>(
                            initialValue: _newBreakMinutes,
                            decoration: const InputDecoration(labelText: 'Duration', border: OutlineInputBorder(), isDense: true),
                            items: [5, 10, 15, 20, 30, 45, 60].map((d) => DropdownMenuItem(value: d, child: Text('$d mins'))).toList(),
                            onChanged: (v) => setState(() => _newBreakMinutes = v ?? _newBreakMinutes),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.add),
                        label: const Text('Add Break'),
                        onPressed: () {
                          final clash = _extraBreaks.any((b) => b.afterLectures == _newBreakAfter) ||
                              (_break1Enabled && _break1AfterLectures == _newBreakAfter) ||
                              (_break2Enabled && _break2AfterLectures == _newBreakAfter);
                          if (clash) {
                            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('A break already exists after that slot.')));
                            return;
                          }
                          setState(() => _extraBreaks.add(BreakRule(
                                afterLectures: _newBreakAfter,
                                durationMinutes: _newBreakMinutes,
                                label: _newBreakLabelCtrl.text.trim().isEmpty ? 'Break' : _newBreakLabelCtrl.text.trim(),
                              )));
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),

            // ── WORKING DAYS ────────────────────────────────────────────────
            Card(
              elevation: 2,
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Working Days', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8.0,
                      runSpacing: 4.0,
                      children: _allDays.map((day) {
                        final isSelected = _selectedDays.contains(day);
                        return FilterChip(
                          label: Text(day),
                          selected: isSelected,
                          selectedColor: AppColors.primary,
                          labelStyle: TextStyle(color: isSelected ? Colors.white : Colors.black87),
                          onSelected: (val) {
                            setState(() {
                              if (val) {
                                _selectedDays.add(day);
                              } else {
                                if (_selectedDays.length > 1) _selectedDays.remove(day);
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
            const SizedBox(height: 24),

            // ── LIVE WALL-CLOCK TIME INTERVAL PREVIEW ───────────────────────
            Card(
              elevation: 2,
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('Live Slot Preview', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(color: Colors.blue.shade50, borderRadius: BorderRadius.circular(4)),
                          child: Text(
                            '${previewSlots.where((s) => !s.isBreak).length} Lectures + ${previewSlots.where((s) => s.isBreak).length} Breaks',
                            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.blue),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    ListView.separated(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: previewSlots.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 6),
                      itemBuilder: (context, index) {
                        final slot = previewSlots[index];
                        Color cardColor = slot.isBreak ? Colors.orange.shade50 : Colors.blue.shade50;
                        Color textColor = slot.isBreak ? Colors.orange.shade900 : AppColors.primary;

                        return Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          decoration: BoxDecoration(
                            color: cardColor,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: textColor.withValues(alpha: 0.3)),
                          ),
                          child: Row(
                            children: [
                              CircleAvatar(
                                radius: 14,
                                backgroundColor: textColor,
                                child: Text(
                                  slot.isBreak ? 'B' : '${slot.lectureNumber}',
                                  style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      slot.isBreak ? (slot.label.isNotEmpty ? slot.label : 'Break') : 'Lecture ${slot.lectureNumber}',
                                      style: TextStyle(fontWeight: FontWeight.bold, color: textColor, fontSize: 13),
                                    ),
                                    Text(
                                      '${slot.startTime} – ${slot.endTime}',
                                      style: TextStyle(fontSize: 12, color: Colors.grey.shade800),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),

            const SizedBox(height: 24),

            // ── READ-ONLY PREVIEW OF THE GENERATED DAY STRUCTURE ────────────
            ...[
              Card(
                elevation: 2,
                child: Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Resulting Daily Schedule', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                      const SizedBox(height: 12),
                      ListView.separated(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        itemCount: actualSlots.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 6),
                        itemBuilder: (context, index) {
                          final slot = actualSlots[index];
                          Color cardColor = slot.isBreak ? Colors.orange.shade50 : Colors.blue.shade50;
                          Color textColor = slot.isBreak ? Colors.orange.shade900 : AppColors.primary;

                          return Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                            decoration: BoxDecoration(
                              color: cardColor,
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: textColor.withValues(alpha: 0.3)),
                            ),
                            child: Row(
                              children: [
                                CircleAvatar(
                                  radius: 14,
                                  backgroundColor: textColor,
                                  child: Text(
                                    slot.isBreak ? 'B' : '${slot.lectureNumber}',
                                    style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    '${slot.startTime} – ${slot.endTime}',
                                    style: TextStyle(fontWeight: FontWeight.bold, color: textColor, fontSize: 13),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ),
            ],

            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: ElevatedButton.icon(
                icon: const Icon(Icons.save),
                label: const Text('Save Schedule Configuration', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                style: ElevatedButton.styleFrom(backgroundColor: AppColors.primary, foregroundColor: Colors.white),
                onPressed: _isSaving ? null : _saveConfig,
              ),
            ),
          ],
        ),
      ),
    );
  }
}