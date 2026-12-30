import 'package:flutter/material.dart';
import '../../../defaulter_letters/presentation/screens/defaulter_letters_screen.dart';
import '../../../../core/auth/auth_session.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../core/utils/responsive.dart';
import '../../../ai_assistant/presentation/screens/ai_assistant_screen.dart';
import '../../../career/presentation/screens/career_advancement_screen.dart';
import '../../../copo/presentation/screens/copo_mapping_screen.dart';
import '../../../faculty_insights/presentation/screens/faculty_insights_screen.dart';
import '../../../notifications/presentation/screens/notifications_screen.dart';
import '../../../profile/presentation/screens/profile_screen.dart';
import '../../../timetable/presentation/screens/generate_timetable_screen.dart';
import '../../../timetable/presentation/screens/timetable_display_screen.dart';
import '../../../timetable/presentation/screens/timetable_hub_screen.dart';
import '../../../todo/presentation/screens/my_day_screen.dart';
import 'package:provider/provider.dart';
import '../providers/dashboard_provider.dart';
import '../../../faculty_insights/presentation/providers/sli_pre_provider.dart';
import '../../../faculty_insights/presentation/providers/sli_mid_provider.dart';
import '../../../faculty_insights/presentation/providers/sli_end_provider.dart';
import '../../../timetable/providers/timetable_provider.dart';
import 'dashboard_screen.dart';

