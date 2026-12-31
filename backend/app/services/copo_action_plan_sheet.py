"""The 'CO Action Plan' sheet of the Excel report: reasons and corrective actions for COs not attained."""
from __future__ import annotations

from typing import Any, Dict

from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
from openpyxl.utils import get_column_letter

_THIN = Side(style="thin", color="7F8CA3")
_BOX = Border(left=_THIN, right=_THIN, top=_THIN, bottom=_THIN)
_NAVY = "0F1F44"
_HEAD = PatternFill("solid", fgColor=_NAVY)
_BAND = PatternFill("solid", fgColor="E9EDF5")
_SUB = PatternFill("solid", fgColor="F2F2F2")
_ZEBRA = PatternFill("solid", fgColor="F8F9FC")
_FONT = "Times New Roman"

# (title, width, group colour) - grouped as: CO | why | what we do | prevention and programme impact
_COLS = [("CO", 8), ("Final / Target", 13), ("Reasons for non-attainment", 42), ("Supporting evidence", 40),
         ("Corrective actions", 44), ("Responsible", 18), ("Timeline", 18), ("Expected measurable outcome", 36),
         ("Preventive measures", 40), ("Affected POs / PSOs and improvement", 44)]


def _lines(text: Any, width: float) -> int:
    """Rough number of text lines a cell needs (Times New Roman 10 pt: about 1.05 characters per column unit)."""
    chars = max(6.0, width * 1.05)
    n = 0
    for part in str(text or "").split("\n"):
        n += max(1, -(-len(part) // int(chars)))
    return n


def add_action_plan_sheet(wb, plan: Dict[str, Any], course_line: str = "") -> None:
    ws = wb.create_sheet("CO Action Plan")
    ws.sheet_view.showGridLines = False
    n = len(_COLS)

    def put(r, c, v, bold=False, fill=None, size=10, wrap=True, align="left", box=True, color="000000", valign="top"):
        cell = ws.cell(row=r, column=c, value=v)
        cell.font = Font(name=_FONT, size=size, bold=bold, color=color)
        cell.alignment = Alignment(wrap_text=wrap, vertical=valign, horizontal=align)
        if fill:
            cell.fill = fill
        if box:
            cell.border = _BOX
        return cell

    def merged(r1, c1, r2, c2, v, **kw):
        """Merged range whose every cell carries the border / fill, so no edge is left open."""
        cell = put(r1, c1, v, **kw)
        for rr in range(r1, r2 + 1):
            for cc in range(c1, c2 + 1):
                x = ws.cell(row=rr, column=cc)
                if kw.get("box", True):
                    x.border = _BOX
                if kw.get("fill"):
                    x.fill = kw["fill"]
        if (r1, c1) != (r2, c2):
            ws.merge_cells(start_row=r1, start_column=c1, end_row=r2, end_column=c2)
        return cell

    widths = [w for _, w in _COLS]
    for i, w in enumerate(widths, start=1):
        ws.column_dimensions[get_column_letter(i)].width = w
    total_w = sum(widths)

    r = 1
    merged(r, 1, r, n, "Course Outcome non-attainment analysis and action plan (CQI)", bold=True, size=15, align="center",
           box=False, valign="center")
    ws.row_dimensions[r].height = 26
    r += 1
    inst = plan.get("institution") or {}
    line = " | ".join(x for x in (inst.get("college"), inst.get("department"), course_line,
                                   f"AY {inst['academic_year']}" if inst.get("academic_year") else "") if x)
    if line:
        merged(r, 1, r, n, line, size=11, align="center", box=False, valign="center")
        ws.row_dimensions[r].height = 20
        r += 1
    by = "Written with AI from the marks data" if plan.get("generated_by") == "ai" else "Built from the marks data"
    summary = f"{by}. {plan.get('summary', '')}"
    merged(r, 1, r, n, summary, size=10, box=False, valign="center")
    ws.row_dimensions[r].height = max(20, 13.5 * _lines(summary, total_w))
    r += 2

    for c, (title, _) in enumerate(_COLS, start=1):
        put(r, c, title, True, _HEAD, 10, align="center", color="FFFFFF", valign="center")
    ws.row_dimensions[r].height = 32
    ws.freeze_panes = ws.cell(row=r + 1, column=3)
    header_row = r
    r += 1

    for k, it in enumerate(plan.get("items") or []):
        reasons = it.get("reasons") or []
        actions = it.get("corrective_actions") or []
        prevent = it.get("preventive_measures") or []
        pos = it.get("affected_pos") or []
        fin = it.get("final")
        ft = f"{fin:.2f} / {it.get('target', 0):.2f}" if isinstance(fin, (int, float)) else ""
        stmt = str(it.get("statement") or "")
        # banner row: CO, its statement and a one-line gap
        gap = ""
        if isinstance(fin, (int, float)) and isinstance(it.get("target"), (int, float)):
            gap = f"   (gap to target {it['target'] - fin:.2f})"
        banner = f"{it.get('co', '')}: {stmt}{gap}" if stmt else f"{it.get('co', '')}{gap}"
        merged(r, 1, r, n, banner, bold=True, fill=_BAND, size=10.5, valign="center")
        ws.row_dimensions[r].height = max(22, 14 * _lines(banner, total_w))
        r += 1

        count = max(len(reasons), len(actions), len(prevent), len(pos), 1)
        first = r
        for i in range(count):
            rs = reasons[i] if i < len(reasons) else None
            ac = actions[i] if i < len(actions) else None
            pv = prevent[i] if i < len(prevent) else None
            po = pos[i] if i < len(pos) else None
            cells = [
                None, None,
                (f"{i + 1}. {rs.get('text', '')}" + ("  [assumption - to be verified]" if rs.get("basis") == "assumption" else "")) if rs else "",
                (f"{i + 1}. {rs.get('evidence', '')}" if rs.get("evidence") else "") if rs else "",
                f"{i + 1}. {ac.get('action', '')}" if ac else "",
                ac.get("responsible", "") if ac else "",
                ac.get("timeline", "") if ac else "",
                ac.get("measurable_outcome", "") if ac else "",
                f"{i + 1}. {pv}" if pv else "",
                (f"{po.get('po', '')} (strength {po.get('correlation', '')}): "
                 f"{po.get('impact', '')} {po.get('measure', '')}".strip()) if po else "",
            ]
            fill = _ZEBRA if i % 2 else None
            h = 15.0
            for c, v in enumerate(cells[2:], start=3):
                put(r, c, v, fill=fill)
                h = max(h, 13.2 * _lines(v, widths[c - 1]) + 4)
            ws.row_dimensions[r].height = min(409, h)
            r += 1
        merged(first, 1, r - 1, 1, it.get("co", ""), bold=True, align="center", valign="center")
        merged(first, 2, r - 1, 2, ft, bold=True, align="center", valign="center")
        if it.get("expected_outcome"):
            text = f"Expected outcome by the next cycle: {it['expected_outcome']}"
            merged(r, 1, r, n, text, size=10, fill=_SUB, valign="center")
            ws.row_dimensions[r].height = max(20, 13.5 * _lines(text, total_w) + 4)
            r += 1
        r += 1  # a blank line between COs

    found = (plan.get("pos_psos") or {}).get("found") or []
    if found:
        merged(r, 1, r, n, "Programme outcomes used", bold=True, fill=_HEAD, size=10.5, color="FFFFFF", valign="center")
        ws.row_dimensions[r].height = 22
        r += 1
        for p in found:
            put(r, 1, p.get("id"), True, align="center", valign="center")
            merged(r, 2, r, n, p.get("text"), valign="center")
            ws.row_dimensions[r].height = max(18, 13.5 * _lines(p.get("text"), total_w - widths[0]) + 4)
            r += 1
        note = (plan.get("pos_psos") or {}).get("source_note")
        if note:
            merged(r, 1, r, n, note, box=False, size=9)
            ws.row_dimensions[r].height = max(15, 12.5 * _lines(note, total_w))
            r += 1
        r += 1
    foot = [f"Source: {s.get('title', '')} - {s.get('url', '')}" for s in plan.get("sources") or []]
    foot += [f"Note: {note}" for note in plan.get("notes") or []]
    for text in foot:
        merged(r, 1, r, n, text, box=False, size=9)
        ws.row_dimensions[r].height = max(15, 12.5 * _lines(text, total_w))
        r += 1

    ws.print_title_rows = f"{header_row}:{header_row}"
    ws.page_setup.orientation = "landscape"
    ws.page_setup.paperSize = ws.PAPERSIZE_A4
    ws.page_setup.fitToWidth = 1
    ws.page_setup.fitToHeight = 0
    ws.page_margins.left = ws.page_margins.right = 0.4
    ws.page_margins.top = ws.page_margins.bottom = 0.5
    ws.print_options.horizontalCentered = True
    ws.sheet_properties.pageSetUpPr.fitToPage = True
