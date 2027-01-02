import 'copo_number_format.dart';
import 'dart:convert';
import 'package:universal_html/html.dart' as html;
import 'copo_repository.dart';

/// Details printed at the top and bottom of the report. The faculty can edit them in the
/// "Report details" dialog before printing; nothing here is hard-coded in the report itself.
class ReportHeader {
  String logoText;
  String collegeName;
  String department;
  String tagline;
  String className; // e.g. T.Y.CSE
  String academicYear;
  String semester;
  String facultyName;
  String instructorName;
  String expert1;
  String expert2;
  String hodName;

  // Filled from the workbook (not edited in the dialog)
  String ise1Cos = '';
  String ise2Cos = '';
  double ise1Max = 10;
  double ise2Max = 10;
  Map<String, bool> conducted = const {'ISE1': true, 'MSE': true, 'ISE2': true, 'ESE': true};
  Map<String, double> examWeights = const {}; // maximum marks of each exam
  double courseTotalMarks = 0;
  // Everything the faculty's own workbook shows, carried into the printed report.
  List<String> coDescriptions = const []; // 'CO1: statement'
  List<StudentRosterItem> roster = const [];
  /// Reasons + action plan for COs not attained (from the analysis). Null = section left out.
  Map<String, dynamic>? actionPlan;
  List<ExitSurveyCoData> survey = const [];
  Map<String, String> questionTexts = const {}; // 'MSE|Q1' -> question text

  ReportHeader({
    this.logoText = '',
    this.collegeName = '',
    this.department = '',
    this.tagline = '',
    this.className = '',
    this.academicYear = '',
    this.semester = '',
    this.facultyName = '',
    this.instructorName = '',
    this.expert1 = '',
    this.expert2 = '',
    this.hodName = '',
  });

  Map<String, String> toEditableMap() => {
        'logoText': logoText,
        'collegeName': collegeName,
        'department': department,
        'tagline': tagline,
        'className': className,
        'academicYear': academicYear,
        'semester': semester,
        'facultyName': facultyName,
        'instructorName': instructorName,
        'expert1': expert1,
        'expert2': expert2,
        'hodName': hodName,
      };

  void applyEditableMap(Map m) {
    String g(String k, String d) => (m[k] as String?) ?? d;
    logoText = g('logoText', logoText);
    collegeName = g('collegeName', collegeName);
    department = g('department', department);
    tagline = g('tagline', tagline);
    className = g('className', className);
    academicYear = g('academicYear', academicYear);
    semester = g('semester', semester);
    facultyName = g('facultyName', facultyName);
    instructorName = g('instructorName', instructorName);
    expert1 = g('expert1', expert1);
    expert2 = g('expert2', expert2);
    hodName = g('hodName', hodName);
  }
}

/// Service to generate and export an audit-ready, full-page printable PDF report
/// of the entire NBA Course Outcome (CO) and Program Outcome (PO) attainment.
class CopoPdfService {
  CopoPdfService._();

  /// The printable report as HTML (also used by the tests).
  static String buildReportHtml({
    required CopoAttainmentReport report,
    required AttainmentConfig config,
    required CourseInfo course,
    required ReportHeader header,
  }) =>
      _buildHtmlReport(report, config, course, header);

  static void generateAndOpenReportPdf({
    required CopoAttainmentReport report,
    required AttainmentConfig config,
    required CourseInfo course,
    required ReportHeader header,
  }) {
    final htmlContent = _buildHtmlReport(report, config, course, header);

    // Create a Blob containing the styled HTML document
    final blob = html.Blob([htmlContent], 'text/html');
    final url = html.Url.createObjectUrlFromBlob(blob);

    // Open in a new window/tab for preview and printing
    final printWindow = html.window.open(url, '_blank');

    // Trigger cleanup
    Future.delayed(const Duration(seconds: 15), () {
      html.Url.revokeObjectUrl(url);
    });
  }

  static void downloadReportHtml({
    required CopoAttainmentReport report,
    required AttainmentConfig config,
    required CourseInfo course,
    required ReportHeader header,
  }) {
    final htmlContent = _buildHtmlReport(report, config, course, header);
    final bytes = utf8.encode(htmlContent);
    final blob = html.Blob([bytes], 'text/html');
    final url = html.Url.createObjectUrlFromBlob(blob);

    final anchor = html.AnchorElement(href: url)
      ..setAttribute('download', 'COPO_Attainment_Report_${course.code}.html')
      ..style.display = 'none';

    html.document.body?.append(anchor);
    anchor.click();
    anchor.remove();
    html.Url.revokeObjectUrl(url);
  }

