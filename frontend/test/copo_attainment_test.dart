import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:enosis/features/copo/data/copo_repository.dart';
import 'package:enosis/features/copo/data/copo_spreadsheet_service.dart';
import 'package:enosis/features/copo/presentation/screens/copo_workbench_screen.dart';
import 'package:enosis/core/theme/app_theme.dart';

void main() {
  Widget createTestWidget(
      {required Widget child, Size size = const Size(1280, 800)}) {
    return MaterialApp(
      theme: AppTheme.lightTheme,
      home: MediaQuery(
        data: MediaQueryData(size: size),
        child: child,
      ),
    );
  }

  setUp(() {
    CopoRepository().initializeWithSampleData();
  });

  group('CO-PO Attainment Calculation & DBE Logic Tests', () {
    test('40/60/80 Rule level mapping', () {
      expect(CopoRepository.mapPercentageToLevel(85.0).$1, 3);
      expect(CopoRepository.mapPercentageToLevel(70.0).$1, 2);
      expect(CopoRepository.mapPercentageToLevel(50.0).$1, 1);
      expect(CopoRepository.mapPercentageToLevel(30.0).$1, 0);
    });

    test('calculateExamStats threshold computation', () {
      // 10 students, max 10 marks (>=5.0 is 50%, >=5.5 is 55%)
      final scores = [9.0, 8.5, 7.0, 6.0, 5.5, 5.0, 4.0, 3.0, 8.0, null];
      final stats = CopoRepository.calculateExamStats(scores, 10.0, 10);

      expect(stats.attemptedCount, 9);
      expect(stats.attemptedPercentage, 90.0);
      // scoring >= 5.0: 9, 8.5, 7, 6, 5.5, 5, 8 -> 7 students
      expect(stats.scoring50Count, 7);
      expect(stats.attainmentLevel, 2); // 77.8% -> Level 2 (61-80%)
    });

    test('calculateLocalReport generates complete 8-step report', () {
      final repo = CopoRepository();
      repo.initializeWithSampleData();
      final report = repo.calculateLocalReport();

      expect(report.coAttainments.length, 5);
      expect(report.poAttainments.length, 14);

      // Verify each CO has direct, indirect, final attainment
      for (final co in report.coAttainments) {
        expect(co.directAttainment, greaterThan(0.0));
        expect(co.indirectAttainment, greaterThan(0.0));
        expect(co.finalAttainment, greaterThan(0.0));
        expect(co.remark, isIn(['Attained', 'Not Attained']));
      }

      // Verify PO column names and weighted attainment
      expect(report.poAttainments.first.poName, 'PO1');
      expect(report.poAttainments.last.poName, 'PSO2');
      expect(report.overallCourseAttainment, greaterThan(0.0));
    });
  });

  group('CO-PO Spreadsheet Parsing Tests', () {
    test('parseFileBytes extracts CSV single marks', () {
      const csvText = 'Sr.No,Roll No,Student Name,Marks\n'
          '1,CS001,Aarav Sharma,8.5\n'
          '2,CS002,Aditi Patel,7.0\n'
          '3,CS003,Ananya Iyer,9.0\n';
      final bytes = Uint8List.fromList(utf8.encode(csvText));

      final result =
          CopoSpreadsheetService.parseFileBytes(bytes, 'ise1_marks.csv');
      expect(result.totalRows, 3);
      expect(result.rows[0].rollNo, 'CS001');
      expect(result.rows[0].singleMark, 8.5);
      expect(result.rows[1].rollNo, 'CS002');
      expect(result.rows[1].singleMark, 7.0);
    });

    test('parseFileBytes extracts question-wise marks from CSV', () {
      const csvText = 'Roll No,Student Name,Q1,Q2,Q3\n'
          'CS001,Aarav Sharma,4.5,4.0,8.0\n'
          'CS002,Aditi Patel,3.5,4.5,7.0\n';
      final bytes = Uint8List.fromList(utf8.encode(csvText));

      final result =
          CopoSpreadsheetService.parseFileBytes(bytes, 'mse_marks.csv');
      expect(result.totalRows, 2);
      expect(result.rows[0].questionMarks['Q1'], 4.5);
      expect(result.rows[0].questionMarks['Q2'], 4.0);
      expect(result.rows[0].questionMarks['Q3'], 8.0);
    });

    test('template generators produce valid non-empty CSV text', () {
      expect(
          CopoSpreadsheetService.getRollCallCsvTemplate(), contains('Roll No'));
      expect(
          CopoSpreadsheetService.getIse1MarksCsvTemplate(), contains('Marks'));
      expect(CopoSpreadsheetService.getMseMarksCsvTemplate(), contains('Q1'));
    });
  });

  group('CO-PO validation rules', () {
    final roster = [
      StudentRosterItem(srNo: 1, rollNo: 'CS001', name: 'A'),
      StudentRosterItem(srNo: 2, rollNo: 'CS002', name: 'B'),
    ];

    test('wrong spreadsheet format gives a clear error', () {
      final bytes = Uint8List.fromList(utf8.encode('Name,Age\nA,20\n'));
      final r = CopoSpreadsheetService.parseFileBytes(bytes, 'wrong.csv');
      expect(r.ok, isFalse);
      expect(r.errors.join(' '), contains('Roll No'));
      final bad = CopoSpreadsheetService.parseFileBytes(bytes, 'notes.txt');
      expect(bad.errors.join(' '), contains('Unsupported file type'));
    });

    test('marks above the maximum and unknown roll numbers are rejected', () {
      final bytes = Uint8List.fromList(
          utf8.encode('Roll No,Marks\nCS001,12\nCS999,5\n'));
      final r = CopoSpreadsheetService.parseFileBytes(bytes, 'ise.csv');
      final problems =
          CopoSpreadsheetService.checkSingleMarks(r, roster, 10, 'ISE 1');
      expect(problems.any((p) => p.contains('CS999')), isTrue);
      expect(problems.any((p) => p.contains('outside')), isTrue);
    });

    test('text in a marks cell is reported', () {
      final bytes = Uint8List.fromList(utf8.encode('Roll No,Marks\nCS001,abc\n'));
      final r = CopoSpreadsheetService.parseFileBytes(bytes, 'ise.csv');
      expect(r.invalidCells, isNotEmpty);
      expect(r.ok, isFalse);
    });

    test('setup validation: exam marks must add up to the course total, ordered levels, direct+indirect = 100', () {
      String? check({double total = 100, double m = 100, double l3 = 81, double l2 = 61, double l1 = 40, double d = 80, double i = 20}) =>
          CopoRepository.validateSetup(
            conducted: {'ISE1': true, 'MSE': false, 'ISE2': false, 'ESE': false},
            totalMarks: total,
            examMarks: {'ISE1': m},
            passPct: 50, l3Min: l3, l2Min: l2, l1Min: l1,
            directPct: d, indirectPct: i, target: 2,
          );
      expect(check(), isNull);
      expect(check(total: 50, m: 50), isNull); // any course total, not only 100
      expect(check(m: 90), contains('add up to the course total of 100'));
      expect(check(total: 0), contains('more than 0'));
      expect(check(l2: 85), contains('Level 3 must start higher'));
      expect(check(d: 70), contains('Direct + Indirect'));
    });

    test('locking the setup applies the typed maximum marks to the exams', () {
      final repo = CopoRepository();
      repo.selectCourse(offlineSampleCourses.first);
      repo.initializeEmptyData();
      repo.lockSetup(
        conducted: {'ISE1': true, 'MSE': true, 'ISE2': true, 'ESE': true},
        totalMarks: 50,
        examMarks: {'ISE1': 5, 'MSE': 15, 'ISE2': 5, 'ESE': 25},
        passPct: 50, l3Min: 81, l2Min: 61, l1Min: 40,
        directPct: 80, indirectPct: 20, target: 2,
      );
      expect(repo.courseTotalMarks, 50);
      expect(repo.ise1.maxMarks, 5);
      expect(repo.examMaxMarks('MSE'), 15);
      expect(repo.examMaxMarks('ESE'), 25);
      expect(repo.examMarksTotal, 50);
      expect(repo.questionSumProblem('MSE'), isNull);
    });

    test('unmapped questions do not count towards any CO and survey is optional', () {
      final repo = CopoRepository();
      repo.selectCourse(offlineSampleCourses.first);
      repo.lockDemoSetup();
      expect(repo.mse.questions.every((q) => q.coTag.isEmpty), isTrue);
      expect(repo.ise1.mappedCos, isEmpty);
    });
  });

  group('CO-PO Workbench UI Rendering Tests', () {
    testWidgets('CopoWorkbenchScreen renders with all 8 tabs and hero banner',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      // A subject must be open for the workbench (otherwise the subject picker shows).
      CopoRepository().selectCourse(offlineSampleCourses.first);
      CopoRepository().lockDemoSetup();

      await tester.pumpWidget(createTestWidget(
        size: const Size(1920, 1080),
        child: const CopoWorkbenchScreen(initialMappingStarted: true),
      ));
      await tester.pumpAndSettle();

      // Verify AppBar & Hero Banner
      expect(find.text('CO-PO Attainment Workbench'), findsOneWidget);
      expect(find.text('KITCoEK NEP'), findsOneWidget);

      // Verify all 8 tabs exist
      expect(find.text('1. Master & Matrix'), findsOneWidget);
      expect(find.text('2. Roll Call'), findsOneWidget);
      expect(find.text('3. ISE 1'), findsOneWidget);
      expect(find.text('4. MSE'), findsOneWidget);
      expect(find.text('5. ISE 2'), findsOneWidget);
      expect(find.text('6. ESE'), findsOneWidget);
      expect(find.text('7. Exit Survey'), findsOneWidget);
      expect(find.text('8. Attainment Report'), findsOneWidget);

      // Verify Master tab content
      expect(find.text('Step 1: Course Outcomes (CO1 - CO5) Entry'),
          findsOneWidget);
      expect(
          find.text('Step 2: CO-PO & PSO Correlation Matrix'), findsOneWidget);

      // Switch to Tab 3 (ISE 1)
      await tester.ensureVisible(find.text('3. ISE 1'));
      await tester.tap(find.text('3. ISE 1'));
      await tester.pumpAndSettle();

      expect(find.textContaining('ISE 1'), findsWidgets);
      expect(find.text('Attainment Level'), findsWidgets);

      // Switch to Tab 8 (Attainment Report)
      await tester.ensureVisible(find.text('8. Attainment Report'));
      await tester.tap(find.text('8. Attainment Report'));
      await tester.pumpAndSettle();

      expect(find.text('Final Course Outcome (CO) Attainment'), findsOneWidget);
      expect(find.text('Direct Attainment - PO'), findsOneWidget);
      expect(find.text('PO1'), findsWidgets);
      expect(find.text('PSO2'), findsWidgets);
    });

    testWidgets(
        'Faculty Year & Course selection flow starts mapping accurately',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(createTestWidget(
        size: const Size(1920, 1080),
        child: const CopoWorkbenchScreen(initialMappingStarted: false),
      ));
      await tester.pumpAndSettle();

      // Verify initial faculty selection portal
      expect(find.text('Select Academic Year'), findsOneWidget);
      expect(find.text('F.Y. B.Tech'), findsOneWidget);
      expect(find.text('S.Y. B.Tech'), findsOneWidget);
      expect(find.text('T.Y. B.Tech'), findsOneWidget);
      expect(find.text('Final Year B.Tech'), findsOneWidget);

      // Select S.Y. B.Tech
      await tester.tap(find.text('S.Y. B.Tech'));
      await tester.pumpAndSettle();

      // Tap Start Mapping button
      final startButton = find.textContaining('Start CO-PO Mapping');
      expect(startButton, findsOneWidget);
      await tester.ensureVisible(startButton);
      await tester.tap(startButton);
      await tester.pumpAndSettle();

      // Verify transitioned to Workbench
      expect(find.text('CO-PO Attainment Workbench'), findsOneWidget);
      expect(find.text('Switch Course / Year'), findsOneWidget);
    });
  });
}