/// The main navigation shell for ENOSIS.
///
/// Features:
/// - Desktop: Deep navy top header navbar with outline icons, orange active indicators,
///   AI Assistant pill, and Quick Action buttons.
/// - Mobile: Compact ENOSIS header + immediate horizontal scrollable module navigation bar
///   (Home, Timetable, CO-PO, To-Do, Reports, Faculty Insights, Notifications, Profile)
///   plus docked bottom navigation.
class MainShell extends StatefulWidget {
  const MainShell({super.key});

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> {
  int _currentIndex = 0;
  bool _defaulterOpened = false; // the letters screen is built on first visit, then kept (uploaded sheet stays)

  // Tabs for the main layout stack (indexed 0 to 6)
  List<Widget> get _tabs => [
    DashboardScreen(onNavigateTab: _setTabIndex), // 0: Home
    AuthSession.canAccessTimetableGeneration
        ? const TimetableHubScreen()
        : const TimetableDisplayScreen(),          // 1: Timetable
    const CopoMappingScreen(),                     // 2: CO-PO Mapping
    const CareerAdvancementScreen(),               // 3: Career Advancement
    const MyDayScreen(),                           // 4: To-Do List
    const FacultyInsightsScreen(),                 // 5: Faculty Insights (ML)
    const ProfileScreen(),                         // 6: Profile
    _defaulterOpened
        ? const DefaulterLettersScreen()
        : const SizedBox.shrink(),                 // 7: Defaulter Letters
  ];

  void _setTabIndex(int index) {
    if (index >= 0 && index < _tabs.length) {
      setState(() {
        _currentIndex = index;
        if (index == 7) _defaulterOpened = true;
      });
      if (index == 0) {
        try {
          context.read<DashboardProvider>().loadDashboard();
        } catch (_) {}
      } else if (index == 1) {
        try {
          context.read<TimetableProvider>().fetchPublishedTimetable();
        } catch (_) {}
      } else if (index == 5) {
        try {
          context.read<SliPreProvider>().fetchTeachingContexts();
          context.read<SliMidProvider>().fetchTeachingContexts();
          context.read<SliEndProvider>().fetchTeachingContexts();
        } catch (_) {}
      }
    }
  }

  void _openQuickActions() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) {
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 44,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 20),
                  decoration: BoxDecoration(
                    color: AppColors.border,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: Row(
                    children: [
                      Text(
                        'Quick Actions',
                        style: AppTypography.h3
                            .copyWith(fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppColors.primarySoft,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.smart_toy_outlined,
                        color: AppColors.primary),
                  ),
                  title: Text('Ask ENOSIS AI Assistant',
                      style: AppTypography.bodyMedium
                          .copyWith(fontWeight: FontWeight.w600)),
                  subtitle: Text('Get help with schedules, syllabus & tasks',
                      style: AppTypography.caption),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    Navigator.of(context).push(
                      MaterialPageRoute(
                          builder: (_) => const AiAssistantScreen()),
                    );
                  },
                ),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppColors.primarySoft,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.add_task_outlined,
                        color: AppColors.primary),
                  ),
                  title: Text('Add a Task to To-Do',
                      style: AppTypography.bodyMedium
                          .copyWith(fontWeight: FontWeight.w600)),
                  subtitle: Text('Create a quick reminder or checklist',
                      style: AppTypography.caption),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    _setTabIndex(4);
                  },
                ),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppColors.primarySoft,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.emoji_events_outlined,
                        color: AppColors.primary),
                  ),
                  title: Text('Career Advancement',
                      style: AppTypography.bodyMedium
                          .copyWith(fontWeight: FontWeight.w600)),
                  subtitle: Text('Add certificates, FDPs & achievements',
                      style: AppTypography.caption),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    _setTabIndex(3);
                  },
                ),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppColors.primarySoft,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.mail_outline,
                        color: AppColors.primary),
                  ),
                  title: Text('Defaulter Letters',
                      style: AppTypography.bodyMedium
                          .copyWith(fontWeight: FontWeight.w600)),
                  subtitle: Text('Attendance letters to parents from Excel',
                      style: AppTypography.caption),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    _setTabIndex(7);
                  },
                ),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppColors.primarySoft,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(
                      AuthSession.canAccessTimetableGeneration
                          ? Icons.auto_awesome_outlined
                          : Icons.calendar_month_outlined,
                      color: AppColors.primary,
                    ),
                  ),
                  title: Text(
                    AuthSession.canAccessTimetableGeneration ? 'Generate Timetable' : 'View Timetable',
                    style: AppTypography.bodyMedium.copyWith(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    AuthSession.canAccessTimetableGeneration
                        ? 'Run automated constraint schedule engine'
                        : 'View published classes & labs schedule',
                    style: AppTypography.caption,
                  ),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => AuthSession.canAccessTimetableGeneration
                            ? const GenerateTimetableScreen()
                            : const TimetableDisplayScreen(),
                      ),
                    );
                  },
                ),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: AppColors.primarySoft,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.assessment_outlined,
                        color: AppColors.primary),
                  ),
                  title: Text('View Academic Reports',
                      style: AppTypography.bodyMedium
                          .copyWith(fontWeight: FontWeight.w600)),
                  subtitle: Text('CO-PO attainment & analytics summaries',
                      style: AppTypography.caption),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    _setTabIndex(2);
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final isMobile = Responsive.isMobile(context);
    final userName = AuthSession.fullName ?? 'Rachana Patil';

    if (isMobile) {
      return Scaffold(
        backgroundColor: AppColors.background,
        appBar: PreferredSize(
          // + the status-bar inset: the header content sits inside a SafeArea, so without it the
          // bottom of the header (the module pills) spills over the page below.
          preferredSize: Size.fromHeight(104 + MediaQuery.of(context).padding.top),
          child: Material(
            color: AppColors.primary,
            elevation: 2,
            child: SafeArea(
              bottom: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Mobile Top Header (Logo + Title + Action Icons)
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Flexible(
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Image.asset(
                                'assets/branding/enosis_logo.png',
                                width: 26,
                                height: 26,
                                errorBuilder: (_, __, ___) => const Icon(
                                  Icons.school_outlined,
                                  color: Colors.white,
                                  size: 24,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                'ENOSIS',
                                style: AppTypography.h3.copyWith(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 1.2,
                                  fontSize: 15,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Row(
                          children: [
                            IconButton(
                              icon: const Icon(Icons.smart_toy_outlined,
                                  color: Colors.white, size: 20),
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                  minWidth: 32, minHeight: 32),
                              tooltip: 'AI Assistant',
                              onPressed: () {
                                Navigator.of(context).push(
                                  MaterialPageRoute(
                                      builder: (_) =>
                                          const AiAssistantScreen()),
                                );
                              },
                            ),
                            IconButton(
                              icon: const Icon(
                                  Icons.notifications_none_outlined,
                                  color: Colors.white,
                                  size: 20),
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                  minWidth: 32, minHeight: 32),
                              tooltip: 'Notifications',
                              onPressed: () {
                                Navigator.of(context).push(
                                  MaterialPageRoute(
                                      builder: (_) =>
                                          const NotificationsScreen()),
                                );
                              },
                            ),
                            const SizedBox(width: 4),
                            Material(
                              color: Colors.transparent,
                              child: InkWell(
                                onTap: () => _setTabIndex(6),
                                borderRadius: BorderRadius.circular(14),
                                child: CircleAvatar(
                                  radius: 13,
                                  backgroundColor: Colors.white24,
                                  child: Text(
                                    userName.isNotEmpty
                                        ? userName[0].toUpperCase()
                                        : 'F',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 11,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),

                  // Horizontal Scrollable Module Navigation Bar immediately under header
                  Container(
                    height: 40,
                    decoration: BoxDecoration(
                      color: AppColors.primaryDark.withValues(alpha: 0.4),
                      border: const Border(
                        top: BorderSide(color: Colors.white12, width: 0.8),
                      ),
                    ),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      child: Row(
                        children: [
                          _MobileNavPill(
                            icon: Icons.home_outlined,
                            label: 'Home',
                            isActive: _currentIndex == 0,
                            onTap: () => _setTabIndex(0),
                          ),
                          _MobileNavPill(
                            icon: Icons.calendar_today_outlined,
                            label: 'Timetable',
                            isActive: _currentIndex == 1,
                            onTap: () => _setTabIndex(1),
                          ),
                          _MobileNavPill(
                            icon: Icons.track_changes_outlined,
                            label: 'CO-PO',
                            isActive: _currentIndex == 2,
                            onTap: () => _setTabIndex(2),
                          ),
                          _MobileNavPill(
                            icon: Icons.emoji_events_outlined,
                            label: 'Career',
                            isActive: _currentIndex == 3,
                            onTap: () => _setTabIndex(3),
                          ),
                          _MobileNavPill(
                            icon: Icons.checklist_outlined,
                            label: 'To-Do',
                            isActive: _currentIndex == 4,
                            onTap: () => _setTabIndex(4),
                          ),
                          _MobileNavPill(
                            icon: Icons.psychology_outlined,
                            label: 'Faculty Insights',
                            isActive: _currentIndex == 5,
                            onTap: () => _setTabIndex(5),
                          ),
                          _MobileNavPill(
                            icon: Icons.mail_outline,
                            label: 'Defaulter Letters',
                            isActive: _currentIndex == 7,
                            onTap: () => _setTabIndex(7),
                          ),
                          _MobileNavPill(
                            icon: Icons.person_outline,
                            label: 'Profile',
                            isActive: _currentIndex == 6,
                            onTap: () => _setTabIndex(6),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        body: IndexedStack(index: _currentIndex, children: _tabs),
        bottomNavigationBar: Container(
          decoration: BoxDecoration(
            color: AppColors.surface,
            border: const Border(
              top: BorderSide(color: AppColors.border, width: 0.8),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.04),
                blurRadius: 8,
                offset: const Offset(0, -2),
              ),
            ],
          ),
          child: SafeArea(
            top: false,
            child: SizedBox(
              height: 56,
              child: Row(
                children: [
                  Expanded(
                    child: _NavIconButton(
                      icon: Icons.home_outlined,
                      activeIcon: Icons.home,
                      label: 'Home',
                      isActive: _currentIndex == 0,
                      onTap: () => _setTabIndex(0),
                    ),
                  ),
                  Expanded(
                    child: _NavIconButton(
                      icon: Icons.calendar_today_outlined,
                      activeIcon: Icons.calendar_today,
                      label: 'Timetable',
                      isActive: _currentIndex == 1,
                      onTap: () => _setTabIndex(1),
                    ),
                  ),
                  Expanded(
                    child: _NavIconButton(
                      icon: Icons.track_changes_outlined,
                      activeIcon: Icons.track_changes,
                      label: 'CO-PO',
                      isActive: _currentIndex == 2,
                      onTap: () => _setTabIndex(2),
                    ),
                  ),
                  Expanded(
                    child: _NavIconButton(
                      icon: Icons.emoji_events_outlined,
                      activeIcon: Icons.emoji_events,
                      label: 'Career',
                      isActive: _currentIndex == 3,
                      onTap: () => _setTabIndex(3),
                    ),
                  ),
                  Expanded(
                    child: _NavIconButton(
                      icon: Icons.checklist_outlined,
                      activeIcon: Icons.checklist,
                      label: 'To-Do',
                      isActive: _currentIndex == 4,
                      onTap: () => _setTabIndex(4),
                    ),
                  ),
                  Expanded(
                    child: _NavIconButton(
                      icon: Icons.psychology_outlined,
                      activeIcon: Icons.psychology,
                      label: 'Insights',
                      isActive: _currentIndex == 5,
                      onTap: () => _setTabIndex(5),
                    ),
                  ),
                  Expanded(
                    child: _NavIconButton(
                      icon: Icons.mail_outline,
                      activeIcon: Icons.mail,
                      label: 'Letters',
                      isActive: _currentIndex == 7,
                      onTap: () => _setTabIndex(7),
                    ),
                  ),
                  Expanded(
                    child: _NavIconButton(
                      icon: Icons.person_outline,
                      activeIcon: Icons.person,
                      label: 'Profile',
                      isActive: _currentIndex == 6,
                      onTap: () => _setTabIndex(6),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        floatingActionButton: FloatingActionButton(
          heroTag: 'main_shell_mobile_fab',
          backgroundColor: AppColors.secondary,
          foregroundColor: Colors.white,
          elevation: 4,
          onPressed: _openQuickActions,
          tooltip: 'Quick Actions',
          child: const Icon(Icons.add, size: 28),
        ),
        floatingActionButtonLocation: _currentIndex == 2
            ? const _AboveWorkbenchFabLocation()
            : FloatingActionButtonLocation.endFloat,
      );
    }

    // Professional Top Navigation Bar for Desktop & Laptop
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: PreferredSize(
        preferredSize: Size.fromHeight(64 + MediaQuery.of(context).padding.top),
        child: Material(
          color: AppColors.primary,
          elevation: 2,
          shadowColor: Colors.black.withValues(alpha: 0.2),
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  // Brand Logo & Portal Name
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: () => _setTabIndex(0),
                      borderRadius: BorderRadius.circular(8),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 6),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Image.asset(
                              'assets/branding/enosis_logo.png',
                              width: 32,
                              height: 32,
                              errorBuilder: (_, __, ___) => const Icon(
                                Icons.school_outlined,
                                color: Colors.white,
                                size: 28,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  'ENOSIS',
                                  style: AppTypography.h3.copyWith(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: 1.5,
                                    fontSize: 16,
                                  ),
                                ),
                                Text(
                                  'FACULTY PORTAL',
                                  style: AppTypography.overline.copyWith(
                                    color: AppColors.secondary,
                                    fontWeight: FontWeight.w700,
                                    fontSize: 8.5,
                                    letterSpacing: 1.2,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),

                  const SizedBox(width: 16),

                  // Horizontal Nav Tabs
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          _WebTabButton(
                            icon: Icons.home_outlined,
                            label: 'Home',
                            isActive: _currentIndex == 0,
                            onTap: () => _setTabIndex(0),
                          ),
                          _WebTabButton(
                            icon: Icons.calendar_today_outlined,
                            label: 'Timetable',
                            isActive: _currentIndex == 1,
                            onTap: () => _setTabIndex(1),
                          ),
                          _WebTabButton(
                            icon: Icons.track_changes_outlined,
                            label: 'CO-PO',
                            isActive: _currentIndex == 2,
                            onTap: () => _setTabIndex(2),
                          ),
                          _WebTabButton(
                            icon: Icons.emoji_events_outlined,
                            label: 'Career Advancement',
                            isActive: _currentIndex == 3,
                            onTap: () => _setTabIndex(3),
                          ),
                          _WebTabButton(
                            icon: Icons.checklist_outlined,
                            label: 'To-Do',
                            isActive: _currentIndex == 4,
                            onTap: () => _setTabIndex(4),
                          ),
                          _WebTabButton(
                            icon: Icons.psychology_outlined,
                            label: 'Faculty Insights',
                            isActive: _currentIndex == 5,
                            onTap: () => _setTabIndex(5),
                          ),
                          _WebTabButton(
                            icon: Icons.mail_outline,
                            label: 'Defaulter Letters',
                            isActive: _currentIndex == 7,
                            onTap: () => _setTabIndex(7),
                          ),
                          _WebTabButton(
                            icon: Icons.person_outline,
                            label: 'Profile',
                            isActive: _currentIndex == 6,
                            onTap: () => _setTabIndex(6),
                          ),
                        ],
                      ),
                    ),
                  ),

                  const SizedBox(width: 12),

                  // Right Side Actions: Admin Console + AI Assistant + Quick Action + Profile Chip
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // AI Assistant Button
                      Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () {
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                  builder: (_) => const AiAssistantScreen()),
                            );
                          },
                          borderRadius: BorderRadius.circular(20),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 6),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.08),
                              border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.24)),
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.smart_toy_outlined,
                                    size: 16, color: AppColors.secondary),
                                const SizedBox(width: 6),
                                Text(
                                  'AI Assistant',
                                  style: AppTypography.bodyMedium.copyWith(
                                    color: Colors.white,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),

                      const SizedBox(width: 10),

                      // Quick Action '+' Circle Button
                      Tooltip(
                        message: 'Quick Actions',
                        child: Material(
                          color: AppColors.secondary,
                          shape: const CircleBorder(),
                          child: InkWell(
                            onTap: _openQuickActions,
                            customBorder: const CircleBorder(),
                            child: const Padding(
                              padding: EdgeInsets.all(7),
                              child: Icon(Icons.add,
                                  color: Colors.white, size: 18),
                            ),
                          ),
                        ),
                      ),

                      const SizedBox(width: 10),

                      // User Profile Avatar Shortcut
                      Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () => _setTabIndex(6),
                          borderRadius: BorderRadius.circular(20),
                          child: CircleAvatar(
                            radius: 16,
                            backgroundColor: Colors.white24,
                            child: Text(
                              userName.isNotEmpty
                                  ? userName[0].toUpperCase()
                                  : 'F',
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      body: IndexedStack(index: _currentIndex, children: _tabs),
    );
  }
}

class _MobileNavPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool isActive;
  final VoidCallback onTap;

  const _MobileNavPill({
    required this.icon,
    required this.label,
    required this.isActive,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Material(
        color: isActive ? AppColors.secondary : Colors.transparent,
        borderRadius: BorderRadius.circular(20),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(20),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: isActive
                  ? null
                  : Border.all(color: Colors.white24, width: 0.8),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 14,
                  color: isActive ? Colors.white : Colors.white70,
                ),
                const SizedBox(width: 5),
                Text(
                  label,
                  style: TextStyle(
                    color: isActive ? Colors.white : Colors.white70,
                    fontWeight: isActive ? FontWeight.bold : FontWeight.w500,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _WebTabButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool isActive;
  final VoidCallback onTap;

  const _WebTabButton({
    required this.icon,
    required this.label,
    required this.isActive,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        hoverColor: Colors.white.withValues(alpha: 0.08),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 16),
          decoration: BoxDecoration(
            border: isActive
                ? const Border(
                    bottom: BorderSide(color: AppColors.secondary, width: 3.5),
                  )
                : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 16,
                color: isActive ? Colors.white : Colors.white60,
              ),
              const SizedBox(width: 5),
              Text(
                label,
                style: AppTypography.bodyMedium.copyWith(
                  color: isActive ? Colors.white : Colors.white70,
                  fontWeight: isActive ? FontWeight.w700 : FontWeight.w500,
                  fontSize: 13,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NavIconButton extends StatelessWidget {
  final IconData icon;
  final IconData activeIcon;
  final String label;
  final bool isActive;
  final VoidCallback onTap;

  const _NavIconButton({
    required this.icon,
    required this.activeIcon,
    required this.label,
    required this.isActive,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final color = isActive ? AppColors.secondary : AppColors.textTertiary;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(isActive ? activeIcon : icon, color: color, size: 20),
              const SizedBox(height: 2),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: color,
                  fontSize: 9.5,
                  fontWeight: isActive ? FontWeight.w700 : FontWeight.w500,
                  letterSpacing: -0.2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Custom FAB location that floats cleanly above the nested CO-PO Workbench
/// bottom navigation bar so it never overlaps or blocks the workflow buttons.
class _AboveWorkbenchFabLocation extends FloatingActionButtonLocation {
  const _AboveWorkbenchFabLocation();

  @override
  Offset getOffset(ScaffoldPrelayoutGeometry scaffoldGeometry) {
    final Offset base =
        FloatingActionButtonLocation.endFloat.getOffset(scaffoldGeometry);
    return Offset(base.dx, base.dy - 68.0);
  }
}