  static String _buildHtmlReport(
    CopoAttainmentReport report,
    AttainmentConfig config,
    CourseInfo course,
    ReportHeader header,
  ) {
    String e(String v) => v
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;');
    final directPct = config.directWeightPercent.toStringAsFixed(0);
    final indirectPct = config.indirectWeightPercent.toStringAsFixed(0);
    final passingCutoff = config.passingThresholdPercent.toStringAsFixed(0);
    final target = config.targetBenchmark.fixed2;

    // CO Descriptions rows
    final coDescHtml = StringBuffer();
    final coTexts = header.coDescriptions.isNotEmpty ? header.coDescriptions : course.cos;
    for (int i = 0; i < coTexts.length; i++) {
      var t = coTexts[i];
      final colon = t.indexOf(':');
      if (colon > 0 && t.substring(0, colon).trim().toUpperCase() == 'CO${i + 1}') {
        t = t.substring(colon + 1);
      }
      coDescHtml.write('<tr><td style="font-weight:600; width:60px;">CO${i + 1}</td><td style="text-align:left;">${e(t.trim())}</td></tr>');
    }

    // Correlation matrix headers
    final poHeaders = StringBuffer();
    for (final po in poColumnNames) {
      poHeaders.write('<th>$po</th>');
    }

    // Matrix rows
    final matrixRows = StringBuffer();
    for (int r = 0; r < (report.coIds.isNotEmpty ? report.coIds.length : report.matrix.length); r++) {
      matrixRows.write('<tr><td style="font-weight:600;">CO${r + 1}</td>');
      for (int c = 0; c < poColumnNames.length; c++) {
        final val = (r < report.matrix.length && c < report.matrix[r].length) ? report.matrix[r][c] : 0;
        final display = val > 0 ? '$val' : '-';
        final bg = val == 3 ? '#e0f2fe' : (val == 2 ? '#f0fdf4' : (val == 1 ? '#fefce8' : '#ffffff'));
        matrixRows.write('<td style="background-color:$bg;">$display</td>');
      }
      matrixRows.write('</tr>');
    }

    // Average Correlation row
    final avgCorrCells = StringBuffer();
    for (final po in report.poAttainments) {
      avgCorrCells.write('<td style="font-weight:700; background:#f1f5f9;">${po.correlationSum > 0 ? po.averageCorrelation.fixed2 : '-'}</td>');
    }

    // Final CO-PO matrix rows (correlation values + the Final CO attainment of each CO)
    final finalMatrixRows = StringBuffer();
    for (int r = 0; r < report.coAttainments.length; r++) {
      final co = report.coAttainments[r];
      finalMatrixRows.write('<tr><td style="font-weight:600;">${co.coId}</td>');
      for (int c = 0; c < poColumnNames.length; c++) {
        final val = (r < report.matrix.length && c < report.matrix[r].length) ? report.matrix[r][c] : 0;
        finalMatrixRows.write('<td>${val > 0 ? '$val' : '-'}</td>');
      }
      final hasData = co.hasDirectData || co.surveyCollected;
      finalMatrixRows.write('<td style="font-weight:800; background:#f1f5f9;">${hasData ? co.finalAttainment.fixed2 : 'No data'}</td></tr>');
    }
    final sumCorrCells = StringBuffer();
    for (final po in report.poAttainments) {
      sumCorrCells.write('<td style="background:#f8fafc;">${po.correlationSum}</td>');
    }

    // PO Attainment cells
    final poAttCells = StringBuffer();
    for (final po in report.poAttainments) {
      final valStr = po.poAttainment != null ? po.poAttainment!.fixed2 : '-';
      poAttCells.write('<td style="font-weight:bold; background:#e2e8f0; color:#0f172a;">$valStr</td>');
    }

    final faculty = e(header.facultyName.isNotEmpty ? header.facultyName : "-");
    String fmt(double v) => v % 1 == 0 ? v.toStringAsFixed(0) : v.toString();
    bool on(String x) => header.conducted[x] != false;

    // Exam rows (only exams that were conducted): attempted, passed, level, and the question text
    double passMarkOf(double max) => (max * config.passingThresholdPercent / 100).roundHalfUp(2);
    final examRows = StringBuffer();
    void examRow(String label, String question, String cos, double max, ExamKpiStats st) {
      examRows.write('''
      <tr>
        <td style="font-weight:600; white-space:nowrap;">${e(label)}</td>
        <td style="text-align:left; font-size:8px;">${e(question)}</td>
        <td>${e(cos.isEmpty ? '-' : cos)}</td>
        <td>${fmt(max)}</td>
        <td>${fmt(passMarkOf(max))}</td>
        <td>${st.attemptedCount} (${st.attemptedPercentage.fixed2}%)</td>
        <td>${st.scoring50Count} (${st.scoring50Percentage.fixed2}%)</td>
        <td><span class="badge badge-blue">Level ${st.attainmentLevel}</span></td>
      </tr>''');
    }

    if (on('ISE1')) examRow('ISE 1', '', header.ise1Cos, header.ise1Max, report.ise1Stats);
    if (on('MSE')) {
      for (final q in report.mseQuestionStats) {
        examRow('MSE ${q.questionId}', header.questionTexts['MSE|${q.questionId}'] ?? '', q.coTag, q.maxMarks, q.stats);
      }
    }
    if (on('ISE2')) examRow('ISE 2', '', header.ise2Cos, header.ise2Max, report.ise2Stats);
    if (on('ESE')) {
      for (final q in report.eseQuestionStats) {
        examRow('ESE ${q.questionId}', header.questionTexts['ESE|${q.questionId}'] ?? '', q.coTag, q.maxMarks, q.stats);
      }
    }

    // CO-wise attainment of the question-wise exams (levels of the questions -> average per CO)
    String coWise(String name, List<QuestionStatItem> items, Map<String, double> levels) {
      if (items.isEmpty) return '';
      final rows = StringBuffer();
      for (final co in report.coIds) {
        final qs = items.where((q) => q.coTag == co).toList();
        if (qs.isEmpty) continue;
        rows.write('<tr><td style="font-weight:700;">$co</td>'
            '<td style="text-align:left;">${qs.map((q) => '${q.questionId}: L${q.stats.attainmentLevel}').join(', ')}</td>'
            '<td style="font-weight:700;">${(levels[co] ?? 0.0).fixed2}</td></tr>');
      }
      return '<h4 class="sub-title">$name: CO-wise attainment (average of the levels of its questions)</h4>'
          '<table class="data-table" style="width:60%;"><thead><tr><th>CO</th><th>Questions (level)</th><th>Attainment</th></tr></thead>'
          '<tbody>$rows</tbody></table>';
    }

    final coWiseHtml = (on('MSE') ? coWise('MSE', report.mseQuestionStats, report.mseCoLevels) : '') +
        (on('ESE') ? coWise('ESE', report.eseQuestionStats, report.eseCoLevels) : '');

    // Course exit survey (indirect attainment): counts, points and score per CO
    final surveyRows = StringBuffer();
    for (final co in report.coAttainments) {
      final r = header.survey.where((x) => x.coId == co.coId).toList();
      final c3 = r.isEmpty ? 0 : r.first.stronglyAgree3;
      final c2 = r.isEmpty ? 0 : r.first.agree2;
      final c1 = r.isEmpty ? 0 : r.first.neutral1;
      final tot = c3 + c2 + c1;
      surveyRows.write('<tr><td style="font-weight:700;">${co.coId}</td>'
          '<td>$c3</td><td>${3 * c3}</td><td>$c2</td><td>${2 * c2}</td><td>$c1</td><td>$c1</td>'
          '<td>$tot</td><td>${3 * c3 + 2 * c2 + c1}</td>'
          '<td style="font-weight:700;">${tot == 0 ? '-' : ((3 * c3 + 2 * c2 + c1) / tot).fixed2}</td></tr>');
    }

    // Reasons and action plan for the COs that are not attained
    final planHtml = _actionPlanHtml(header.actionPlan, e);

    // Final CO Attainment rows
    final finalCoRows = StringBuffer();
    for (final co in report.coAttainments) {
      final isAtt = co.finalAttainment >= config.targetBenchmark;
      final statusBadge = !co.hasDirectData
          ? '<span class="badge badge-amber">No data</span>'
          : isAtt
          ? '<span class="badge badge-green">Attained</span>'
          : '<span class="badge badge-amber">Not Attained</span>';

      finalCoRows.write('''
        <tr>
          <td style="font-weight:700;">${co.coId}</td>
          <td>${co.ise1Level != null ? "L${co.ise1Level}" : "-"}</td>
          <td>${co.ise2Level != null ? "L${co.ise2Level}" : "-"}</td>
          <td>${co.mseLevel != null ? co.mseLevel!.fixed2 : "-"}</td>
          <td>${co.eseLevel != null ? co.eseLevel!.fixed2 : "-"}</td>
          <td style="font-weight:600; color:#0369a1;">${co.directAttainment.fixed2}</td>
          <td style="font-weight:600; color:#475569;">${co.surveyCollected ? co.indirectAttainment.fixed2 : "-"}</td>
          <td style="font-weight:800; font-size:14px; color:#0f172a;">${co.finalAttainment.fixed2}</td>
          <td>$target</td>
          <td>$statusBadge</td>
        </tr>
      ''');
    }

    return '''<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>CO-PO Attainment Report — ${e(course.code)}</title>
  <style>
    @import url('https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700;800&display=swap');
    
    * { box-sizing: border-box; margin: 0; padding: 0; }
    body {
      font-family: 'Inter', -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif;
      color: #1e293b;
      background: #f8fafc;
      padding: 24px;
      font-size: 11px;
      line-height: 1.4;
    }

    .toolbar {
      position: sticky;
      top: 12px;
      background: #0f172a;
      color: white;
      padding: 12px 20px;
      border-radius: 10px;
      display: flex;
      justify-content: space-between;
      align-items: center;
      margin-bottom: 24px;
      box-shadow: 0 4px 12px rgba(0,0,0,0.15);
      z-index: 1000;
    }
    .toolbar h2 { font-size: 14px; font-weight: 600; }
    .toolbar-buttons { display: flex; gap: 10px; }
    .btn {
      background: #f97316;
      color: white;
      border: none;
      padding: 8px 16px;
      border-radius: 6px;
      font-weight: 600;
      font-size: 12px;
      cursor: pointer;
      display: inline-flex;
      align-items: center;
      gap: 6px;
    }
    .btn:hover { background: #ea580c; }
    .btn-secondary { background: #334155; }
    .btn-secondary:hover { background: #475569; }

    .page {
      background: white;
      max-width: 794px;
      margin: 0 auto;
      padding: 36px 40px;
      border-radius: 8px;
      box-shadow: 0 1px 3px rgba(0,0,0,0.08);
      border: 1px solid #e2e8f0;
    }

    .header-table { width: 100%; border-collapse: collapse; margin-bottom: 16px; }
    .header-logo { width: 64px; text-align: center; vertical-align: middle; }
    .college-header { text-align: center; }
    .college-header h1 { font-size: 16px; font-weight: 800; color: #0f172a; text-transform: uppercase; letter-spacing: 0.5px; }
    .college-header h2 { font-size: 13px; font-weight: 700; color: #f97316; margin-top: 2px; }
    .college-header p { font-size: 10.5px; color: #64748b; margin-top: 2px; }

    .meta-box {
      background: #f1f5f9;
      border: 1px solid #cbd5e1;
      border-radius: 6px;
      padding: 10px 14px;
      margin-bottom: 18px;
      display: grid;
      grid-template-columns: repeat(3, 1fr);
      gap: 8px 16px;
    }
    .meta-item { display: flex; flex-direction: column; }
    .meta-label { font-size: 9.5px; text-transform: uppercase; font-weight: 700; color: #64748b; letter-spacing: 0.3px; }
    .meta-value { font-size: 11.5px; font-weight: 600; color: #0f172a; margin-top: 1px; }

    .rules-callout {
      background: #eff6ff;
      border-left: 4px solid #0284c7;
      padding: 8px 12px;
      border-radius: 0 6px 6px 0;
      margin-bottom: 20px;
      font-size: 10.5px;
      color: #0369a1;
      display: flex;
      justify-content: space-between;
      align-items: center;
    }

    h4.sub-title { font-size: 11px; margin: 10px 0 4px; color: #0f172a; }
    p.note { font-size: 9.5px; color: #475569; margin: 6px 0 12px; }
    table.roll-table { font-size: 8px; }
    table.roll-table td, table.roll-table th { padding: 2px 3px; }
    .gap-cell { width: 10px; background: #fff !important; border: none !important; }
    h3.section-title {
      font-size: 12.5px;
      font-weight: 700;
      color: #0f172a;
      border-bottom: 2px solid #e2e8f0;
      padding-bottom: 4px;
      margin-top: 20px;
      margin-bottom: 10px;
      display: flex;
      justify-content: space-between;
      align-items: center;
    }

    table.data-table {
      width: 100%;
      border-collapse: collapse;
      margin-bottom: 14px;
      font-size: 10.5px;
    }
    table.data-table th, table.data-table td {
      border: 1px solid #cbd5e1;
      padding: 6px 8px;
      text-align: center;
    }
    table.data-table th {
      background: #f8fafc;
      font-weight: 700;
      color: #334155;
    }
    table.data-table td.text-left { text-align: left; }

    .badge {
      display: inline-block;
      padding: 2px 6px;
      border-radius: 4px;
      font-weight: 700;
      font-size: 9.5px;
      text-transform: uppercase;
    }
    .badge-blue { background: #e0f2fe; color: #0369a1; }
    .badge-green { background: #dcfce7; color: #15803d; }
    .badge-amber { background: #fef3c7; color: #b45309; }

    .two-col { display: grid; grid-template-columns: 1fr 1fr; gap: 16px; }

    .sign-table {
      width: 100%;
      margin-top: 40px;
      border-collapse: collapse;
    }
    .sign-table td {
      width: 33.3%;
      text-align: center;
      padding-top: 40px;
      font-weight: 600;
      font-size: 11px;
      border-top: 1px dashed #cbd5e1;
    }

    /* Portrait A4 */
    @page { size: A4 portrait; margin: 10mm 10mm; }
    svg { max-width: 100%; height: auto; }
    table.data-table { table-layout: auto; word-break: break-word; }
    @media print {
      html, body { width: 190mm; }
      body { background: white; padding: 0; font-size: 9.5px; }
      .toolbar { display: none !important; }
      .page { box-shadow: none; border: none; padding: 0; max-width: 100%; width: 100%; }
      table.data-table { font-size: 8.5px; }
      table.data-table th, table.data-table td { padding: 3px 3px; }
      .college-header h1 { font-size: 14px; }
      .two-col { grid-template-columns: 1fr; }
      .meta-grid, .meta-box { grid-template-columns: repeat(2, 1fr); }
      table, svg, .rules-callout, .sign-table { page-break-inside: avoid; }
      h3.section-title { page-break-after: avoid; }
    }
  </style>
</head>
<body>

  <div class="toolbar">
    <div>
      <h2>CO-PO Attainment Report: ${e(course.code)} — ${e(course.name)}</h2>
      <p style="font-size: 11px; color:#cbd5e1;">Review the formatted NBA audit report below and print or save directly as PDF.</p>
    </div>
    <div class="toolbar-buttons">
      <button class="btn" onclick="window.print()">🖨️ Print / Save as PDF</button>
      <button class="btn btn-secondary" onclick="window.close()">✕ Close</button>
    </div>
  </div>

  <div class="page">
    <table class="header-table">
      <tr>
        <td class="header-logo">
          <div style="font-size:32px; color:#f97316; font-weight:900;">${e(header.logoText)}</div>
        </td>
        <td class="college-header">
          <h1>${e(header.collegeName)}</h1>
          <h2>${e(header.department)}</h2>
          ${header.tagline.trim().isEmpty ? '' : '<p>${e(header.tagline)}</p>'}
        </td>
      </tr>
    </table>

    <div class="meta-box">
      <div class="meta-item">
        <span class="meta-label">Course Code & Name</span>
        <span class="meta-value">${e(course.code)} · ${e(course.name)}</span>
      </div>
      <div class="meta-item">
        <span class="meta-label">Academic Year & Term</span>
        <span class="meta-value">${e([
      header.academicYear,
      header.className,
      header.semester.isEmpty ? '' : 'Sem ${header.semester}'
    ].where((x) => x.trim().isNotEmpty).join(' · '))}</span>
      </div>
      <div class="meta-item">
        <span class="meta-label">Total Student Strength</span>
        <span class="meta-value">${report.totalStrength} Enrolled Students</span>
      </div>
      <div class="meta-item">
        <span class="meta-label">Course Faculty</span>
        <span class="meta-value">$faculty</span>
      </div>
      <div class="meta-item">
        <span class="meta-label">Target Attainment</span>
        <span class="meta-value" style="color:#f97316;">$target / 3.00 (Benchmark)</span>
      </div>
      <div class="meta-item">
        <span class="meta-label">Overall Course Attainment</span>
        <span class="meta-value" style="color:#0284c7; font-weight:800;">${report.overallCourseAttainment.fixed2} / 3.00</span>
      </div>
    </div>

    <div class="rules-callout">
      <span><strong>Attainment rules (fixed for this course):</strong> Pass mark = <strong>$passingCutoff%</strong> of max marks | Course total: <strong>${fmt(header.courseTotalMarks)}</strong> marks | Exam marks: ${[
      for (final k in ['ISE1', 'MSE', 'ISE2', 'ESE'])
        if (on(k)) '${k == 'ISE1' ? 'ISE 1' : (k == 'ISE2' ? 'ISE 2' : k)} ${fmt(header.examWeights[k] ?? 0)}'
    ].join(', ')} | Direct <strong>$directPct%</strong> · Indirect <strong>$indirectPct%</strong> | Levels (% of students at/above pass mark): L3 ${config.level3CutoffPercent.toInt() + 1}-100%, L2 ${config.level2CutoffPercent.toInt() + 1}-${config.level3CutoffPercent.toInt()}%, L1 ${config.level1CutoffPercent.toInt()}-${config.level2CutoffPercent.toInt()}%</span>
      <span style="font-weight:700;">Formula: Final CO = ($directPct% × Direct) + ($indirectPct% × Indirect)</span>
    </div>

    <!-- 1. COURSE OUTCOMES & MASTER MATRIX -->
    <h3 class="section-title">
      <span>1. Course Outcomes (COs) & CO-PO/PSO Correlation Matrix</span>
      <span style="font-size:10px; color:#64748b; font-weight:normal;">1: Slight, 2: Moderate, 3: Substantial</span>
    </h3>
    
    <table class="data-table" style="margin-bottom:10px;">
      <thead><tr><th>CO</th><th>Course Outcome: at the end of the course the student will be able to</th></tr></thead>
      <tbody>${coDescHtml.toString()}</tbody>
    </table>

    <table class="data-table">
      <thead>
        <tr>
          <th>Course Outcome</th>
          ${poHeaders.toString()}
        </tr>
      </thead>
      <tbody>
        ${matrixRows.toString()}
        <tr>
          <td style="font-weight:800; background:#f8fafc;">Average Correlation</td>
          ${avgCorrCells.toString()}
        </tr>
      </tbody>
    </table>

    <!-- 2. DIRECT EXAM BREAKDOWN -->
    <h3 class="section-title">2. Direct Assessment: In-Sem (ISE) & Question-Wise (MSE/ESE) Attainments</h3>
    <table class="data-table">
      <thead>
        <tr>
          <th>Assessment Component</th>
          <th>Question</th>
          <th>Mapped CO</th>
          <th>Max Marks</th>
          <th>Pass Marks</th>
          <th>Attempted (%)</th>
          <th>Passed ≥ $passingCutoff% (% of attempted)</th>
          <th>Attainment Level</th>
        </tr>
      </thead>
      <tbody>
        ${examRows.toString()}
      </tbody>
    </table>
    $coWiseHtml
    <p class="note">Level 3: more than ${config.level3CutoffPercent.toStringAsFixed(0)}% of students passed | Level 2: more than ${config.level2CutoffPercent.toStringAsFixed(0)}% | Level 1: ${config.level1CutoffPercent.toStringAsFixed(0)}% or more | Level 0: below ${config.level1CutoffPercent.toStringAsFixed(0)}%. Pass mark = $passingCutoff% of the maximum marks.</p>

    <!-- 2b. COURSE EXIT SURVEY -->
    <h3 class="section-title">
      <span>2b. Course Exit Survey (Indirect Assessment)</span>
      <span style="font-size:10px; color:#64748b; font-weight:normal;">Strongly Agree = 3, Agree = 2, Neutral = 1</span>
    </h3>
    <table class="data-table">
      <thead>
        <tr>
          <th rowspan="2">CO</th>
          <th colspan="2">Strongly Agree (3)</th>
          <th colspan="2">Agree (2)</th>
          <th colspan="2">Neutral (1)</th>
          <th rowspan="2">Total Responses</th>
          <th rowspan="2">Total Points</th>
          <th rowspan="2">Indirect Attainment</th>
        </tr>
        <tr><th>Count</th><th>Points</th><th>Count</th><th>Points</th><th>Count</th><th>Points</th></tr>
      </thead>
      <tbody>
        ${surveyRows.toString()}
      </tbody>
    </table>

    <!-- 3. FINAL CO ATTAINMENT & GAP ANALYSIS -->
    <h3 class="section-title">3. Final Course Outcome (CO) Attainment & Target Gap Analysis</h3>
    <table class="data-table">
      <thead>
        <tr>
          <th>CO ID</th>
          <th>ISE 1</th>
          <th>ISE 2</th>
          <th>MSE Level</th>
          <th>ESE Level</th>
          <th>Direct Attainment ($directPct%)</th>
          <th>Indirect Survey ($indirectPct%)</th>
          <th>Final Attainment</th>
          <th>Target</th>
          <th>Status</th>
        </tr>
      </thead>
      <tbody>
        ${finalCoRows.toString()}
      </tbody>
    </table>
    <p class="note" style="font-size:11px;"><strong>Course Outcome Attainment</strong> (average of all COs) = <strong>${report.overallCourseAttainment.fixed2}</strong> &nbsp;|&nbsp; <strong>Target Attainment</strong> = <strong>$target</strong> &nbsp;|&nbsp; <strong>${report.overallCourseAttainment >= config.targetBenchmark ? 'Attained' : 'Not Attained'}</strong></p>

    <!-- 4. FINAL CO-PO ATTAINMENT MATRIX -->
    <h3 class="section-title">
      <span>4. Final CO-PO/PSO Attainment Matrix</span>
      <span style="font-size:10px; color:#64748b; font-weight:normal;">PO attainment = Σ(correlation × Final CO attainment) ÷ Σ(correlation)</span>
    </h3>
    <table class="data-table">
      <thead>
        <tr>
          <th>CO</th>
          ${poHeaders.toString()}
          <th>Final CO Attainment</th>
        </tr>
      </thead>
      <tbody>
        ${finalMatrixRows.toString()}
        <tr>
          <td style="font-weight:600;">Σ Correlation</td>
          ${sumCorrCells.toString()}
          <td></td>
        </tr>
        <tr>
          <td style="font-weight:800; color:#0284c7;">PO / PSO Attainment</td>
          ${poAttCells.toString()}
          <td style="font-weight:800;">${report.overallCourseAttainment.fixed2}</td>
        </tr>
      </tbody>
    </table>

    <!-- 5. VISUALIZATION -->
    <h3 class="section-title">5. Visualization</h3>
    ${_coChartSvg(report, config)}
    ${_poChartSvg(report)}
    $planHtml

    <!-- 6. SIGNATURES -->
    <table class="sign-table">
      <tr>
        <td>
          ${e(header.instructorName.isNotEmpty ? header.instructorName : header.facultyName)}<br>
          <strong>Course Instructor</strong>
        </td>
        ${header.expert1.trim().isEmpty ? '' : '<td>${e(header.expert1)}<br><strong>Course Expert 1</strong></td>'}
        ${header.expert2.trim().isEmpty ? '' : '<td>${e(header.expert2)}<br><strong>Course Expert 2</strong></td>'}
        <td>
          ${e(header.hodName)}<br>
          <strong>Head of Department</strong>
        </td>
      </tr>
    </table>
  </div>

  <script>
    // Auto trigger print after short delay
    setTimeout(() => {
      window.print();
    }, 500);
  </script>
</body>
</html>''';
  }

