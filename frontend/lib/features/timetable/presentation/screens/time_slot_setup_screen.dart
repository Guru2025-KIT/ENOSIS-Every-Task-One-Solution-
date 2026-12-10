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
  // A lab is 2 consecutive lecture slots (50 x 2 = 100). Keep it a multiple of the lecture length.
  int _labDurationMinutes = 100;

  // ONE dynamic list of breaks. Any number, any name, any position.
  // Each break is inserted after the N-th lecture of the day.
  final List<BreakRule> _breaks = [
    const BreakRule(afterLectures: 2, durationMinutes: 15, label: 'Short Break'),
    const BreakRule(afterLectures: 5, durationMinutes: 30, label: 'Lunch Break'),
  ];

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
        setState(() {});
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

    // Merge old-style Break 1 / Break 2 and the extra breaks into ONE list.
    final merged = <BreakRule>[];
    if (config.break1Enabled) {
      merged.add(BreakRule(
        afterLectures: config.break1AfterLectures,
        durationMinutes: config.break1DurationMinutes,
        label: 'Short Break',
      ));
    }
    if (config.break2Enabled) {
      merged.add(BreakRule(
        afterLectures: config.break2AfterLectures,
        durationMinutes: config.break2DurationMinutes,
        label: 'Lunch Break',
      ));
    }
    merged.addAll(config.extraBreaks);
    merged.sort((a, b) => a.afterLectures.compareTo(b.afterLectures));
    _breaks
      ..clear()
      ..addAll(merged);

    _selectedDays.clear();
    _selectedDays.addAll(config.dayNames);
  }

  String _formatTimeOfDay(TimeOfDay time) {
    final hour = time.hourOfPeriod == 0 ? 12 : time.hourOfPeriod;
    final minute = time.minute.toString().padLeft(2, '0');
    final period = time.period == DayPeriod.am ? 'AM' : 'PM';
    return '${hour.toString().padLeft(2, '0')}:$minute $period';
  }

  String _hm(TimeOfDay t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  bool _isLunch(BreakRule b) => b.label.toLowerCase().contains('lunch');

  ScheduleConfigModel _makeConfig(int periods) {
    final lec = int.tryParse(_lectureDurationController.text) ?? _lectureDurationMinutes;
    final lab = int.tryParse(_labDurationController.text) ?? _labDurationMinutes;
    final days = _selectedDays.isNotEmpty
        ? _selectedDays.toList()
        : ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
    return ScheduleConfigModel(
      workingDays: days.length,
      dayNames: days,
      periodsPerDay: periods,
      periodDurationMinutes: lec,
      lectureDurationMinutes: lec,
      labDurationMinutes: lab,
      tutorialDurationMinutes: lec,
      startTime: _hm(_collegeStartTime),
      endTime: _hm(_collegeEndTime),
      // The old fixed Break 1 / Break 2 are switched off: everything lives in extraBreaks now.
      break1Enabled: false,
      break2Enabled: false,
      breakSlots: const [],
      breakLabels: const {},
      extraBreaks: List.of(_breaks),
    );
  }

  /// Config reflecting the current screen inputs (used for preview and save).
  ScheduleConfigModel _draftConfig() {
    final tmp = _makeConfig(8);
    final periods = tmp.buildTimeSlots().where((x) => !x.isBreak).length.clamp(1, 20);
    return _makeConfig(periods);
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

  Future<void> _showBreakDialog({int? index}) async {
    final existing = index == null ? null : _breaks[index];
    final nameCtrl = TextEditingController(text: existing?.label ?? 'Break');
    final minCtrl = TextEditingController(text: (existing?.durationMinutes ?? 15).toString());
    int after = existing?.afterLectures ?? 3;
    bool isLunch = existing != null && _isLunch(existing);
    String? error;

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setD) {
            return AlertDialog(
              title: Text(existing == null ? 'Add Break' : 'Edit Break'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: nameCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Break name',
                        hintText: 'e.g. Tea Break, Lunch, Prayer',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<int>(
                      initialValue: after,
                      decoration: const InputDecoration(
                        labelText: 'Place the break after lecture',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      items: List.generate(12, (i) => i + 1)
                          .map((n) => DropdownMenuItem(value: n, child: Text('After lecture $n')))
                          .toList(),
                      onChanged: (v) => setD(() => after = v ?? after),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: minCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'Duration (minutes)',
                        suffixText: 'min',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('This is the lunch break', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                      subtitle: const Text('Used by rules like "no theory after lunch".', style: TextStyle(fontSize: 11)),
                      value: isLunch,
                      activeThumbColor: AppColors.primary,
                      onChanged: (v) => setD(() {
                        isLunch = v;
                        if (v && !nameCtrl.text.toLowerCase().contains('lunch')) {
                          nameCtrl.text = 'Lunch Break';
                        }
                      }),
                    ),
                    if (error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(error!, style: const TextStyle(color: Colors.red, fontSize: 12)),
                      ),
                  ],
                ),
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(backgroundColor: AppColors.primary, foregroundColor: Colors.white),
                  onPressed: () {
                    final mins = int.tryParse(minCtrl.text.trim());
                    if (mins == null || mins < 5 || mins > 120) {
                      setD(() => error = 'Duration must be between 5 and 120 minutes.');
                      return;
                    }
                    for (int i = 0; i < _breaks.length; i++) {
                      if (i != index && _breaks[i].afterLectures == after) {
                        setD(() => error = 'Another break already exists after lecture $after.');
                        return;
                      }
                    }
                    var label = nameCtrl.text.trim();
                    if (label.isEmpty) label = isLunch ? 'Lunch Break' : 'Break';
                    if (isLunch && !label.toLowerCase().contains('lunch')) label = '$label (Lunch)';

                    final rule = BreakRule(afterLectures: after, durationMinutes: mins, label: label);
                    setState(() {
                      if (index == null) {
                        _breaks.add(rule);
                      } else {
                        _breaks[index] = rule;
                      }
                      _breaks.sort((a, b) => a.afterLectures.compareTo(b.afterLectures));
                    });
                    Navigator.pop(ctx);
                  },
                  child: Text(existing == null ? 'Add' : 'Save'),
                ),
              ],
            );
          },
        );
      },
    );

    nameCtrl.dispose();
    minCtrl.dispose();
  }

  void _resetBreaksToDefault() {
    setState(() {
      _breaks
        ..clear()
        ..addAll(const [
          BreakRule(afterLectures: 2, durationMinutes: 15, label: 'Short Break'),
          BreakRule(afterLectures: 5, durationMinutes: 30, label: 'Lunch Break'),
        ]);
    });
  }

  Widget _buildBreaksCard(List<TimeSlot> previewSlots) {
    final placed = previewSlots.where((s) => s.isBreak).length;
    final ignored = _breaks.length - placed;

    return Card(
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('Breaks (add, edit or remove any)',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                ),
                TextButton(onPressed: _resetBreaksToDefault, child: const Text('Reset', style: TextStyle(fontSize: 12))),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Each break is placed after the chosen lecture. Lectures and labs are never placed across a break.',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
            ),
            const SizedBox(height: 12),
            if (_breaks.isEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: Colors.grey.shade100, borderRadius: BorderRadius.circular(8)),
                child: const Text('No breaks. Lectures will run back-to-back all day.', style: TextStyle(fontSize: 12)),
              ),
            for (int i = 0; i < _breaks.length; i++)
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                decoration: BoxDecoration(
                  color: _isLunch(_breaks[i]) ? Colors.orange.shade50 : Colors.amber.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: _isLunch(_breaks[i]) ? Colors.orange.shade300 : Colors.amber.shade300),
                ),
                child: ListTile(
                  dense: true,
                  leading: Icon(
                    _isLunch(_breaks[i]) ? Icons.restaurant_outlined : Icons.free_breakfast_outlined,
                    color: Colors.orange.shade800,
                  ),
                  title: Text(_breaks[i].label, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                  subtitle: Text('After lecture ${_breaks[i].afterLectures} · ${_breaks[i].durationMinutes} min',
                      style: const TextStyle(fontSize: 12)),
                  onTap: () => _showBreakDialog(index: i),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.edit_outlined, size: 18),
                        tooltip: 'Edit',
                        onPressed: () => _showBreakDialog(index: i),
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete_outline, size: 18, color: Colors.red),
                        tooltip: 'Remove',
                        onPressed: () => setState(() => _breaks.removeAt(i)),
                      ),
                    ],
                  ),
                ),
              ),
            if (ignored > 0)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  '$ignored break(s) fall outside the college hours and are ignored. Move them earlier or extend the end time.',
                  style: TextStyle(fontSize: 12, color: Colors.orange.shade900),
                ),
              ),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.add),
                label: const Text('Add Break'),
                onPressed: () => _showBreakDialog(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final provider = context.watch<TimetableProvider>();
    final actualSlots = provider.timeSlots;

    // Live preview based on current UI inputs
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
                        Text('Global College Timings',
                            style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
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

            // ── LECTURE & LAB DURATIONS ─────────────────────────────────────
            Card(
              elevation: 2,
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Session Durations',
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: TextFormField(
                            controller: _lectureDurationController,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                                labelText: 'Lecture (mins)', border: OutlineInputBorder(), prefixIcon: Icon(Icons.menu_book, size: 20)),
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
                            decoration: const InputDecoration(
                                labelText: 'Lab (mins)', border: OutlineInputBorder(), prefixIcon: Icon(Icons.science, size: 20)),
                            onChanged: (val) {
                              final v = int.tryParse(val);
                              if (v != null && v > 0) setState(() => _labDurationMinutes = v);
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Tip: set Lab = 2 x Lecture so a practical is exactly 2 consecutive periods.',
                            style: TextStyle(fontSize: 11, color: Colors.grey.shade700),
                          ),
                        ),
                        TextButton(
                          onPressed: () {
                            final lec = int.tryParse(_lectureDurationController.text) ?? _lectureDurationMinutes;
                            setState(() {
                              _labDurationMinutes = lec * 2;
                              _labDurationController.text = (lec * 2).toString();
                            });
                          },
                          child: const Text('Set Lab = 2 x Lecture', style: TextStyle(fontSize: 11)),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),

            // ── DYNAMIC BREAKS ──────────────────────────────────────────────
            _buildBreaksCard(previewSlots),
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

            // ── SAVED DAY STRUCTURE (what the solver will actually use) ─────
            Card(
              elevation: 2,
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Saved Daily Schedule (used by the solver)',
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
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