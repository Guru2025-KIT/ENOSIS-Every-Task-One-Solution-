"""The 'CO Action Plan' sheet of the Excel report: reasons and corrective actions for COs not attained."""
from __future__ import annotations

from typing import Any, Dict

from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
from openpyxl.utils import get_column_letter

_THIN = Side(style="thin", color="000000")
_BOX = Border(left=_THIN, right=_THIN, top=_THIN, bottom=_THIN)
_HEAD = PatternFill("solid", fgColor="D9E2F3")
_SUB = PatternFill("solid", fgColor="F2F2F2")
_FONT = "Times New Roman"

_COLS = [("CO", 8), ("Final / Target", 14), ("Reasons for non-attainment", 44), ("Supporting evidence", 44),
         ("Corrective actions", 46), ("Responsible", 20), ("Timeline", 22), ("Expected measurable outcome", 38),
         ("Preventive measures", 44), ("Affected POs / PSOs and improvement", 46)]


def add_action_plan_sheet(wb, plan: Dict[str, Any], course_line: str = "") -> None:
    ws = wb.create_sheet("CO Action Plan")
    ws.sheet_view.showGridLines = False
    n = len(_COLS)

    def put(r, c, v, bold=False, fill=None, size=10, wrap=True, align="left", box=True):
        cell = ws.cell(row=r, column=c, value=v)
        cell.font = Font(name=_FONT, size=size, bold=bold)
        cell.alignment = Alignment(wrap_text=wrap, vertical="top", horizontal=align)
        if fill:
            cell.fill = fill
        if box:
            cell.border = _BOX
        return cell

    for i, (_, w) in enumerate(_COLS, start=1):
        ws.column_dimensions[get_column_letter(i)].width = w
    r = 1
    ws.merge_cells(start_row=r, start_column=1, end_row=r, end_column=n)
    put(r, 1, "Course Outcome non-attainment analysis and action plan (CQI)", True, size=14, align="center", box=False)
    r += 1
    inst = plan.get("institution") or {}
    line = " | ".join(x for x in (inst.get("college"), inst.get("department"), course_line,
                                   f"AY {inst['academic_year']}" if inst.get("academic_year") else "") if x)
    if line:
        ws.merge_cells(start_row=r, start_column=1, end_row=r, end_column=n)
        put(r, 1, line, size=11, align="center", box=False)
        r += 1
    ws.merge_cells(start_row=r, start_column=1, end_row=r, end_column=n)
    by = "Written with AI from the marks data" if plan.get("generated_by") == "ai" else "Built from the marks data"
    put(r, 1, f"{by}. {plan.get('summary', '')}", size=10, box=False)
    ws.row_dimensions[r].height = 32
    r += 2

    for c, (title, _) in enumerate(_COLS, start=1):
        put(r, c, title, True, _HEAD, 10, align="center")
    ws.row_dimensions[r].height = 30
    ws.freeze_panes = ws.cell(row=r + 1, column=1)
    r += 1

    for it in plan.get("items") or []:
        reasons = it.get("reasons") or []
        actions = it.get("corrective_actions") or []
        pos = it.get("affected_pos") or []
        txt_reasons = "\n".join(f"{i}. {x.get('text', '')}" + ("  [assumption]" if x.get("basis") == "assumption" else "")
                                for i, x in enumerate(reasons, 1))
        txt_evidence = "\n".join(f"{i}. {x.get('evidence', '')}" for i, x in enumerate(reasons, 1))
        txt_actions = "\n".join(f"{i}. {a.get('action', '')}" for i, a in enumerate(actions, 1))
        txt_resp = "\n".join(f"{i}. {a.get('responsible', '')}" for i, a in enumerate(actions, 1))
        txt_time = "\n".join(f"{i}. {a.get('timeline', '')}" for i, a in enumerate(actions, 1))
        txt_out = "\n".join(f"{i}. {a.get('measurable_outcome', '')}" for i, a in enumerate(actions, 1))
        if it.get("expected_outcome"):
            txt_out += ("\n\n" if txt_out else "") + f"Overall: {it['expected_outcome']}"
        txt_prev = "\n".join(f"{i}. {p}" for i, p in enumerate(it.get("preventive_measures") or [], 1))
        txt_pos = "\n".join(f"{p.get('po')} (strength {p.get('correlation', '')}): {p.get('impact', '')} {p.get('measure', '')}".strip()
                            for p in pos)
        fin = it.get("final")
        ft = f"{fin:.2f} / {it.get('target', 0):.2f}" if isinstance(fin, (int, float)) else ""
        row = [it.get("co", ""), ft, txt_reasons, txt_evidence, txt_actions, txt_resp, txt_time, txt_out, txt_prev, txt_pos]
        for c, v in enumerate(row, start=1):
            put(r, c, v, bold=(c == 1), align="center" if c <= 2 else "left")
        longest = max(len(str(v)) / max(_COLS[c][1], 8) for c, v in enumerate(row))
        ws.row_dimensions[r].height = min(400, max(60, 13.5 * (longest + 2)))
        r += 1

    r += 1
    found = (plan.get("pos_psos") or {}).get("found") or []
    if found:
        ws.merge_cells(start_row=r, start_column=1, end_row=r, end_column=n)
        put(r, 1, "Programme outcomes used", True, _SUB, 10)
        r += 1
        for p in found:
            ws.merge_cells(start_row=r, start_column=2, end_row=r, end_column=n)
            put(r, 1, p.get("id"), True)
            put(r, 2, p.get("text"))
            r += 1
        note = (plan.get("pos_psos") or {}).get("source_note")
        if note:
            ws.merge_cells(start_row=r, start_column=1, end_row=r, end_column=n)
            put(r, 1, note, box=False, size=9)
            r += 1
    for s in plan.get("sources") or []:
        ws.merge_cells(start_row=r, start_column=1, end_row=r, end_column=n)
        put(r, 1, f"Source: {s.get('title', '')} - {s.get('url', '')}", box=False, size=9)
        r += 1
    for note in plan.get("notes") or []:
        ws.merge_cells(start_row=r, start_column=1, end_row=r, end_column=n)
        put(r, 1, f"Note: {note}", box=False, size=9)
        r += 1
    ws.page_setup.orientation = "landscape"
    ws.page_setup.fitToWidth = 1
    ws.page_setup.fitToHeight = 0
    ws.sheet_properties.pageSetUpPr.fitToPage = True