  // ─── NON-ATTAINMENT ANALYSIS (reasons + corrective action plan) ────────────

  static String _actionPlanHtml(Map<String, dynamic>? plan, String Function(String) e) {
    if (plan == null) return '';
    final items = (plan['items'] is List) ? (plan['items'] as List) : const [];
    if (items.isEmpty) {
      return '<div style="page-break-before: always;"></div>'
          '<h3 class="section-title">6. CO Non-Attainment Analysis and Action Plan (CQI)</h3>'
          '<p style="font-size:11px;">Every Course Outcome reached the target, so no corrective action plan is required.</p>';
    }
    List<Map<String, dynamic>> maps(dynamic v) =>
        (v is List ? v : const []).whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
    String num2(dynamic v) => v is num ? v.toStringAsFixed(2) : '-';
    final b = StringBuffer();
    final byAi = plan['generated_by'] == 'ai';
    b.write('<div style="page-break-before: always;"></div>');
    b.write('<h3 class="section-title">6. CO Non-Attainment Analysis and Action Plan (CQI)</h3>');
    b.write('<p style="font-size:10.5px;color:#475569;margin:0 0 8px 0;">'
        '${e(byAi ? 'Written with AI from the marks data. ' : 'Built from the marks data. ')}'
        '${e('${plan['summary'] ?? ''}')}</p>');
    for (final it in items.whereType<Map>().map((m) => Map<String, dynamic>.from(m))) {
      final reasons = maps(it['reasons']);
      final actions = maps(it['corrective_actions']);
      final pos = maps(it['affected_pos']);
      final prevent = (it['preventive_measures'] is List) ? (it['preventive_measures'] as List) : const [];
      b.write('<table class="data-table" style="page-break-inside: avoid;">');
      b.write('<tr><th style="width:12%;">${e('${it['co']}')}</th>'
          '<th colspan="3" style="text-align:left;">'
          'Final attainment ${num2(it['final'])} · Target ${num2(it['target'])}'
          '${(it['statement'] ?? '').toString().isEmpty ? '' : ' · ${e('${it['statement']}')}'}</th></tr>');
      b.write('<tr><td class="text-left" colspan="2" style="width:50%;vertical-align:top;"><strong>Reasons and evidence</strong>');
      b.write('<ol style="margin:4px 0 0 16px;padding:0;">');
      for (final r in reasons) {
        final assume = r['basis'] == 'assumption';
        b.write('<li style="margin-bottom:4px;">${e('${r['text'] ?? ''}')}'
            '${assume ? ' <em>(assumption - verify)</em>' : ''}'
            '${(r['evidence'] ?? '').toString().isEmpty ? '' : '<br><span style="color:#475569;">Evidence: ${e('${r['evidence']}')}</span>'}</li>');
      }
      b.write('</ol></td>');
      b.write('<td class="text-left" colspan="2" style="vertical-align:top;"><strong>Corrective actions</strong>');
      b.write('<ol style="margin:4px 0 0 16px;padding:0;">');
      for (final a in actions) {
        b.write('<li style="margin-bottom:4px;">${e('${a['action'] ?? ''}')}<br>'
            '<span style="color:#475569;">Responsible: ${e('${a['responsible'] ?? ''}')} · '
            'Timeline: ${e('${a['timeline'] ?? ''}')}<br>'
            'Expected: ${e('${a['measurable_outcome'] ?? ''}')}</span></li>');
      }
      b.write('</ol></td></tr>');
      b.write('<tr><td class="text-left" colspan="2" style="vertical-align:top;"><strong>Preventive measures</strong>');
      b.write('<ul style="margin:4px 0 0 16px;padding:0;">');
      for (final p in prevent) {
        b.write('<li>${e('$p')}</li>');
      }
      b.write('</ul></td>');
      b.write('<td class="text-left" colspan="2" style="vertical-align:top;"><strong>POs / PSOs affected</strong>');
      b.write('<ul style="margin:4px 0 0 16px;padding:0;">');
      for (final p in pos) {
        b.write('<li><strong>${e('${p['po'] ?? ''}')}</strong> (strength ${e('${p['correlation'] ?? ''}')}): '
            '${e('${p['impact'] ?? ''}')} ${e('${p['measure'] ?? ''}')}</li>');
      }
      b.write('</ul></td></tr>');
      if ((it['expected_outcome'] ?? '').toString().isNotEmpty) {
        b.write('<tr><td class="text-left" colspan="4"><strong>Expected measurable outcome (next cycle):</strong> '
            '${e('${it['expected_outcome']}')}</td></tr>');
      }
      b.write('</table>');
    }
    final notes = (plan['notes'] is List) ? (plan['notes'] as List) : const [];
    for (final n in notes) {
      b.write('<p style="font-size:9.5px;color:#64748b;margin:2px 0;">Note: ${e('$n')}</p>');
    }
    final sources = maps(plan['sources']);
    if (sources.isNotEmpty) {
      b.write('<p style="font-size:9.5px;color:#64748b;margin:6px 0 0 0;">Sources: '
          '${sources.map((s) => e('${s['title'] ?? s['url']}')).join('; ')}</p>');
    }
    return b.toString();
  }

