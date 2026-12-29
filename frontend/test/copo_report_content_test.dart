import 'package:flutter_test/flutter_test.dart';
import 'package:enosis/features/copo/data/copo_pdf_service.dart';
import 'package:enosis/features/copo/data/copo_repository.dart';

void main() {
  test('printed report carries everything the faculty workbook has, in portrait', () {
    final repo = CopoRepository()..initializeWithSampleData();
    repo.mse.questions.first.text = 'Define normalization with an example.';
    final report = repo.calculateLocalReport();
    final header = ReportHeader(collegeName: 'Test College', department: 'Dept X', expert1: 'Expert One')
      ..coDescriptions = ['CO1: Define basic functions of DBMS.', 'CO2: Apply normalization.']
      ..roster = [StudentRosterItem(srNo: 1, rollNo: 'R1', name: 'Asha Patil', prn: '2223001104')]
      ..survey = [ExitSurveyCoData(coId: 'CO1', stronglyAgree3: 5, agree2: 3, neutral1: 2)]
      ..questionTexts = {'MSE|${repo.mse.questions.first.questionId}': repo.mse.questions.first.text}
      ..courseTotalMarks = 100;
    final html = CopoPdfService.buildReportHtml(
      report: report,
      config: repo.config,
      course: offlineSampleCourses.first,
      header: header,
    );
    expect(html, contains('size: A4 portrait'));
    expect(html, isNot(contains('landscape')));
    expect(html, contains('Define basic functions of DBMS.'));
    expect(html, contains('Define normalization with an example.'));
    expect(html, contains('Course Exit Survey'));
    expect(html, contains('Roll Call'));
    expect(html, contains('Asha Patil'));
    expect(html, contains('2223001104'));
    expect(html, contains('CO-wise attainment'));
    expect(html, contains('Course Outcome Attainment'));
    // percentages are printed with 2 decimals, never as raw doubles like 69.67213114754098
    expect(RegExp(r'\d+\.\d{4,}%').hasMatch(html), isFalse);
  });
}
