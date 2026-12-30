"""
Excel workbook for the CO-PO attainment report - an exact copy of the faculty's own attainment workbook.

The faculty workbook is the template (see copo_template.py): the sheets, their order, fonts, fills, borders,
merged cells, column widths, row heights and the fixed wording are copied from it. The app only fills in the
numbers and the names that belong to the course / college.

Sheets: MASTER, Roll Call, ISE 1, ISE 2, MSE, ESE, Direct CO Attainment, Indirect Course Exit Survey,
Final CO Attainment, CO-PO Matrix (+ a small "Rules" sheet).

Every calculated cell is a live Excel formula (like the faculty workbook), so editing a mark, a maximum mark,
a survey count, a CO-PO number or a rule recalculates the whole workbook. The rules the faculty workbook
hard-codes inside its formulas (pass mark, level cut-offs, weights, target) live on the Rules sheet.
The values the app shows come from CopoCalculator; the tests recalculate this file and compare both.
"""
from __future__ import annotations

import io
from copy import copy
from typing import Any, Dict, List, Optional

from openpyxl import Workbook
from openpyxl.cell.rich_text import CellRichText, TextBlock
from openpyxl.cell.text import InlineFont
from openpyxl.chart import BarChart, LineChart, Reference
from openpyxl.chart.label import DataLabelList
from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
from openpyxl.utils import get_column_letter
from openpyxl.workbook.properties import CalcProperties
from openpyxl.worksheet.properties import PageSetupProperties
from openpyxl.worksheet.worksheet import Worksheet

from app.services.copo_template import (SPEC, RowMap, clone_sheet, collapsed, copy_style, copy_widths,
                                        load_template)

PO_NAMES = [f"PO{i}" for i in range(1, 13)] + ["PSO1", "PSO2"]
CO_COLORS = ["1D4ED8", "F97316", "16A34A", "9333EA", "0891B2", "DC2626", "CA8A04", "DB2777", "4B5563", "65A30D"]
INPUT_FILL, INPUT_FONT = "FFF9DB", "1D4ED8"
BLACK = "000000"
TNR = "Times New Roman"
_THIN = Side(style="thin", color=BLACK)
BOX = Border(left=_THIN, right=_THIN, top=_THIN, bottom=_THIN)

T = {   # template sheet names
    "master": "MASTER", "roll": "Roll Call", "ISE1": "ISE 1-A B C", "ISE2": "ISE 2-A B C", "MSE": "MSE-A B C",
    "ESE": "ESE-A B C", "direct": "Direct CO Attainment", "survey": "Indirect Course Exit Survey",
    "final": "Final CO Attainment", "matrix": "CO-PO Matrix",
}
EXAM_SHORT = {"ISE1": "ISE 1", "ISE2": "ISE 2", "MSE": "MSE", "ESE": "ESE"}


def q(name: str) -> str:
    """Sheet name as written inside a formula."""
    return "'" + name.replace("'", "''") + "'"


def L(col: int) -> str:
    return get_column_letter(col)


def join_cos(cos: List[str]) -> str:
    """CO1, CO2 and CO3"""
    return cos[0] if len(cos) == 1 else (", ".join(cos[:-1]) + " and " + cos[-1] if cos else "")


