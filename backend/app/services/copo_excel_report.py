"""
Excel workbook for the CO-PO attainment report.

Every number comes from CopoCalculator (the same result the app screen shows). This module only
lays the numbers out: a header block on each sheet, fixed column widths, frozen headers, number
formats, colours for Attained / Not attained, native charts and a print-ready page setup.
"""
from __future__ import annotations
from app.services.copo_calculator import round_half_up

import io
from typing import Any, Dict, List, Optional

from openpyxl import Workbook
from openpyxl.chart import BarChart, LineChart, Reference
from openpyxl.chart.label import DataLabelList
from openpyxl.chart.marker import DataPoint  # noqa: F401
from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
from openpyxl.utils import get_column_letter
from openpyxl.worksheet.properties import PageSetupProperties
from openpyxl.worksheet.worksheet import Worksheet

NAVY = "0F1F44"
BLUE = "1E3A6E"
SOFT = "EEF2F9"
GRID = "CBD5E1"
GREEN_BG, GREEN_FG = "D1FAE5", "065F46"
RED_BG, RED_FG = "FEE2E2", "991B1B"
AMBER_BG, AMBER_FG = "FEF3C7", "92400F"

_FILL = lambda c: PatternFill(start_color=c, end_color=c, fill_type="solid")  # noqa: E731
_SIDE = Side(style="thin", color=GRID)
BORDER = Border(left=_SIDE, right=_SIDE, top=_SIDE, bottom=_SIDE)
CENTER = Alignment(horizontal="center", vertical="center", wrap_text=True)
LEFT = Alignment(horizontal="left", vertical="center", wrap_text=True)

CO_COLORS = ["1D4ED8", "F97316", "16A34A", "9333EA", "0891B2", "DC2626", "CA8A04", "DB2777", "4B5563", "65A30D"]
PO_NAMES = [f"PO{i}" for i in range(1, 13)] + ["PSO1", "PSO2"]


def _exam_label(key: str) -> str:
    return {"ISE1": "ISE 1", "ISE2": "ISE 2", "MSE": "MSE", "ESE": "ESE"}.get(key, key)


