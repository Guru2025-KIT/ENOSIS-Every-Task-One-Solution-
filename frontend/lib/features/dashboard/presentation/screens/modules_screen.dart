import 'package:flutter/material.dart';
import '../../../../core/auth/auth_session.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../../../core/utils/responsive.dart';
import '../../../ai_assistant/presentation/screens/ai_assistant_screen.dart';
import '../../../career/presentation/screens/career_advancement_screen.dart';
import '../../../copo/presentation/screens/copo_attainment_screen.dart';
import '../../../copo/presentation/screens/copo_mapping_screen.dart';
import '../../../defaulter_letters/presentation/screens/defaulter_letters_screen.dart';
import '../../../faculty_insights/presentation/screens/faculty_insights_screen.dart';
import '../../../timetable/presentation/screens/generate_timetable_screen.dart';
import '../../../timetable/presentation/screens/timetable_display_screen.dart';
import '../../../timetable/presentation/screens/timetable_hub_screen.dart';
import '../../../todo/presentation/screens/my_day_screen.dart';

class ModuleItem {
  final IconData icon;
  final String label;
  final String? subtitle;
  const ModuleItem({
    required this.icon,
    required this.label,
    this.subtitle,
  });
}

class ModulesScreen extends StatelessWidget {
  const ModulesScreen({super.key});

  void _handleModuleTap(BuildContext context, String label) {
    switch (label) {
      case 'Faculty Insights':
      case 'Student Learning Intelligence':
        Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const FacultyInsightsScreen()),
        );
        break;
      case 'Reports':
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => const CopoMappingScreen(),
          ),
        );
        break;
      case 'To-Do List':
        Navigator.of(context).push(MaterialPageRoute(builder: (_) => const MyDayScreen()));
        break;
      case 'AI Assistant':
        Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AiAssistantScreen()));
        break;
      case 'Timetable':
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => AuthSession.canAccessTimetableGeneration
              ? const TimetableHubScreen()
              : const TimetableDisplayScreen(),
        ));
        break;
      case 'Generate Timetable':
        if (AuthSession.canAccessTimetableGeneration) {
          Navigator.of(context).push(MaterialPageRoute(builder: (_) => const GenerateTimetableScreen()));
        } else {
          Navigator.of(context).push(MaterialPageRoute(builder: (_) => const TimetableDisplayScreen()));
        }
        break;
      case 'Career Adv.':
      case 'Career Advancement':
        Navigator.of(context).push(MaterialPageRoute(builder: (_) => const CareerAdvancementScreen()));
        break;
      case 'Defaulter Letters':
        Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DefaulterLettersScreen()));
        break;
      case 'CO-PO Mapping':
        Navigator.of(context).push(MaterialPageRoute(builder: (_) => const CopoMappingScreen()));
        break;
      default:
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$label navigation selected.')),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final quickAccessItems = [
      const ModuleItem(
        icon: Icons.track_changes_outlined,
        label: 'CO-PO Mapping',
        subtitle: 'Attainment & matrices',
      ),
      const ModuleItem(
        icon: Icons.tune_outlined,
        label: 'My Constraints',
        subtitle: 'Preferences & leaves',
      ),
      const ModuleItem(
        icon: Icons.calendar_month_outlined,
        label: 'Timetable',
        subtitle: 'Weekly faculty schedule',
      ),
      const ModuleItem(
        icon: Icons.checklist_outlined,
        label: 'To-Do List',
        subtitle: 'Tasks & reminders',
      ),
      const ModuleItem(
        icon: Icons.assessment_outlined,
        label: 'Reports',
        subtitle: 'Analytics & summaries',
      ),
      const ModuleItem(
        icon: Icons.psychology_outlined,
        label: 'Faculty Insights',
        subtitle: 'Student Learning Intelligence',
      ),
      const ModuleItem(
        icon: Icons.mail_outline,
        label: 'Defaulter Letters',
        subtitle: 'Attendance letters to parents',
      ),
      const ModuleItem(
        icon: Icons.workspace_premium_outlined,
        label: 'Career Advancement',
        subtitle: 'Track your professional growth',
      ),
      if (AuthSession.canAccessTimetableGeneration)
        const ModuleItem(
          icon: Icons.auto_awesome_outlined,
          label: 'Generate Timetable',
          subtitle: 'Automated schedule engine',
        ),
    ];

    final isMobile = Responsive.isMobile(context);

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: const Text('Modules'),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          child: ResponsiveCenter(
            maxWidth: Responsive.maxWideContentWidth,
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Modules & Features', style: AppTypography.h2),
                const SizedBox(height: 6),
                Text(
                  'Select a feature below to access management tools, reports, and reminders.',
                  style: AppTypography.bodySecondary,
                ),
                const SizedBox(height: 24),
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: isMobile ? 2 : 4, // 2 columns on mobile, 4 columns on laptop/web
                    mainAxisSpacing: 16,
                    crossAxisSpacing: 16,
                    childAspectRatio: 0.95,
                  ),
                  itemCount: quickAccessItems.length,
                  itemBuilder: (context, index) {
                    final item = quickAccessItems[index];
                    return _ModuleCard(
                      icon: item.icon,
                      label: item.label,
                      onTap: () => _handleModuleTap(context, item.label),
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ModuleCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _ModuleCard({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 0,
      color: AppColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: AppColors.border),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: AppColors.primary.withValues(alpha: 0.08),
                shape: BoxShape.circle,
              ),
              child: Icon(icon, color: AppColors.primary, size: 28),
            ),
            const SizedBox(height: 12),
            Text(
              label,
              style: AppTypography.bodyMedium.copyWith(
                fontWeight: FontWeight.w600,
                color: AppColors.textPrimary,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}