  // ─── CHARTS (inline SVG so they print and save with the PDF) ───────────────

  static String _coChartSvg(CopoAttainmentReport report, AttainmentConfig config) {
    final cos = report.coAttainments;
    if (cos.isEmpty) return '';
    const w = 760.0, h = 330.0, left = 44.0, bottom = 36.0, top = 46.0;
    final plotH = h - bottom - top;
    final groupW = (w - left - 10) / cos.length;
    double y(double v) => top + plotH * (1 - (v.clamp(0, 3)) / 3);
    final b = StringBuffer();
    b.write('<div style="page-break-inside:avoid; margin:12px 0;"><div style="font-weight:700; margin-bottom:4px;">Course Outcome attainment against target (each CO has its own colour)</div>');
    b.write('<svg viewBox="0 0 $w $h" width="100%" style="max-width:760px; background:#fff; border:1px solid #cbd5e1;" font-family="Arial" font-size="11">');
    for (int t = 0; t <= 3; t++) {
      final yy = y(t.toDouble());
      b.write('<line x1="$left" y1="$yy" x2="${w - 10}" y2="$yy" stroke="#e2e8f0"/><text x="${left - 6}" y="${yy + 4}" text-anchor="end" fill="#475569">$t</text>');
    }
    const barW = 18.0;
    // Direct = light, Indirect = medium, Final = solid (all in the colour of the CO)
    const opacities = [0.40, 0.68, 1.0];
    for (int i = 0; i < cos.length; i++) {
      final c = cos[i];
      final color = coChartHex(i);
      final cx = left + groupW * i + groupW / 2;
      final vals = <double?>[
        c.hasDirectData ? c.directAttainment : null,
        c.surveyCollected ? c.indirectAttainment : null,
        (c.hasDirectData || c.surveyCollected) ? c.finalAttainment : null,
      ];
      for (int k = 0; k < 3; k++) {
        final v = vals[k];
        final x = cx + (k - 1.5) * (barW + 3);
        if (v == null) continue;
        final yy = y(v);
        b.write('<rect x="$x" y="$yy" width="$barW" height="${top + plotH - yy}" fill="$color" fill-opacity="${opacities[k]}"/>');
        b.write('<text x="${x + barW / 2}" y="${yy - 3}" text-anchor="middle" font-size="9" fill="#0f172a">${v.fixed2}</text>');
      }
      b.write('<text x="$cx" y="${h - 14}" text-anchor="middle" fill="$color" font-weight="bold">${c.coId}</text>');
    }
    final ty = y(config.targetBenchmark);
    b.write('<line x1="$left" y1="$ty" x2="${w - 10}" y2="$ty" stroke="#dc2626" stroke-dasharray="6 4" stroke-width="1.5"/>');
    b.write('<text x="${w - 12}" y="${ty - 4}" text-anchor="end" fill="#dc2626" font-weight="bold">Target ${config.targetBenchmark.fixed2}</text>');
    // Legend row 1: which colour is which CO
    var lx = left;
    for (int i = 0; i < cos.length; i++) {
      b.write('<rect x="$lx" y="8" width="11" height="11" fill="${coChartHex(i)}"/><text x="${lx + 15}" y="17.5" fill="#0f172a">${cos[i].coId}</text>');
      lx += 62;
    }
    // Legend row 2: what the three bar shades mean
    var sx = left;
    const shadeNames = ['Direct', 'Indirect', 'Final'];
    for (int k = 0; k < 3; k++) {
      b.write('<rect x="$sx" y="26" width="11" height="11" fill="#475569" fill-opacity="${opacities[k]}"/><text x="${sx + 15}" y="35.5" fill="#475569">${shadeNames[k]}</text>');
      sx += 78;
    }
    b.write('</svg></div>');
    return b.toString();
  }

