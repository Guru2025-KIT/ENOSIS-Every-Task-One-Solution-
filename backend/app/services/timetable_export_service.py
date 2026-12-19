"""
Timetable Export Service — Generates official PDF and Excel documents for Timetables.
Supports exporting by Division/Class, Faculty, and Room/Lab.
"""

import io
from typing import Dict, List, Any
import openpyxl
from openpyxl.styles import Font, PatternFill, Alignment, Border, Side
try:
    from reportlab.lib.pagesizes import letter, landscape
    from reportlab.platypus import SimpleDocTemplate, Paragraph, Spacer, Table, TableStyle
    from reportlab.lib.styles import getSampleStyleSheet, ParagraphStyle
    from reportlab.lib import colors
    REPORTLAB_AVAILABLE = True
except ImportError:
    REPORTLAB_AVAILABLE = False



def generate_timetable_excel(
    college_name: str,
    department_name: str,
    academic_year: str,
    semester: str,
    view_title: str,
    days: List[str],
    time_slots: List[Dict[str, Any]],
    grid_data: Dict[str, List[str]], # key: f"{day}_{slot}", val: [subject, faculty, room/batch]
    multi_grid_data: Dict[str, Dict[str, List[str]]] | None = None
) -> bytes:
    """
    Generates a professionally styled Excel spreadsheet (.xlsx) for a single or all timetable views.
    """
    wb = openpyxl.Workbook()
    # Remove default sheet
    default_sheet = wb.active

    # Determine sheets to build
    sheets_to_build: Dict[str, Dict[str, List[str]]] = {}
    if multi_grid_data and len(multi_grid_data) > 0:
        sheets_to_build = multi_grid_data
    else:
        sheets_to_build = {view_title or "Timetable": grid_data}

    header_fill = PatternFill(start_color="1E3A8A", end_color="1E3A8A", fill_type="solid")
    header_font = Font(name="Arial", size=11, bold=True, color="FFFFFF")
    thin_border = Border(
        left=Side(style='thin', color='CBD5E1'),
        right=Side(style='thin', color='CBD5E1'),
        top=Side(style='thin', color='CBD5E1'),
        bottom=Side(style='thin', color='CBD5E1')
    )
    break_fill = PatternFill(start_color="F1F5F9", end_color="F1F5F9", fill_type="solid")
    lecture_fill = PatternFill(start_color="EFF6FF", end_color="EFF6FF", fill_type="solid")
    lab_fill = PatternFill(start_color="F3E8FF", end_color="F3E8FF", fill_type="solid")

    for title, class_grid in sheets_to_build.items():
        # Excel sheet name cannot exceed 31 chars and cannot contain: \ / ? * : [ ]
        safe_sheet_name = "".join(c for c in title if c not in r"\/?*:[]")[:30] or "Schedule"
        ws = wb.create_sheet(title=safe_sheet_name)

        # Title Block
        num_cols = len(days) + 1
        last_col_letter = openpyxl.utils.get_column_letter(num_cols)
        
        ws.merge_cells(f"A1:{last_col_letter}1")
        ws["A1"] = college_name or ""
        ws["A1"].font = Font(name="Arial", size=15, bold=True, color="1E293B")
        ws["A1"].alignment = Alignment(horizontal="center", vertical="center")

        ws.merge_cells(f"A2:{last_col_letter}2")
        ws["A2"] = f"Department of {department_name or 'Computer Science'} | {academic_year or '2026-2027'} ({semester or 'Odd'} Semester)"
        ws["A2"].font = Font(name="Arial", size=11, italic=True, color="475569")
        ws["A2"].alignment = Alignment(horizontal="center", vertical="center")

        ws.merge_cells(f"A3:{last_col_letter}3")
        ws["A3"] = f"Class / Timetable View: {title}"
        ws["A3"].font = Font(name="Arial", size=12, bold=True, color="2563EB")
        ws["A3"].alignment = Alignment(horizontal="center", vertical="center")

        ws.append([]) # Empty row 4

        # Header Row (Row 5)
        headers = ["Time / Slot"] + [d[:3].upper() for d in days]
        ws.append(headers)

        for col_num in range(1, len(headers) + 1):
            cell = ws.cell(row=5, column=col_num)
            cell.fill = header_fill
            cell.font = header_font
            cell.alignment = Alignment(horizontal="center", vertical="center")
            cell.border = thin_border

        # Data Rows
        for slot in time_slots:
            slot_num = slot.get("slot_number", 1)
            start_t = slot.get("start_time", "")
            end_t = slot.get("end_time", "")
            time_label = f"Slot {slot_num}\n({start_t} - {end_t})" if start_t else f"Slot {slot_num}"
            
            row = [time_label]
            is_break_slot = slot.get("is_break", False)

            for day in days:
                key = f"{day}_{slot_num}"
                cell_info = class_grid.get(key, ["Free", "", ""])
                subj = cell_info[0] if len(cell_info) > 0 else "Free"
                fac = cell_info[1] if len(cell_info) > 1 else ""
                extra = cell_info[2] if len(cell_info) > 2 else ""

                if is_break_slot or subj == "Break":
                    row.append("BREAK")
                elif subj in ("Free", "-", ""):
                    row.append("-")
                else:
                    text = f"{subj}\n{fac}"
                    if extra:
                        text += f"\n[{extra}]"
                    row.append(text)

            ws.append(row)
            current_row = ws.max_row
            ws.row_dimensions[current_row].height = 45

            # Format cells
            for col_num in range(1, len(headers) + 1):
                cell = ws.cell(row=current_row, column=col_num)
                cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
                cell.border = thin_border
                cell.font = Font(name="Arial", size=9)

                if col_num == 1:
                    cell.font = Font(name="Arial", size=9, bold=True)
                    cell.fill = PatternFill(start_color="F8FAFC", end_color="F8FAFC", fill_type="solid")
                else:
                    val = str(cell.value)
                    if val == "BREAK":
                        cell.fill = break_fill
                        cell.font = Font(name="Arial", size=9, italic=True, color="64748B")
                    elif "LAB" in val.upper() or "Batch" in val:
                        cell.fill = lab_fill
                    elif val != "-":
                        cell.fill = lecture_fill

        # Set Column Widths
        ws.column_dimensions['A'].width = 18
        for col_idx in range(2, len(headers) + 1):
            col_letter = openpyxl.utils.get_column_letter(col_idx)
            ws.column_dimensions[col_letter].width = 22

    # Remove initial empty default sheet
    if default_sheet in wb.worksheets and len(wb.worksheets) > 1:
        wb.remove(default_sheet)

    output = io.BytesIO()
    wb.save(output)
    return output.getvalue()