class _Book:
    def __init__(self, req, calc, roster, header: Dict[str, str]):
        self.req, self.calc, self.roster = req, calc, roster
        self.h = {k: (v or "").strip() for k, v in (header or {}).items()}
        m = req.master
        self.college = self.h.get("collegeName") or ""
        self.department = self.h.get("department") or (m.department or "")
        self.tagline = self.h.get("tagline", "")
        self.klass = self.h.get("className", "")
        self.year = self.h.get("academicYear") or m.academic_year
        self.sem = self.h.get("semester") or m.semester
        self.faculty = self.h.get("facultyName") or (m.faculty_name or "")
        self.target = m.target_attainment
        self.wb = Workbook()
        self.wb.remove(self.wb.active)

    # ── shared pieces ────────────────────────────────────────────────────────
    def sheet(self, title: str, widths: List[float], heading: str, landscape: bool = True,
              span: Optional[int] = None) -> Worksheet:
        ws = self.wb.create_sheet(title)
        ws.sheet_view.showGridLines = False
        for i, w in enumerate(widths, start=1):
            ws.column_dimensions[get_column_letter(i)].width = w
        n = span or len(widths)   # columns covered by the banner / header block
        row = 1
        for text, size, bold, color in (
            (self.college, 15, True, NAVY),
            (self.department, 11.5, True, BLUE),
            (self.tagline, 9.5, False, "475569"),
        ):
            if not text:
                continue
            ws.merge_cells(start_row=row, start_column=1, end_row=row, end_column=n)
            c = ws.cell(row, 1, text)
            c.font = Font(name="Calibri", size=size, bold=bold, color=color)
            c.alignment = Alignment(horizontal="center", vertical="center")
            ws.row_dimensions[row].height = size * 1.7
            row += 1
        ws.merge_cells(start_row=row, start_column=1, end_row=row, end_column=n)
        c = ws.cell(row, 1, heading)
        c.font = Font(name="Calibri", size=12, bold=True, color="FFFFFF")
        c.fill = _FILL(NAVY)
        c.alignment = Alignment(horizontal="center", vertical="center")
        ws.row_dimensions[row].height = 24
        row += 1
        meta = [
            ("Course", f"{self.req.master.course_code} - {self.req.master.course_name}"),
            ("Class", " | ".join(x for x in (self.klass, f"AY {self.year}" if self.year else "") if x)),
            ("Semester", self.sem),
            ("Faculty", self.faculty),
        ]
        half = max((n + 1) // 2, 2)
        pairs = [(meta[0], meta[1]), (meta[2], meta[3])]
        for left, right in pairs:
            ws.cell(row, 1, left[0]).font = Font(bold=True, color=BLUE)
            ws.merge_cells(start_row=row, start_column=2, end_row=row, end_column=max(half, 2))
            ws.cell(row, 2, left[1]).alignment = LEFT
            if n >= 4:
                ws.cell(row, half + 1, right[0]).font = Font(bold=True, color=BLUE)
                if n > half + 1:
                    ws.merge_cells(start_row=row, start_column=half + 2, end_row=row, end_column=n)
                    ws.cell(row, half + 2, right[1]).alignment = LEFT
            row += 1
        ws.page_setup.orientation = "landscape" if landscape else "portrait"
        ws.page_setup.fitToWidth = 1
        ws.page_setup.fitToHeight = 0
        ws.sheet_properties.pageSetUpPr = PageSetupProperties(fitToPage=True)
        ws.print_options.horizontalCentered = True
        ws.page_margins.left = ws.page_margins.right = 0.4
        ws._next = row + 1  # first free row (one blank row after the header block)
        return ws

    @staticmethod
    def title(ws: Worksheet, text: str, ncols: int) -> None:
        r = ws._next
        ws.merge_cells(start_row=r, start_column=1, end_row=r, end_column=ncols)
        c = ws.cell(r, 1, text)
        c.font = Font(bold=True, size=11, color=NAVY)
        c.fill = _FILL(SOFT)
        c.alignment = LEFT
        ws.row_dimensions[r].height = 20
        ws._next = r + 1

    @staticmethod
    def head(ws: Worksheet, labels: List[str], freeze: bool = False) -> int:
        r = ws._next
        for i, t in enumerate(labels, start=1):
            c = ws.cell(r, i, t)
            c.font = Font(bold=True, color="FFFFFF")
            c.fill = _FILL(BLUE)
            c.alignment = CENTER
            c.border = BORDER
        ws.row_dimensions[r].height = 32
        ws._next = r + 1
        if freeze:
            ws.freeze_panes = ws.cell(r + 1, 1)
        return r

    @staticmethod
    def row(ws: Worksheet, values: List[Any], bold: bool = False, fmt: Optional[str] = "0.00",
            left_cols: int = 1, fill: Optional[str] = None) -> int:
        r = ws._next
        for i, v in enumerate(values, start=1):
            c = ws.cell(r, i, v)
            c.border = BORDER
            c.alignment = LEFT if i <= left_cols else CENTER
            if bold:
                c.font = Font(bold=True)
            if fill:
                c.fill = _FILL(fill)
            if isinstance(v, float) and fmt:
                c.number_format = fmt
        ws._next = r + 1
        return r

    @staticmethod
    def status(cell, remark: str) -> None:
        r = (remark or "").lower()
        if r.startswith("attained"):
            cell.fill, cell.font = _FILL(GREEN_BG), Font(bold=True, color=GREEN_FG)
        elif r.startswith("not"):
            cell.fill, cell.font = _FILL(RED_BG), Font(bold=True, color=RED_FG)
        else:
            cell.fill, cell.font = _FILL(AMBER_BG), Font(bold=True, color=AMBER_FG)
        cell.alignment = CENTER

    def gap(self, ws: Worksheet, rows: int = 1) -> None:
        ws._next += rows

    # ── sheets ───────────────────────────────────────────────────────────────
    def rules_text(self) -> str:
        c, m = self.calc, self.req.master
        on = [_exam_label(k) for k, v in c.exam_weights_used.items() if v > 0]
        maxima = {
            "ISE1": float(self.req.ise1.max_marks),
            "ISE2": float(self.req.ise2.max_marks),
            "MSE": float(sum(q.max_marks for q in self.req.mse.questions)),
            "ESE": float(sum(q.max_marks for q in self.req.ese.questions)),
        }
        shown = [k for k in ("ISE1", "MSE", "ISE2", "ESE") if c.exam_weights_used.get(k, 0) > 0]
        marks = ", ".join(f"{_exam_label(k)} /{maxima[k]:g}" for k in shown)
        total = sum(maxima[k] for k in shown)
        return (
            f"Maximum marks: {marks or '-'} | Course total /{total:g} | "
            f"Pass mark {m.passing_threshold_percent:g}% of max marks | Level 3: more than {m.level3_cutoff_percent:g}% of students, "
            f"Level 2: more than {m.level2_cutoff_percent:g}%, Level 1: {m.level1_cutoff_percent:g}% or more | "
            f"Direct = average of {', '.join(on) or 'no exam'} | "
            f"Final = {round(c.direct_weight_used * 100)}% Direct + {round(c.indirect_weight_used * 100)}% Indirect | Target {self.target:g}"
        )

    def summary(self) -> None:
        c = self.calc
        ws = self.sheet("Summary", [16, 16, 16, 18, 14, 18], "CO-PO ATTAINMENT REPORT - SUMMARY")
        self.title(ws, "Rules used (fixed for this course)", 6)
        ws.merge_cells(start_row=ws._next, start_column=1, end_row=ws._next, end_column=6)
        cell = ws.cell(ws._next, 1, self.rules_text())
        cell.alignment = Alignment(wrap_text=True, vertical="top")
        ws.row_dimensions[ws._next].height = 62
        ws._next += 2
        self.title(ws, "Course outcome attainment", 6)
        self.head(ws, ["Course Outcome", "Direct", "Indirect (Survey)", "Final", "Target", "Status"])
        for b in c.co_attainments:
            has = b.has_direct_data
            r = self.row(ws, [
                b.co_id,
                round_half_up(b.direct_attainment, 2) if has else "-",
                round_half_up(b.indirect_attainment, 2) if b.survey_collected else "Not collected",
                round_half_up(b.final_attainment, 2) if has else "-",
                float(self.target), b.remark,
            ], bold=False)
            ws.cell(r, 4).font = Font(bold=True)
            self.status(ws.cell(r, 6), b.remark)
        self.gap(ws)
        overall_ok = c.overall_course_attainment >= self.target
        r = self.row(ws, ["Overall course attainment", "", "", round_half_up(c.overall_course_attainment, 2), float(self.target),
                          "Attained" if overall_ok else "Not Attained"], bold=True, fill=SOFT)
        self.status(ws.cell(r, 6), "Attained" if overall_ok else "Not Attained")
        ws.merge_cells(start_row=r, start_column=1, end_row=r, end_column=3)
        if c.warnings:
            self.gap(ws)
            self.title(ws, "Notes", 6)
            for w in c.warnings:
                ws.merge_cells(start_row=ws._next, start_column=1, end_row=ws._next, end_column=6)
                ws.cell(ws._next, 1, f"- {w}").alignment = LEFT
                ws.row_dimensions[ws._next].height = 30
                ws._next += 1
        self.signatures(ws, 6)

    def signatures(self, ws: Worksheet, ncols: int) -> None:
        """Names that are signed under the report (only the ones that were given)."""
        people = [
            (self.h.get("instructorName") or self.faculty, "Course Instructor"),
            (self.h.get("expert1", ""), "Course Expert 1"),
            (self.h.get("expert2", ""), "Course Expert 2"),
            (self.h.get("hodName", ""), "Head of Department"),
        ]
        people = [(n, role) for n, role in people if role == "Head of Department" or n]
        if not people:
            return
        ws._next += 2
        per = max(ncols // len(people), 1)
        r = ws._next
        for i, (name, role) in enumerate(people):
            c1 = 1 + i * per
            c2 = ncols if i == len(people) - 1 else c1 + per - 1
            if c2 > c1:
                ws.merge_cells(start_row=r, start_column=c1, end_row=r, end_column=c2)
                ws.merge_cells(start_row=r + 1, start_column=c1, end_row=r + 1, end_column=c2)
            ws.cell(r, c1, name or " ").alignment = CENTER
            ws.cell(r, c1).border = Border(bottom=Side(style="thin", color="64748B"))
            cell = ws.cell(r + 1, c1, role)
            cell.alignment = CENTER
            cell.font = Font(bold=True, color=BLUE, size=9.5)
        ws.row_dimensions[r].height = 34
        ws._next = r + 2

    def direct(self) -> None:
        c = self.calc
        exams = [k for k in ("ISE1", "MSE", "ISE2", "ESE") if c.exam_weights_used.get(k, 0) > 0]
        ws = self.sheet("Direct Attainment", [16] + [14] * len(exams) + [18], "DIRECT CO ATTAINMENT (average of all exams)")
        self.title(ws, "Level of each exam for every CO ('-' = that exam did not test the CO)", len(exams) + 2)
        self.head(ws, ["Course Outcome"] + [_exam_label(k) for k in exams] + ["Direct Attainment"])
        getter = {"ISE1": lambda b: b.ise1_level, "ISE2": lambda b: b.ise2_level,
                  "MSE": lambda b: b.mse_level, "ESE": lambda b: b.ese_level}
        for b in c.co_attainments:
            vals: List[Any] = []
            for k in exams:
                v = getter[k](b)
                vals.append(float(v) if v is not None else "-")
            r = self.row(ws, [b.co_id] + vals + [round_half_up(b.direct_attainment, 2) if b.has_direct_data else "-"])
            ws.cell(r, len(exams) + 2).font = Font(bold=True)
            ws.cell(r, len(exams) + 2).fill = _FILL(SOFT)
        self.gap(ws)
        ws.merge_cells(start_row=ws._next, start_column=1, end_row=ws._next, end_column=len(exams) + 2)
        ws.cell(ws._next, 1, "Direct attainment of a CO = plain average of the levels of the exams that tested it.").alignment = LEFT

    def exam_details(self) -> None:
        c, m, req = self.calc, self.req.master, self.req
        ws = self.sheet("Exam Details", [30, 11, 10, 11, 11, 13, 12, 12], "EXAM-WISE DETAILS")
        heads = ["Exam / Question", "Mapped CO", "Max Marks", "Pass Marks", "Attempted", "Passed", "% Passed", "Level"]

        def block(name: str, rows: List[List[Any]]):
            if not rows:
                return
            self.title(ws, name, 8)
            self.head(ws, heads)
            for rv in rows:
                r = self.row(ws, rv, fmt="0.00")
                ws.cell(r, 8).font = Font(bold=True)
            self.gap(ws)

        def ise_row(label, exam, st):
            return [label, ", ".join(exam.mapped_cos or ([exam.mapped_co] if exam.mapped_co else [])) or "-",
                    float(exam.max_marks), round(m.passing_threshold_percent / 100 * exam.max_marks, 2),
                    st.attempted_count, st.scoring_50_count, round_half_up(st.scoring_50_percentage, 2), f"Level {st.attainment_level}"]

        def q_rows(prefix, items):
            return [[f"{prefix} {q.question_id}", q.co_tag or "-", float(q.max_marks),
                     round(m.passing_threshold_percent / 100 * q.max_marks, 2),
                     q.stats.attempted_count, q.stats.scoring_50_count,
                     round_half_up(q.stats.scoring_50_percentage, 2), f"Level {q.stats.attainment_level}"] for q in items]

        on = lambda k: c.exam_weights_used.get(k, 0) > 0  # noqa: E731
        if on("ISE1"):
            block("ISE 1", [ise_row("ISE 1 (total)", req.ise1, c.ise1_stats)])
        if on("MSE"):
            block("MSE (question-wise)", q_rows("MSE", c.mse_question_stats))
        if on("ISE2"):
            block("ISE 2", [ise_row("ISE 2 (total)", req.ise2, c.ise2_stats)])
        if on("ESE"):
            block("ESE (question-wise)", q_rows("ESE", c.ese_question_stats))

    def survey(self) -> None:
        ws = self.sheet("Exit Survey", [16, 18, 14, 14, 16, 18], "COURSE EXIT SURVEY (INDIRECT ATTAINMENT)")
        self.title(ws, "Strongly Agree = 3, Agree = 2, Neutral = 1; score = weighted average of responses", 6)
        self.head(ws, ["Course Outcome", "Strongly Agree (3)", "Agree (2)", "Neutral (1)", "Total Responses", "Indirect Score"])
        by = {r.co_id: r for r in self.req.survey.responses}
        for co in self.calc.co_ids:
            r = by.get(co)
            c3, c2, c1 = (r.strongly_agree_3, r.agree_2, r.neutral_1) if r else (0, 0, 0)
            tot = c3 + c2 + c1
            self.row(ws, [co, c3, c2, c1, tot, round_half_up((3 * c3 + 2 * c2 + c1) / tot, 2) if tot else "Not collected"])

    def final_co(self) -> None:
        c = self.calc
        nco = len(c.co_attainments)
        ws = self.sheet("Final CO Attainment", [16, 14, 14, 14, 12, 14, 16, 3, 8] + [8] * nco + [8],
                        "FINAL CO ATTAINMENT", span=7)
        self.title(ws, f"Final = {round(c.direct_weight_used * 100)}% Direct + {round(c.indirect_weight_used * 100)}% Indirect", 7)
        head_row = self.head(ws, ["Course Outcome", "Direct", "Indirect (Survey)", "Final", "Target", "Gap (Final - Target)", "Status"])
        first = head_row + 1
        for b in c.co_attainments:
            has = b.has_direct_data
            r = self.row(ws, [
                b.co_id, round_half_up(b.direct_attainment, 2) if has else "-",
                round_half_up(b.indirect_attainment, 2) if b.survey_collected else "Not collected",
                round_half_up(b.final_attainment, 2) if has else "-", float(self.target),
                round_half_up(b.gap, 2) if has else "-", b.remark,
            ])
            ws.cell(r, 4).font = Font(bold=True)
            self.status(ws.cell(r, 7), b.remark)
        n = len(c.co_attainments)
        # Helper numbers for the chart (to the right of the table): one column per CO, so the
        # chart legend can name every CO in its own colour.
        ws.cell(head_row, 9, "CO")
        for k, b in enumerate(c.co_attainments):
            ws.cell(head_row, 10 + k, b.co_id)
        ws.cell(head_row, 10 + n, "Target")
        for cc in range(9, 11 + n):
            ws.cell(head_row, cc).font = Font(bold=True, color="64748B", size=9)
        for k, b in enumerate(c.co_attainments):
            rr = first + k
            ws.cell(rr, 9, b.co_id)
            if b.has_direct_data or b.survey_collected:
                ws.cell(rr, 10 + k, round_half_up(b.final_attainment, 2))
            ws.cell(rr, 10 + n, float(self.target))
            for cc in range(9, 11 + n):
                ws.cell(rr, cc).font = Font(color="64748B", size=9)
        if n:
            bar = BarChart()
            bar.type = "col"
            bar.title = "Final CO attainment (each CO in its own colour) vs target"
            bar.y_axis.title = "Attainment level (0-3)"
            bar.y_axis.scaling.min, bar.y_axis.scaling.max = 0, 3
            bar.overlap = 100
            bar.gapWidth = 60
            bar.add_data(Reference(ws, min_col=10, max_col=9 + n, min_row=head_row, max_row=head_row + n), titles_from_data=True)
            bar.set_categories(Reference(ws, min_col=9, min_row=first, max_row=head_row + n))
            for i, ser in enumerate(bar.series):
                col = CO_COLORS[i % len(CO_COLORS)]
                ser.graphicalProperties.solidFill = col
                ser.graphicalProperties.line.solidFill = col
                ser.dLbls = DataLabelList()
                ser.dLbls.showVal = True
                ser.dLbls.showSerName = ser.dLbls.showCatName = ser.dLbls.showLegendKey = False
            line = LineChart()
            line.add_data(Reference(ws, min_col=10 + n, min_row=head_row, max_row=head_row + n), titles_from_data=True)
            line.series[0].graphicalProperties.line.solidFill = "DC2626"
            line.series[0].graphicalProperties.line.dashStyle = "dash"
            line.series[0].marker.symbol = "none"
            bar += line
            bar.legend.position = "r"
            bar.height, bar.width = 9, 20
            ws.add_chart(bar, f"A{head_row + n + 3}")

    def matrix(self) -> None:
        c = self.calc
        ncols = 1 + len(PO_NAMES) + 1
        ws = self.sheet("CO-PO Matrix", [14] + [7.5] * len(PO_NAMES) + [16], "FINAL CO-PO / PSO ATTAINMENT MATRIX")
        self.title(ws, "Correlation (1 = Low, 2 = Medium, 3 = High) with the Final CO attainment; PO attainment = sum(correlation x Final CO) / sum(correlation)", ncols)
        self.head(ws, ["CO"] + PO_NAMES + ["Final CO Attainment"])
        mat = [list(r) for r in self.req.matrix.matrix]
        for i, b in enumerate(c.co_attainments):
            row_vals = mat[i] if i < len(mat) else [0] * len(PO_NAMES)
            r = self.row(ws, [b.co_id] + [v if v else "-" for v in row_vals[:len(PO_NAMES)]] +
                         [round_half_up(b.final_attainment, 2) if b.has_direct_data else "No data"])
            ws.cell(r, ncols).font = Font(bold=True)
            ws.cell(r, ncols).fill = _FILL(SOFT)
            for j, v in enumerate(row_vals[:len(PO_NAMES)], start=2):
                if v == 3:
                    ws.cell(r, j).fill = _FILL("DBEAFE")
                elif v == 2:
                    ws.cell(r, j).fill = _FILL("ECFDF5")
                elif v == 1:
                    ws.cell(r, j).fill = _FILL("FEFCE8")
        by_po = {p.po_name: p for p in c.po_attainments}
        self.row(ws, ["Sum of correlation"] + [by_po[n].correlation_sum if n in by_po else 0 for n in PO_NAMES] + [""], bold=True, fmt=None)
        r = self.row(ws, ["PO / PSO Attainment"] + [
            round_half_up(by_po[n].po_attainment, 2) if n in by_po and by_po[n].po_attainment is not None else "-" for n in PO_NAMES
        ] + [round_half_up(c.overall_course_attainment, 2)], bold=True, fill=SOFT)
        ws.cell(r, ncols).fill = _FILL(SOFT)

    def po_sheet(self) -> None:
        c = self.calc
        ws = self.sheet("PO-PSO Attainment", [16, 16, 18, 20, 18], "PO / PSO ATTAINMENT")
        head_row = self.head(ws, ["Outcome", "Sum of Correlation", "Average Correlation", "Attainment (0-3)", "Status"])
        for p in c.po_attainments:
            att = p.po_attainment
            status = "Not mapped" if att is None else ("Attained" if att >= self.target else "Not Attained")
            r = self.row(ws, [p.po_name, p.correlation_sum, round(p.average_correlation, 2),
                              round_half_up(att, 2) if att is not None else "Not mapped", status])
            ws.cell(r, 4).font = Font(bold=True)
            if att is not None:
                self.status(ws.cell(r, 5), status)
        m = len(c.po_attainments)
        if m:
            chart = BarChart()
            chart.type = "col"
            chart.title = "PO / PSO attainment"
            chart.y_axis.title = "Attainment level (0-3)"
            chart.y_axis.scaling.min, chart.y_axis.scaling.max = 0, 3
            chart.add_data(Reference(ws, min_col=4, min_row=head_row, max_row=head_row + m), titles_from_data=True)
            chart.set_categories(Reference(ws, min_col=1, min_row=head_row + 1, max_row=head_row + m))
            chart.varyColors = False
            for i, p in enumerate(c.po_attainments):  # POs blue, PSOs orange
                pt = DataPoint(idx=i)
                col = "F97316" if p.po_name.startswith("PSO") else "1D4ED8"
                pt.graphicalProperties.solidFill = col
                pt.graphicalProperties.line.solidFill = col
                chart.series[0].dPt.append(pt)
            chart.legend = None
            chart.height, chart.width = 8.5, 22
            ws.add_chart(chart, f"A{head_row + m + 3}")

    def marks(self) -> None:
        req, c = self.req, self.calc
        on = lambda k: c.exam_weights_used.get(k, 0) > 0  # noqa: E731
        cols: List[tuple] = []  # (label, getter(roll)->value)
        if on("ISE1"):
            d = {s.roll_no: s.marks for s in req.ise1.scores}
            cols.append((f"ISE 1\n(/{req.ise1.max_marks:g})", lambda r, d=d: d.get(r)))
        for exam_key, ex in (("MSE", req.mse), ("ESE", req.ese)):
            if not on(exam_key) or exam_key == "ESE":
                continue
            by = {s.roll_no: s.scores for s in ex.student_scores}
            for q in ex.questions:
                cols.append((f"MSE {q.question_id}\n{q.co_tag or '-'} (/{q.max_marks:g})", lambda r, by=by, q=q: (by.get(r) or {}).get(q.question_id)))
        if on("ISE2"):
            d2 = {s.roll_no: s.marks for s in req.ise2.scores}
            cols.append((f"ISE 2\n(/{req.ise2.max_marks:g})", lambda r, d=d2: d.get(r)))
        if on("ESE"):
            by = {s.roll_no: s.scores for s in req.ese.student_scores}
            for q in req.ese.questions:
                cols.append((f"ESE {q.question_id}\n{q.co_tag or '-'} (/{q.max_marks:g})", lambda r, by=by, q=q: (by.get(r) or {}).get(q.question_id)))
        widths = [6, 11, 26] + [10] * len(cols)
        ws = self.sheet("Student Marks", widths, "STUDENT-WISE MARKS (blank = not attempted)")
        self.head(ws, ["Sr", "Roll No", "Student Name"] + [x[0] for x in cols], freeze=True)
        ws.row_dimensions[ws._next - 1].height = 44
        for s in self.roster:
            vals = [s.sr_no, s.roll_no, s.name] + [g(s.roll_no) for _, g in cols]
            r = self.row(ws, vals, fmt="0.##", left_cols=3)
            ws.cell(r, 1).alignment = CENTER
            ws.cell(r, 2).alignment = CENTER

    def build(self) -> bytes:
        self.summary()
        self.direct()
        self.exam_details()
        self.survey()
        self.final_co()
        self.matrix()
        self.po_sheet()
        self.marks()
        stream = io.BytesIO()
        self.wb.save(stream)
        return stream.getvalue()


def build_copo_workbook(req, calc_report, roster, header: Optional[Dict[str, str]] = None) -> bytes:
    """Nicely formatted multi-sheet workbook. `header` = the college details the faculty edited."""
    return _Book(req, calc_report, roster, header or {}).build()