class _Book:
    def __init__(self, req, calc, roster, header: Dict[str, str]):
        self.req, self.calc, self.roster = req, calc, list(roster or [])
        self.h = {k: (v or "").strip() for k, v in (header or {}).items()}
        m = req.master
        self.m = m
        self.college = self.h.get("collegeName") or ""
        self.department = self.h.get("department") or (m.department or "")
        self.klass = self.h.get("className", "")
        self.year = self.h.get("academicYear") or m.academic_year
        self.sem = self.h.get("semester") or m.semester
        self.faculty = self.h.get("instructorName") or self.h.get("facultyName") or (m.faculty_name or "")
        self.divisions = self.h.get("divisions") or "A B C"
        self.cos: List[str] = list(calc.co_ids)
        self.n = len(self.cos)
        self.N = len(self.roster)
        self.rows_n = max(self.N, 1)
        self.tpl = load_template()
        self.wb = Workbook()
        self.wb.remove(self.wb.active)
        self.RS: Dict[str, str] = {}
        self.on = {k: calc.exam_weights_used.get(k, 0) > 0 for k in ("ISE1", "MSE", "ISE2", "ESE")}
        self.name = dict(T)
        self.name["ISE1"] = f"ISE 1-{self.divisions}"[:31]
        self.name["ISE2"] = f"ISE 2-{self.divisions}"[:31]
        self.name["MSE"] = f"MSE-{self.divisions}"[:31]
        self.name["ESE"] = f"ESE-{self.divisions}"[:31]

    # ═══ template helpers ═════════════════════════════════════════════════════
    def make(self, key: str, counts: List[int], dst_cols: int, colsrc=None, merge_cols=None, widthmap=None,
             landscape: bool = False):
        """Create the sheet `key` from its template; returns (ws, rows) - rows maps ORIGINAL template rows."""
        tname = T[key]
        spec = SPEC[tname]
        src = self.tpl[tname]
        segs = spec["segs"]
        rows_c = RowMap(collapsed(segs), counts)
        rows = RowMap(segs, counts)
        ws = self.wb.create_sheet(self.name[key])
        clone_sheet(src, ws, rows_c, dst_cols, colsrc or (lambda dc, sr: dc), True, merge_cols)
        copy_widths(src, ws, widthmap or (lambda c: c), dst_cols)
        ws.page_setup.orientation = "landscape" if landscape else "portrait"
        ws.page_setup.fitToWidth = 1
        ws.page_setup.fitToHeight = 0
        ws.sheet_properties.pageSetUpPr = PageSetupProperties(fitToPage=True)
        ws.page_margins.left = ws.page_margins.right = 0.4
        return ws, rows

    def src_cell(self, key: str, orig_row: int, col: int):
        """A cell of the template, addressed with the row number of the ORIGINAL workbook."""
        tname = T[key]
        spec = SPEC[tname]
        r = RowMap(spec["segs"], [1] * sum(1 for x in spec["segs"] if x[2])).dst(orig_row)
        return self.tpl[tname].cell(r, col)

    @staticmethod
    def setv(ws: Worksheet, r: int, c: int, value: Any, fmt: Optional[str] = None, only_general: bool = True):
        cell = ws.cell(r, c)
        cell.value = value
        if fmt and (not only_general or cell.number_format == "General"):
            cell.number_format = fmt
        return cell

    def subject_line(self) -> str:
        parts = [f"Subject: {self.m.course_name}"]
        if self.klass:
            parts.append(f"Class: {self.klass}")
        yr = f"Year: {self.year}" if self.year else ""
        if yr and self.sem:
            yr += f" ({self.sem})"
        if yr:
            parts.append(yr)
        return "      ".join(parts)

    def banner(self, ws: Worksheet, rows: RowMap, r1: int = 1, subject_row: Optional[int] = 3) -> None:
        self.setv(ws, rows.dst(r1), 1, self.college)
        self.setv(ws, rows.dst(r1 + 1), 1, self.department)
        if subject_row:
            self.setv(ws, rows.dst(subject_row), 1, self.subject_line())

    # ═══ RULES (the numbers the faculty workbook hard-codes inside its formulas) ═══
    def rules_sheet(self) -> None:
        m, c = self.m, self.calc
        ws = self.wb.create_sheet("Rules")
        ws.column_dimensions["A"].width = 66
        ws.column_dimensions["B"].width = 14

        def font(b=False, color=BLACK, size=11, name=TNR):
            return Font(name=name, size=size, bold=b, color=color)
        ws.merge_cells("A1:B1")
        ws["A1"] = "Attainment rules (change a yellow cell and the whole workbook recalculates)"
        ws["A1"].font = font(True, size=12)
        for col, t in ((1, "Rule"), (2, "Value")):
            cell = ws.cell(3, col, t)
            cell.font, cell.border = font(True), BOX
            cell.alignment = Alignment(horizontal="left" if col == 1 else "center")
        items = [
            ("pass", "Pass mark (% of the maximum marks of the exam / question)", float(m.passing_threshold_percent)),
            ("ref", "Reference mark (% of maximum marks) shown in the 50% rows", 50.0),
            ("l3", "Level 3 when % of students who passed is MORE than", float(m.level3_cutoff_percent)),
            ("l2", "Level 2 when % of students who passed is MORE than", float(m.level2_cutoff_percent)),
            ("l1", "Level 1 when % of students who passed is AT LEAST", float(m.level1_cutoff_percent)),
            ("wd", "Direct attainment weight (0 to 1)", float(c.direct_weight_used)),
            ("wi", "Indirect attainment weight (0 to 1)", float(c.indirect_weight_used)),
            ("target", "Target attainment (0 to 3)", float(m.target_attainment)),
        ]
        r = 4
        for key, label, value in items:
            a = ws.cell(r, 1, label)
            a.font, a.border = font(), BOX
            b = ws.cell(r, 2, value)
            b.font, b.border = font(True, INPUT_FONT, name="Calibri"), BOX
            b.fill = PatternFill(start_color=INPUT_FILL, end_color=INPUT_FILL, fill_type="solid")
            b.alignment = Alignment(horizontal="center")
            self.RS[key] = f"Rules!$B${r}"
            r += 1
        a = ws.cell(r, 1, "Total strength (students in the class = rows of the Roll Call sheet)")
        a.font, a.border = font(), BOX
        roll = f"{q(self.name['roll'])}!$B$7:$B${6 + self.N}"
        b = ws.cell(r, 2, f"=COUNTA({roll})" if self.N else int(self.req.total_strength or 0))
        b.font, b.border = font(True, name="Calibri"), BOX
        b.alignment = Alignment(horizontal="center")
        self.RS["strength"] = f"Rules!$B${r}"
        r += 2
        ws.cell(r, 1, "How the attainment is calculated").font = font(True)
        notes = [
            "Pass mark of an exam / question = Pass mark % x its maximum marks.",
            "% Passed = students at or above the pass mark, out of the students who attempted.",
            "Level 3 / 2 / 1 / 0 from the Level cut-offs above. An ISE level counts for a CO only if the CO is mapped and someone attempted.",
            "MSE / ESE level of a CO = average of the levels of its questions that were attempted.",
            "Direct = average of the levels of the conducted exams that tested the CO.",
            "Final = Direct weight x Direct + Indirect weight x Indirect (only Direct when no survey was collected).",
            "PO / PSO attainment = sum(CO-PO correlation x Final CO) / sum(correlation) over the COs that have data.",
        ]
        for t in notes + [f"Note at export: {w}" for w in (self.calc.warnings or [])]:
            r += 1
            ws.merge_cells(start_row=r, start_column=1, end_row=r, end_column=2)
            cell = ws.cell(r, 1, t)
            cell.font = font(size=10)
            cell.alignment = Alignment(wrap_text=True, vertical="top")
            ws.row_dimensions[r].height = 28 if len(t) > 80 else 15

    def level_f(self, pct: str, attempted: str) -> str:
        R = self.RS
        return f'=IF({attempted}>0,IF({pct}>{R["l3"]},3,IF({pct}>{R["l2"]},2,IF({pct}>={R["l1"]},1,0))),"")'

    def stat_label_formulas(self) -> Dict[int, str]:
        """Labels of the statistics rows (offset from the first statistics row) that follow the rules."""
        R = self.RS
        return {
            2: f'="No. of Students score more than "&ROUND({R["ref"]},2)&"%"',
            4: f'="No. of Students score more than "&ROUND({R["pass"]},2)&"%"',
        }

    def level_line_formulas(self) -> List[str]:
        R = self.RS
        tail = " student score more than average marks for CO"
        return [
            f'="3- "&ROUND({R["l3"]}+1,0)&"-100%{tail}"',
            f'="2- "&ROUND({R["l2"]}+1,0)&"-"&ROUND({R["l3"]},0)&"%{tail} "',
            f'="1- "&ROUND({R["l1"]},0)&"-"&ROUND({R["l2"]},0)&"%{tail}"',
        ]

    def stat_block(self, ws: Worksheet, col: int, first: int, last: int, max_ref: str, top: int) -> Dict[str, int]:
        """Attempted .. % of attainment rows of one marks column (formulas)."""
        R = self.RS
        cl = L(col)
        rng = f"${cl}${first}:${cl}${last}"
        a, pa, cr, pr, cp, pp = (top + i for i in range(6))
        self.setv(ws, a, col, f'=COUNTIF({rng},">=0")', "0", False)
        self.setv(ws, pa, col, f"=ROUND({cl}{a}*100/MAX({R['strength']},{cl}{a},1),2)", "0.00")
        self.setv(ws, cr, col, f'=COUNTIF({rng},">="&ROUND({R["ref"]}/100*{max_ref},10))', "0", False)
        self.setv(ws, pr, col, f"=IF({cl}{a}>0,ROUND(100*{cl}{cr}/{cl}{a},2),0)", "0.00")
        self.setv(ws, cp, col, f'=COUNTIF({rng},">="&ROUND({R["pass"]}/100*{max_ref},10))', "0", False)
        self.setv(ws, pp, col, f"=IF({cl}{a}>0,ROUND(100*{cl}{cp}/{cl}{a},2),0)", "0.00")
        return {"att": a, "ref": pr, "pass": pp}

    def student_cells(self, ws: Worksheet, r: int, i: int, s) -> None:
        pass

    # ═══ MASTER ═══════════════════════════════════════════════════════════════
    def master_sheet(self) -> None:
        n = self.n
        ws, rows = self.make("master", [n, n], 15, landscape=True)
        self.setv(ws, 1, 1, self.college)
        self.setv(ws, 2, 1, self.department)
        for i, v in enumerate((self.m.course_name, self.m.course_code, self.klass, self.year, self.sem)):
            self.setv(ws, 4 + i, 2, v or "")
        cell = ws.cell(10, 1)
        f = cell.font
        cell.value = CellRichText(TextBlock(InlineFont(rFont=f.name, sz=f.sz, b=True), "Course Outcomes: "),
                                  TextBlock(InlineFont(rFont=f.name, sz=f.sz, b=False),
                                            "At the end of the course the student will be able to:"))
        descs = list(getattr(self.req, "co_descriptions", []) or [])
        for i, co in enumerate(self.cos):
            text = descs[i] if i < len(descs) else ""
            if ":" in text and text.split(":", 1)[0].strip().upper() == co.upper():
                text = text.split(":", 1)[1]
            r = rows.dst(12, i)
            self.setv(ws, r, 1, co)
            self.setv(ws, r, 2, text.strip())
            if len(text) > 130:
                ws.row_dimensions[r].height = 31.5
            elif ws.row_dimensions[r].height and ws.row_dimensions[r].height > 20:
                ws.row_dimensions[r].height = 15.75
        mat = [list(x) for x in self.req.matrix.matrix]
        first = rows.dst(21, 0)
        for i, co in enumerate(self.cos):
            r = first + i
            self.setv(ws, r, 1, co)
            vals = mat[i] if i < len(mat) else []
            for j in range(len(PO_NAMES)):
                v = vals[j] if j < len(vals) else 0
                cell = self.setv(ws, r, 2 + j, int(v) if v and v > 0 else 0)
                cell.number_format = '0;-0;"-"'
        last = first + n - 1
        avg_r = rows.dst(26)
        for j in range(len(PO_NAMES)):
            col = f"{L(2 + j)}{first}:{L(2 + j)}{last}"
            self.setv(ws, avg_r, 2 + j, f'=IF(COUNTIF({col},">0")=0,"",SUM({col})/COUNTIF({col},">0"))', "0.00")
        people = [(self.faculty, "Course Faculty"), (self.h.get("expert1", ""), "Course Expert 1"),
                  (self.h.get("expert2", ""), "Course Expert 2"), (self.h.get("hodName", ""), "Head of Department")]
        people = [(a, b) for a, b in people if a]
        if people:
            w = max(max(len(a) for a, _ in people), 20) + 14
            self.setv(ws, rows.dst(30), 1, "".join(a.center(w) for a, _ in people).rstrip())
            self.setv(ws, rows.dst(31), 1, "".join(f"({b})".center(w) for _, b in people).rstrip())
        self.map_first = first

    # ═══ ROLL CALL ════════════════════════════════════════════════════════════
    def roll_sheet(self) -> None:
        ws, rows = self.make("roll", [self.rows_n], 7)
        self.setv(ws, 1, 2, self.college)
        self.setv(ws, 2, 2, self.department)
        self.setv(ws, 3, 2, f"AY {self.year}" if self.year else "")
        self.setv(ws, 5, 2, self.klass)
        for i, s in enumerate(self.roster):
            r = 7 + i
            self.setv(ws, r, 1, getattr(s, "sr_no", i + 1) or i + 1)
            self.setv(ws, r, 2, getattr(s, "roll_no", ""))
            self.setv(ws, r, 3, getattr(s, "name", ""))
            self.setv(ws, r, 4, getattr(s, "prn", None) or "")

    # ═══ ISE 1 / ISE 2 ════════════════════════════════════════════════════════
    def ise_sheet(self, key: str, ex) -> Dict[str, Any]:
        R, n, N = self.RS, self.n, self.rows_n
        mapped = list(ex.mapped_cos or ([ex.mapped_co] if ex.mapped_co else []))
        ws, rows = self.make(key, [N, n], 10)
        name = self.name[key]
        self.banner(ws, rows)
        self.setv(ws, 7, 5, self.m.course_code)
        self.setv(ws, 8, 5, self.m.course_name)
        self.setv(ws, 9, 5, EXAM_SHORT[key])
        self.setv(ws, 11, 5, float(ex.max_marks))
        first, last = 12, 11 + N
        marks = {s.roll_no: s.marks for s in ex.scores}
        for i, s in enumerate(self.roster):
            r = first + i
            self.setv(ws, r, 1, getattr(s, "sr_no", i + 1) or i + 1)
            self.setv(ws, r, 2, s.roll_no)
            self.setv(ws, r, 3, s.name)
            self.setv(ws, r, 4, getattr(s, "prn", None) or "")
            self.setv(ws, r, 5, marks.get(s.roll_no))
        top = rows.dst(256)
        for off, f in self.stat_label_formulas().items():
            self.setv(ws, top + off, 1, f)
        st = self.stat_block(ws, 5, first, last, "$E$11", top)
        self.setv(ws, st["ref"], 6, self.level_f(f"E{st['ref']}", f"E{st['att']}"), "0")
        self.setv(ws, st["pass"], 6, self.level_f(f"E{st['pass']}", f"E{st['att']}"), "0")
        lvl = rows.dst(264)
        self.setv(ws, lvl, 1, f"{'ISE and MSE Attainment'} ({join_cos(mapped) or 'no CO mapped'}) = ")
        self.setv(ws, lvl, 5, f"=F{st['pass']}", "0")
        for i, f in enumerate(self.level_line_formulas()):
            self.setv(ws, rows.dst(267 + i), 1, f)
        has_level_col = bool(self.src_cell(key, 271, 10).value)
        for i, co in enumerate(self.cos):
            r = rows.dst(272, i)
            self.setv(ws, r, 1, co)
            if co in mapped:
                self.setv(ws, r, 3, f'=IF(ISNUMBER(F{st["pass"]}),E{st["pass"]},"")', "0.00")
                self.setv(ws, r, 9, f'=IFERROR(AVERAGE(C{r}:H{r}),"")', "0.00")
                if has_level_col:
                    self.setv(ws, r, 10, f'=IF(ISNUMBER(I{r}),F{st["pass"]},"")', "0")
        self.setv(ws, rows.dst(277), 2, f'="Threshold "&ROUND({R["pass"]},2)&"%"')
        return {"level": f"{q(name)}!$E${lvl}", "mapped": mapped}

    # ═══ MSE / ESE ════════════════════════════════════════════════════════════
    def qsheet(self, key: str, ex) -> Dict[str, Any]:
        R, n, N = self.RS, self.n, self.rows_n
        tname = T[key]
        spec = SPEC[tname]
        qs = list(ex.questions)
        nq = max(len(qs), 1)
        q1, nq_src = spec["qcol"], spec["nq"]
        tot_c, att_c = q1 + nq, q1 + nq + 1
        src_tot, src_att = q1 + nq_src, q1 + nq_src + 1
        segs = spec["segs"]
        hdr = segs[0][1]                    # last row of the top block = max-marks row; header is 3 rows above
        max_r, co_r, hdr_r = hdr, hdr - 1, hdr - 2

        def colsrc(dc: int, sr: int) -> Optional[int]:
            if dc < q1:
                return dc
            if dc < tot_c:
                return q1
            if dc == tot_c:
                return src_tot
            if dc == att_c:
                return src_att
            return None

        def wmap(dc: int) -> Optional[int]:
            return colsrc(dc, 0)

        def mcols(a: int, b: int):
            return (a, att_c if b == src_att else b)

        ws, rows = self.make(key, [N, n], att_c, colsrc, mcols, wmap, landscape=True)
        self.banner(ws, rows)
        first, last = segs[0][1] + 1, segs[0][1] + N
        for j, qq in enumerate(qs):
            c = q1 + j
            text = (getattr(qq, "text", "") or "").strip()
            self.setv(ws, hdr_r, c, f"{qq.question_id}. {text}" if text else qq.question_id)
            self.setv(ws, co_r, c, qq.co_tag)
            self.setv(ws, max_r, c, float(qq.max_marks))
        by = {s.roll_no: s.scores for s in ex.student_scores}
        for i, s in enumerate(self.roster):
            r = first + i
            parts = (s.name or "").split(" ", 1)
            self.setv(ws, r, 1, getattr(s, "sr_no", i + 1) or i + 1)
            self.setv(ws, r, 3, s.roll_no)
            self.setv(ws, r, 4, getattr(s, "prn", None) or "")
            self.setv(ws, r, 5, parts[0])
            self.setv(ws, r, 6, parts[1] if len(parts) > 1 else "")
            for j, qq in enumerate(qs):
                self.setv(ws, r, q1 + j, (by.get(s.roll_no) or {}).get(qq.question_id))
            rg = f"{L(q1)}{r}:{L(q1 + nq - 1)}{r}"
            self.setv(ws, r, tot_c, f'=IF(COUNT({rg})=0,"",SUM({rg}))')
            self.setv(ws, r, att_c, f'=IF(COUNT({rg})>0,"present","absent")')
        base = segs[2][0]
        top = rows.dst(base)
        for off, f in self.stat_label_formulas().items():
            self.setv(ws, top + off, 4, f)
        lvl_row = top + 6
        tag_row = top + 7
        for j, qq in enumerate(qs):
            c = q1 + j
            st = self.stat_block(ws, c, first, last, f"{L(c)}${max_r}", top)
            self.setv(ws, lvl_row, c, self.level_f(f"{L(c)}{st['pass']}", f"{L(c)}{st['att']}"), "0")
            self.setv(ws, tag_row, c, f"={L(c)}${co_r}")
        for i, f in enumerate(self.level_line_formulas()):
            self.setv(ws, rows.dst(base + 9 + i), 3, f)
        self.setv(ws, rows.dst(segs[-1][1]), 4, f'="Threshold "&ROUND({R["pass"]},2)&"%"')
        # CO table: levels of the questions of each CO + their average (as many columns as the busiest CO needs)
        per_co: Dict[str, List[int]] = {co: [] for co in self.cos}
        for j, qq in enumerate(qs):
            if qq.co_tag in per_co:
                per_co[qq.co_tag].append(q1 + j)
        k = max([len(v) for v in per_co.values()] + [1])
        k_src = src_tot - q1 - 0
        k_src = 2 if key == "MSE" else 4
        head_o = segs[2][1]                       # header row of the table (original numbering)
        body_o = segs[3][0]
        head_r = rows.dst(head_o)
        a_hdr, v_hdr = self.src_cell(key, head_o, 3), self.src_cell(key, head_o, 3 + k_src)
        a_body, v_body = self.src_cell(key, body_o, 3), self.src_cell(key, body_o, 3 + k_src)
        lab_body = self.src_cell(key, body_o, 2)
        attain_txt, avg_txt = a_hdr.value or "Attanment", v_hdr.value or "Average Attainment"
        for r in range(head_r, rows.dst(body_o, n - 1) + 1):
            for c in range(3, 3 + max(k, k_src) + 2):
                ws.cell(r, c).value = None
                ws.cell(r, c).style = "Normal"
        for c in range(3, 3 + k):
            copy_style(a_hdr, ws.cell(head_r, c))
            ws.cell(head_r, c).value = attain_txt
        copy_style(v_hdr, ws.cell(head_r, 3 + k))
        ws.cell(head_r, 3 + k).value = avg_txt
        avg_ref: Dict[str, str] = {}
        for i, co in enumerate(self.cos):
            r = rows.dst(body_o, i)
            copy_style(lab_body, ws.cell(r, 2))
            ws.cell(r, 2).value = co
            for t in range(k):
                cell = ws.cell(r, 3 + t)
                copy_style(a_body, cell)
                if t < len(per_co[co]):
                    cell.value = f"={L(per_co[co][t])}{lvl_row}"
            cell = ws.cell(r, 3 + k)
            copy_style(v_body, cell)
            if per_co[co]:
                cell.value = f'=IFERROR(AVERAGE(C{r}:{L(2 + k)}{r}),"")'
                if cell.number_format == "General":
                    cell.number_format = "0.00"
                avg_ref[co] = f"{q(self.name[key])}!${L(3 + k)}${r}"
        return {"avg": avg_ref}

    # ═══ DIRECT ═══════════════════════════════════════════════════════════════
    def direct_sheet(self, ise: Dict[str, Dict[str, Any]], qinfo: Dict[str, Dict[str, Any]]) -> None:
        ws, rows = self.make("direct", [self.n], 14)
        self.banner(ws, rows)
        cols = {"ISE1": 3, "ISE2": 4, "MSE": 5, "ESE": 6}
        self.direct_rows: Dict[str, int] = {}
        for i, co in enumerate(self.cos):
            r = rows.dst(8, i)
            self.setv(ws, r, 2, co)
            for k, c in cols.items():
                f = None
                if k in ise and co in ise[k]["mapped"]:
                    f = f'=IF(ISNUMBER({ise[k]["level"]}),{ise[k]["level"]},"")'
                elif k in qinfo and qinfo[k]["avg"].get(co):
                    ref = qinfo[k]["avg"][co]
                    f = f'=IF(ISNUMBER({ref}),{ref},"")'
                self.setv(ws, r, c, f, "0.00")
            self.setv(ws, r, 7, f'=IFERROR(AVERAGE(C{r}:F{r}),"-")', "0.00")
            self.direct_rows[co] = r

    # ═══ SURVEY ═══════════════════════════════════════════════════════════════
    def survey_sheet(self) -> None:
        n = self.n
        ncols = max(12, 2 + 2 * n)

        def colsrc(dc: int, sr: int) -> Optional[int]:
            if sr >= 16 or dc < 3:
                return dc if dc <= 12 else None
            return 3 + (dc - 3) % 2

        def mcols(a: int, b: int):
            if a >= 3 and b == a + 1 and b <= 12:
                return None                       # per-CO header merges are written below
            return (a, ncols if b == 12 else b)

        ws, rows = self.make("survey", [n], ncols, colsrc, mcols, lambda c: colsrc(c, 0), landscape=n > 3)
        self.setv(ws, 3, 1, self.college)
        self.setv(ws, 4, 1, self.department)
        self.setv(ws, 5, 1, self.subject_line())
        self.setv(ws, 7, 1, f"Course Exit Survey ({self.year})" if self.year else "Course Exit Survey")
        by = {x.co_id: x for x in self.req.survey.responses}
        levels = [(3, "strongly_agree_3"), (2, "agree_2"), (1, "neutral_1")]
        self.survey_rows: Dict[str, str] = {}
        for i, co in enumerate(self.cos):
            c = 3 + 2 * i
            ws.merge_cells(start_row=8, start_column=c, end_row=8, end_column=c + 1)
            self.setv(ws, 8, c, co)
            self.setv(ws, 9, c, "Count")
            self.setv(ws, 9, c + 1, "Attanment")
            ws.cell(8, c + 1).border = copy(ws.cell(8, c).border)
            resp = by.get(co)
            for k, (w, attr) in enumerate(levels):
                r = 10 + k
                self.setv(ws, r, c, int(getattr(resp, attr, 0) or 0) if resp else 0)
                self.setv(ws, r, c + 1, f"={L(c)}{r}*{w}")
            self.setv(ws, 13, c, f"=SUM({L(c)}10:{L(c)}12)")
            self.setv(ws, 13, c + 1, f'=IF({L(c)}13>0,SUM({L(c + 1)}10:{L(c + 1)}12)/{L(c)}13,"")', "0.00")
            r = rows.dst(17, i)
            self.setv(ws, r, 3, co)
            self.setv(ws, r, 4, f"={L(c + 1)}13", "0.00")
            self.survey_rows[co] = f"{q(self.name['survey'])}!$D${r}"
        for k in range(3):
            self.setv(ws, 10 + k, 1, k + 1)

    # ═══ FINAL ════════════════════════════════════════════════════════════════
    def final_sheet(self) -> None:
        R, n = self.RS, self.n
        ws, rows = self.make("final", [n], 11)
        self.setv(ws, 1, 1, self.college)
        self.setv(ws, 2, 1, self.department)
        self.setv(ws, 3, 1, f"Subject: {self.m.course_name}")
        cls = "      ".join(x for x in (f"Class: {self.klass}" if self.klass else "",
                                        f"Year: {self.year} ({self.sem})" if self.year else "") if x)
        self.setv(ws, 4, 1, cls)
        self.setv(ws, 7, 1, f'="Course Attainment = "&ROUND({R["wd"]},4)&"*Direct Attainment + "&ROUND({R["wi"]},4)&"*Indirect Attainment"')
        first = 10
        self.final_rows: Dict[str, int] = {}
        for i, co in enumerate(self.cos):
            r = first + i
            self.setv(ws, r, 2, co)
            self.setv(ws, r, 3, f"={q(self.name['direct'])}!G{self.direct_rows[co]}", "0.00")
            self.setv(ws, r, 4, f"={self.survey_rows[co]}", "0.00")
            self.setv(ws, r, 5, f'=IF(ISNUMBER(C{r}),IF(ISNUMBER(D{r}),{R["wd"]}*C{r}+{R["wi"]}*D{r},C{r}),"-")', "0.00")
            self.setv(ws, r, 6, f"={R['target']}", "0.00")
            self.setv(ws, r, 7, f'=IF(ISNUMBER(E{r}),IF(E{r}>=F{r},"Attained","Not Attained"),"No data")')
            self.final_rows[co] = r
        last = first + n - 1
        ov = rows.dst(16)
        self.setv(ws, ov, 4, f'=IFERROR(AVERAGE(E{first}:E{last}),"-")', "0.00")
        self.setv(ws, ov, 5, f'=IF(ISNUMBER(D{ov}),IF(D{ov}>=D{ov + 1},"Attained","Not Attained"),"No data")')
        self.setv(ws, ov + 1, 4, f"={R['target']}", "0.00")
        self.setv(ws, rows.dst(40), 5, self.faculty)
        # chart data: one series per CO (own colour) + target line; kept to the right, outside the print area
        hc = 10
        grey = Font(name="Calibri", size=9, color="64748B")
        ws.cell(9, hc, "Chart data").font = grey
        for k, co in enumerate(self.cos):
            ws.cell(9, hc + 1 + k, co).font = grey
        ws.cell(9, hc + 1 + n, "Target").font = grey
        for k, co in enumerate(self.cos):
            rr = first + k
            ws.cell(rr, hc, co)
            ws.cell(rr, hc + 1 + k, f"=IF(ISNUMBER(E{rr}),E{rr},0)")
            ws.cell(rr, hc + 1 + n, f"=F{rr}")
            for cc in range(hc, hc + n + 2):
                ws.cell(rr, cc).font = grey
                ws.cell(rr, cc).number_format = "0.00"
        if n:
            bar = BarChart()
            bar.type = "col"
            bar.title = "Final CO attainment vs target"
            bar.y_axis.title = "Attainment level (0-3)"
            bar.y_axis.scaling.min, bar.y_axis.scaling.max = 0, 3
            bar.overlap = 100
            bar.gapWidth = 60
            bar.add_data(Reference(ws, min_col=hc + 1, max_col=hc + n, min_row=9, max_row=9 + n), titles_from_data=True)
            bar.set_categories(Reference(ws, min_col=hc, min_row=first, max_row=9 + n))
            for i, ser in enumerate(bar.series):
                col = CO_COLORS[i % len(CO_COLORS)]
                ser.graphicalProperties.solidFill = col
                ser.graphicalProperties.line.solidFill = col
                ser.dLbls = DataLabelList()
                ser.dLbls.showVal = True
                ser.dLbls.showSerName = ser.dLbls.showCatName = ser.dLbls.showLegendKey = False
            line = LineChart()
            line.add_data(Reference(ws, min_col=hc + 1 + n, min_row=9, max_row=9 + n), titles_from_data=True)
            line.series[0].graphicalProperties.line.solidFill = "DC2626"
            line.series[0].graphicalProperties.line.dashStyle = "dash"
            line.series[0].marker.symbol = "none"
            bar += line
            bar.legend.position = "r"
            bar.height, bar.width = 9, 17
            ws.add_chart(bar, f"B{rows.dst(21)}")

    # ═══ CO-PO MATRIX ═════════════════════════════════════════════════════════
    def matrix_sheet(self) -> None:
        n, npo = self.n, len(PO_NAMES)
        ws, rows = self.make("matrix", [n, n], 15, landscape=True)
        self.setv(ws, 2, 1, self.college)
        self.setv(ws, 3, 1, self.department)
        self.setv(ws, 5, 1, f"{self.m.course_name} CO-PO,PSO Matrix" + (f" ({self.year})" if self.year else ""))
        first = 8
        last = first + n - 1
        for i, co in enumerate(self.cos):
            r = first + i
            self.setv(ws, r, 1, co)
            for j in range(npo):
                cell = self.setv(ws, r, 2 + j, f"={q(self.name['master'])}!{L(2 + j)}{self.map_first + i}")
                cell.number_format = "0;-0;"
        sum_r = rows.dst(13)
        for j in range(npo):
            self.setv(ws, sum_r, 2 + j, f"=SUM({L(2 + j)}{first}:{L(2 + j)}{last})")
        tf = rows.dst(16, 0)
        tl = tf + n - 1
        for i, co in enumerate(self.cos):
            r = tf + i
            ref = f"{q(self.name['final'])}!$E${self.final_rows[co]}"
            self.setv(ws, r, 1, co)
            self.setv(ws, r, 2, f'=IF(ISNUMBER({ref}),{ref},"")', "0.00")
        po_r = rows.dst(25)
        att = f"$B${tf}:$B${tl}"
        flag = f"--ISNUMBER({att})"
        for j in range(npo):
            col = f"{L(2 + j)}${first}:{L(2 + j)}${last}"
            den = f"SUMPRODUCT({col},{flag})"
            self.setv(ws, po_r, 2 + j, f'=IF({den}=0,"-",SUMPRODUCT({col},{att})/{den})', "0.00")
        self.po_row = po_r

    # ═══ build ════════════════════════════════════════════════════════════════
    def build(self) -> bytes:
        self.rules_sheet()                    # created first (formulas refer to it), moved to the end below
        self.master_sheet()
        self.roll_sheet()
        ise: Dict[str, Dict[str, Any]] = {}
        qinfo: Dict[str, Dict[str, Any]] = {}
        if self.on["ISE1"]:
            ise["ISE1"] = self.ise_sheet("ISE1", self.req.ise1)
        if self.on["ISE2"]:
            ise["ISE2"] = self.ise_sheet("ISE2", self.req.ise2)
        if self.on["MSE"]:
            qinfo["MSE"] = self.qsheet("MSE", self.req.mse)
        if self.on["ESE"]:
            qinfo["ESE"] = self.qsheet("ESE", self.req.ese)
        self.direct_sheet(ise, qinfo)
        self.survey_sheet()
        self.final_sheet()
        self.matrix_sheet()
        plan = getattr(self.req, "action_plan", None)
        if plan and plan.get("items"):
            from app.services.copo_action_plan_sheet import add_action_plan_sheet
            add_action_plan_sheet(self.wb, plan, self.subject_line())
        order = [self.name[k] for k in ("master", "roll", "ISE1", "ISE2", "MSE", "ESE", "direct", "survey", "final", "matrix")] + ["CO Action Plan", "Rules"]
        self.wb._sheets.sort(key=lambda w: order.index(w.title) if w.title in order else 99)
        self.wb.active = 0
        self.wb.calculation = CalcProperties(fullCalcOnLoad=True)
        stream = io.BytesIO()
        self.wb.save(stream)
        return stream.getvalue()


def build_copo_workbook(req, calc_report, roster, header: Optional[Dict[str, str]] = None) -> bytes:
    """Workbook that looks exactly like the faculty's attainment workbook. `header` = the college details the faculty edited."""
    return _Book(req, calc_report, roster, header or {}).build()