  static String _poChartSvg(CopoAttainmentReport report) {
    final pos = report.poAttainments.where((p) => p.poAttainment != null).toList();
    if (pos.isEmpty) return '';
    const w = 760.0, h = 270.0, left = 44.0, bottom = 36.0, top = 34.0;
    final plotH = h - bottom - top;
    final groupW = (w - left - 10) / pos.length;
    double y(double v) => top + plotH * (1 - (v.clamp(0, 3)) / 3);
    final b = StringBuffer();
    b.write('<div style="page-break-inside:avoid; margin:12px 0;"><div style="font-weight:700; margin-bottom:4px;">PO / PSO attainment (out of 3)</div>');
    b.write('<svg viewBox="0 0 $w $h" width="100%" style="max-width:760px; background:#fff; border:1px solid #cbd5e1;" font-family="Arial" font-size="10">');
    for (int t = 0; t <= 3; t++) {
      final yy = y(t.toDouble());
      b.write('<line x1="$left" y1="$yy" x2="${w - 10}" y2="$yy" stroke="#e2e8f0"/><text x="${left - 6}" y="${yy + 4}" text-anchor="end" fill="#475569">$t</text>');
    }
    final bw = (groupW * 0.6).clamp(8.0, 30.0);
    for (int i = 0; i < pos.length; i++) {
      final v = pos[i].poAttainment!;
      final cx = left + groupW * i + groupW / 2;
      final yy = y(v);
      final isPso = pos[i].poName.startsWith('PSO');
      b.write('<rect x="${cx - bw / 2}" y="$yy" width="$bw" height="${top + plotH - yy}" fill="${isPso ? '#f97316' : '#1d4ed8'}"/>');
      b.write('<text x="$cx" y="${yy - 3}" text-anchor="middle" font-size="9">${v.fixed2}</text>');
      b.write('<text x="$cx" y="${h - 14}" text-anchor="middle" font-weight="bold">${pos[i].poName}</text>');
    }
    b.write('<rect x="$left" y="8" width="11" height="11" fill="#1d4ed8"/><text x="${left + 15}" y="17.5">PO</text>');
    b.write('<rect x="${left + 60}" y="8" width="11" height="11" fill="#f97316"/><text x="${left + 75}" y="17.5">PSO</text>');
    b.write('</svg></div>');
    return b.toString();
  }
}