def generate_timetable_pdf(
    college_name: str,
    department_name: str,
    academic_year: str,
    semester: str,
    view_title: str,
    days: List[str],
    time_slots: List[Dict[str, Any]],
    grid_data: Dict[str, List[str]],
    multi_grid_data: Dict[str, Dict[str, List[str]]] | None = None,
    header: Dict[str, str] | None = None,
    class_teachers: Dict[str, str] | None = None,
    signatures: List[Dict[str, str]] | None = None,
    view_type: str = "class",
    all_classes: bool = False,
    target: str = "",
    classes: List[str] | None = None,
) -> bytes:
    """
    Generates a cleanly formatted, landscape A4 PDF timetable via timetable_pdf.render_pdf:
      * Uniform single colour for all Lectures (Theory) and uniform single colour for all Labs
      * Horizontally merged lab duration blocks with stacked parallel batches and full teacher names
      * Subject & Teacher summary legend + institution header / signature block
    """
    if not REPORTLAB_AVAILABLE:
        raise RuntimeError("ReportLab is required to generate formatted PDF timetables.")

    from collections import OrderedDict
    from app.services.timetable_pdf import render_pdf

    raw_multi = multi_grid_data if isinstance(multi_grid_data, dict) else {}
    raw_grid = grid_data if isinstance(grid_data, dict) else {}

    views: "OrderedDict[str, Dict[str, List[str]]]" = OrderedDict()
    selected_classes = [c.strip() for c in (classes or []) if c and c.strip()]

    if all_classes or (not raw_grid and raw_multi):
        if selected_classes:
            for c in selected_classes:
                if c in raw_multi:
                    views[c] = raw_multi[c]
        else:
            for c in sorted(raw_multi.keys()):
                views[c] = raw_multi[c]
    elif raw_grid:
        page_key = target.strip() if target and target.strip().upper() != "ALL" else (view_title or "Timetable")
        views[page_key] = raw_grid
    elif target and target in raw_multi:
        views[target] = raw_multi[target]
    else:
        views[view_title or "Timetable"] = raw_grid

    hdr = dict(header or {})
    merged_header = {
        "institute": hdr.get("institute") or college_name or "",
        "institute_sub": hdr.get("institute_sub") or "",
        "department": hdr.get("department") or department_name or "Computer Science & Engineering",
        "academic_year": hdr.get("academic_year") or academic_year or "2026-2027",
        "semester": hdr.get("semester") or semester or "Odd",
        "title": hdr.get("title") or (
            f"Time Table A.Y. {hdr.get('academic_year') or academic_year or '2026-2027'} "
            f"({hdr.get('semester') or semester or 'Odd'})"
        ),
    }

    default_sigs = signatures if signatures is not None else [
        {"label": "Time Table Incharge", "name": ""},
        {"label": "H.O.D.", "name": ""},
        {"label": "Principal", "name": ""},
    ]

    all_for_combined = raw_multi if raw_multi else dict(views)

    return render_pdf(
        views=views,
        days=days,
        time_slots=time_slots,
        header=merged_header,
        class_teachers=class_teachers or {},
        signatures=default_sigs,
        view_type=view_type or "class",
        all_grids_for_combined=all_for_combined,
    )
      