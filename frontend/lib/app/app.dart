import 'package:flutter/material.dart';
import '../core/theme/app_theme.dart';
import '../features/auth/presentation/screens/login_screen.dart';
import '../features/auth/presentation/screens/signup_screen.dart';
import '../features/auth/presentation/screens/splash_screen.dart';
import '../features/dashboard/presentation/screens/main_shell.dart';

/// Root widget of ENOSIS.
class EnosisApp extends StatelessWidget {
  const EnosisApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ENOSIS',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightTheme,
      onGenerateRoute: (settings) {
        if (settings.name == '/login') {
          return MaterialPageRoute(
            settings: settings,
            builder: (_) => const LoginScreen(),
          );
        }
        if (settings.name == '/signup') {
          return MaterialPageRoute(
            settings: settings,
            builder: (_) => const SignUpScreen(),
          );
        }
        if (settings.name == '/dashboard') {
          return MaterialPageRoute(
            settings: settings,
            builder: (_) => const MainShell(),
          );
        }
        return MaterialPageRoute(
          settings: settings,
          builder: (_) => const SplashScreen(),
        );
      },
    );
  }
}

