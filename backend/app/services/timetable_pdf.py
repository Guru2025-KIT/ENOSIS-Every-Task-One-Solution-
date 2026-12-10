"""Printable timetable PDF - one landscape A4 page per class (or faculty / room).

Layout rules (all driven by the data and the options passed in, nothing hard-coded):
  * days are rows, time slots are columns; breaks are narrow shaded columns
  * every subject gets its own colour (same subject -> same colour on a page), so it is easy to
    see where and how often a subject occurs; labs are coloured the same way
  * a lab that runs over consecutive slots is drawn as ONE merged block (never split by a break)
  * parallel electives / parallel lab batches / co-taught labs are stacked inside the cell, each
    part in its own colour; lectures shared by several classes are tagged "Combined"
  * the page is drawn with a fixed geometry that shrinks fonts to fit, so a class can never
    spill onto a second page
  * heading, department, class teacher and signature block are options supplied by the user

`build_page_model` returns the laid-out blocks and the legend (used by the tests and the
Flutter preview), `render_pdf` draws them.
"""
from __future__ import annotations

import io
import re
from collections import Counter, OrderedDict, defaultdict
from typing import Any, Dict, List, Optional, Tuple

from reportlab.lib import colors
from reportlab.lib.pagesizes import A4, landscape
from reportlab.lib.utils import simpleSplit
from reportlab.pdfgen import canvas

SEP = " | "

# Uniform two-color system requested: same colour for all Lectures (Theory), same colour for all Labs
# (fill_hex, text_hex, border_hex)
LECTURE_COLOR: Tuple[str, str, str] = ("#DBEAFE", "#1E3A8A", "#3B82F6")
LAB_COLOR: Tuple[str, str, str] = ("#EDE9FE", "#4C1D95", "#7C3AED")
FREE_WORDS = {"", "free", "-", "--", "none"}


def _is_lab_subject_name(name: str) -> bool:
    lo = (name or "").lower()
    return bool(re.search(r"\b(lab|laboratory|practical|workshop)\b", lo)) or "mini project" in lo


def _is_lab_item(item: Dict[str, str], span: int = 1) -> bool:
    return bool(item.get("batch")) or span > 1 or _is_lab_subject_name(item.get("subject", ""))


def subject_colors(subjects: List[str], lab_subjects: Optional[set] = None) -> Dict[str, Tuple[str, str, str]]:
    """Consistent colour assignment: all Labs share one colour, all Lectures share one colour."""
    lab_subjects = lab_subjects or set()
    uniq = sorted({s for s in subjects if s and s.lower() not in FREE_WORDS and s.lower() != "break"}, key=str.lower)
    out: Dict[str, Tuple[str, str, str]] = {}
    for s in uniq:
        is_lab = (s in lab_subjects) or _is_lab_subject_name(s)
        out[s] = LAB_COLOR if is_lab else LECTURE_COLOR
    return out


# --------------------------------------------------------------------------- cell parsing
def _parts(value: Any) -> List[str]:
    return [p.strip() for p in str(value or "").split(SEP)] if str(value or "").strip() else []


def parse_cell(cell: Any) -> List[Dict[str, str]]:
    """Grid cell [subject, faculty, room, batch] -> list of items (parallel parts stacked)."""
    cell = list(cell or [])
    cell += [""] * (4 - len(cell))
    subs, facs, rooms, batches = _parts(cell[0]), _parts(cell[1]), _parts(cell[2]), _parts(cell[3])
    if not subs or all(s.lower() in FREE_WORDS for s in subs):
        return []
    n = len(subs)

    def align(values: List[str], join_extra: bool = False) -> List[str]:
        if n == 1:
            return [", ".join(v for v in values if v)] if values else [""]
        if len(values) == n:
            return values
        if len(values) == 1:
            return values * n
        return (values + [""] * n)[:n]

    facs, rooms, batches = align(facs), align(rooms), align(batches)
    out = []
    for i in range(n):
        b = batches[i]
        r = rooms[i]
        if r.strip().lower() in ("__unassigned__", "unassigned"):
            r = ""
        out.append({"subject": subs[i], "faculty": facs[i], "room": r,
                    "batch": "" if b.lower() in ("all", "-", "") or b.lower().startswith("track") else b})
    return out


def _sig(items: List[Dict[str, str]]) -> Tuple:
    return tuple((i["subject"], i["faculty"], i["room"], i["batch"]) for i in items)


def teaching_columns(time_slots: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """Columns in order: teaching slots keep their number, breaks are marked."""
    cols = []
    for s in time_slots:
        cols.append({
            "slot": s.get("slot_number", s.get("lecture_number", 0)),
            "start": s.get("start_time", ""), "end": s.get("end_time", ""),
            "is_break": bool(s.get("is_break")),
            "label": s.get("label") or ("Break" if s.get("is_break") else ""),
        })
    return cols


def build_page_model(grid: Dict[str, List[str]], days: List[str], time_slots: List[Dict[str, Any]],
                     combined_keys: Optional[set] = None) -> Dict[str, Any]:
    """Blocks (merged where a lab spans consecutive slots), colours and per-subject weekly counts."""
    cols = teaching_columns(time_slots)
    combined_keys = combined_keys or set()
    blocks: List[Dict[str, Any]] = []
    for r, day in enumerate(days):
        c = 0
        while c < len(cols):
            col = cols[c]
            if col["is_break"]:
                c += 1
                continue
            items = parse_cell(grid.get(f"{day}_{col['slot']}"))
            if not items:
                c += 1
                continue
            span = 1
            sig = _sig(items)
            is_lab = any(_is_lab_item(i, 1) for i in items)
            while is_lab and c + span < len(cols) and not cols[c + span]["is_break"] \
                    and _sig(parse_cell(grid.get(f"{day}_{cols[c + span]['slot']}"))) == sig:
                span += 1
            combined = any((day, col["slot"], i["subject"], i["faculty"]) in combined_keys for i in items)
            blocks.append({"row": r, "col": c, "span": span, "items": items, "is_lab": is_lab,
                           "combined": combined, "day": day})
            c += span

    lab_subjects = {i["subject"] for b in blocks for i in b["items"] if _is_lab_item(i, b["span"])}
    cmap = subject_colors([i["subject"] for b in blocks for i in b["items"]], lab_subjects=lab_subjects)
    legend: "OrderedDict[str, Dict[str, Any]]" = OrderedDict()
    for subj in sorted(cmap, key=str.lower):
        legend[subj] = {"subject": subj, "faculty": [], "lectures": 0, "lab_sessions": 0, "lab_hours": 0, "rooms": set(), "batches": [], "is_lab": subj in lab_subjects or _is_lab_subject_name(subj)}
    for b in blocks:
        for it in b["items"]:
            e = legend[it["subject"]]
            for f in re.split(r",\s*", it["faculty"]):
                if f and f not in e["faculty"]:
                    e["faculty"].append(f)
            if it["room"]:
                e["rooms"].add(it["room"])
            if it["batch"] and it["batch"] not in e["batches"]:
                e["batches"].append(it["batch"])
            if _is_lab_item(it, b["span"]):
                e["lab_sessions"] += 1
                e["lab_hours"] += b["span"]
            else:
                e["lectures"] += b["span"]
    return {"cols": cols, "blocks": blocks, "colors": cmap, "legend": list(legend.values())}


def detect_combined(all_grids: Dict[str, Dict[str, List[str]]]) -> Dict[str, set]:
    """Subjects held for several classes at the same slot with the same teacher = combined lecture."""
    seen: Dict[Tuple, set] = defaultdict(set)
    for cls, grid in all_grids.items():
        for key, cell in grid.items():
            day, _, slot = key.rpartition("_")
            for it in parse_cell(cell):
                seen[(day, slot, it["subject"], it["faculty"])].add(cls)
    out: Dict[str, set] = {cls: set() for cls in all_grids}
    for (day, slot, subj, fac), classes in seen.items():
        if len(classes) > 1:
            try:
                sl: Any = int(slot)
            except ValueError:
                sl = slot
            for cls in classes:
                out[cls].add((day, sl, subj, fac))
    return out


def home_room(blocks: List[Dict[str, Any]]) -> str:
    cnt = Counter(i["room"] for b in blocks if not b["is_lab"] and not b["combined"] and len(b["items"]) == 1
                  for i in b["items"] if i["room"])
    return cnt.most_common(1)[0][0] if cnt else ""


# --------------------------------------------------------------------------- drawing
def _hex(c: str):
    return colors.HexColor(c)


def _fit_text(c: canvas.Canvas, lines: List[Tuple[str, str]], w: float, h: float, max_font: float = 8.0,
              min_font: float = 4.6) -> Tuple[float, List[Tuple[str, str, bool]]]:
    """Largest font that makes the wrapped lines fit inside w x h. lines = (text, style)."""
    size = max_font
    while True:
        out: List[Tuple[str, str, bool]] = []
        for text, style in lines:
            font = "Helvetica-Bold" if style == "b" else ("Helvetica-Oblique" if style == "i" else "Helvetica")
            for ln in simpleSplit(text, font, size, w):
                out.append((ln, font, style == "b"))
        if len(out) * size * 1.18 <= h or size <= min_font:
            return size, out
        size -= 0.3


def _trunc(c, text: str, font: str, size: float, w: float) -> str:
    if c.stringWidth(text, font, size) <= w:
        return text
    while text and c.stringWidth(text + "…", font, size) > w:
        text = text[:-1]
    return text.rstrip() + "…"


def _draw_cell_text(c, items, x, y, w, h, text_hex, combined):
    """Draw clearly aligned, legible text inside one block/sub-box (x, y = bottom-left)."""
    it = items
    pad_x = 5.0
    pad_y = 2.0
    avail_w = max(20.0, w - 2 * pad_x)
    avail_h = max(10.0, h - 2 * pad_y)
    tail = " · ".join(p for p in (f"Batch: {it['batch']}" if it["batch"] else "", it["room"]) if p)

    lines: List[Tuple[str, str]] = []
    if h < 28:
        # Compact parallel sub-box: keep [Batch] + Subject together on bold headline, Faculty clearly below
        head = f"[{it['batch']}] {it['subject']}" if it["batch"] else it["subject"]
        lines.append((head, "b"))
        sub_line = " · ".join(p for p in (it["faculty"], it["room"]) if p)
        if sub_line:
            lines.append((sub_line, "n"))
        max_f, min_f = 7.4, 4.6
    else:
        lines.append((it["subject"], "b"))
        if tail:
            lines.append((tail, "b"))
        if it["faculty"]:
            lines.append((it["faculty"], "n"))
        if combined:
            lines.append(("Combined", "i"))
        max_f, min_f = 8.4, 4.8

    size, out = _fit_text(c, lines, avail_w, avail_h, max_font=max_f, min_font=min_f)
    lh = size * 1.18
    max_lines = max(1, int(avail_h // lh))
    if len(out) > max_lines:
        out = out[:max_lines]
        last_ln, last_font, is_b = out[-1]
        out[-1] = (_trunc(c, last_ln, last_font, size, avail_w), last_font, is_b)

    total = len(out) * lh
    ty = y + h / 2 + total / 2 - size * 0.86
    for idx_l, (ln, font, _) in enumerate(out):
        if idx_l == 0 or font == "Helvetica-Bold":
            c.setFillColor(_hex(text_hex))
        else:
            c.setFillColor(colors.HexColor("#1E293B"))
        c.setFont(font, size)
        c.drawCentredString(x + pad_x / 2 + (w - pad_x / 2) / 2, ty, ln)
        ty -= lh


def draw_page(c: canvas.Canvas, *, grid: Dict[str, List[str]], days: List[str], time_slots: List[Dict[str, Any]],
              header: Dict[str, str], view_line: str, class_teacher: str, signatures: List[Dict[str, str]],
              combined_keys: Optional[set] = None, show_room_line: bool = True, legend_other_label: str = "Faculty") -> Dict[str, Any]:
    W, H = landscape(A4)
    M = 24.0
    model = build_page_model(grid, days, time_slots, combined_keys)
    cols, blocks, cmap, legend = model["cols"], model["blocks"], model["colors"], model["legend"]

    # ---- heading -------------------------------------------------------------------
    y = H - M
    c.setFillColor(colors.HexColor("#0F172A"))
    for text, font, size in (
        (header.get("institute", ""), "Helvetica-Bold", 15),
        (header.get("institute_sub", ""), "Helvetica", 9.5),
        (header.get("department", ""), "Helvetica-Bold", 11),
        (header.get("title", ""), "Helvetica-Bold", 10.5),
    ):
        if text:
            c.setFont(font, size)
            c.drawCentredString(W / 2, y - size, text)
            y -= size + 3.5
    y -= 2
    # class / room / teacher line
    room = home_room(blocks) if show_room_line else ""
    left = view_line
    right_parts = []
    if room:
        right_parts.append(f"Classroom: {room}")
    if class_teacher:
        right_parts.append(f"Class Teacher: {class_teacher}")
    c.setFont("Helvetica-Bold", 10)
    c.drawString(M, y - 10, left)
    if right_parts:
        c.setFont("Helvetica", 9.5)
        c.drawRightString(W - M, y - 10, "     ".join(right_parts))
    y -= 18

    # ---- vertical budget -----------------------------------------------------------
    sig_h = 46 if signatures else 0
    n_leg = len(legend)
    leg_cols = 2 if n_leg > 6 else 1
    leg_rows = (n_leg + leg_cols - 1) // leg_cols
    leg_row_h = 11.5
    leg_h = (leg_rows * leg_row_h + 14) if n_leg else 0
    gap = 8
    grid_h = y - (M + sig_h + leg_h + gap * 2)
    n_rows = max(1, len(days))
    head_h = 30.0
    row_h = max(24.0, min(66.0, (grid_h - head_h) / n_rows))
    if (grid_h - head_h) / n_rows < 24.0:        # very many days / big legend: squeeze the legend font instead
        leg_row_h = 9.5
        leg_h = (leg_rows * leg_row_h + 14) if n_leg else 0
        grid_h = y - (M + sig_h + leg_h + gap * 2)
        row_h = max(16.0, (grid_h - head_h) / n_rows)

    # ---- columns -------------------------------------------------------------------
    day_w = 58.0
    brk_w = 20.0
    n_teach = sum(1 for k in cols if not k["is_break"])
    n_brk = len(cols) - n_teach
    slot_w = (W - 2 * M - day_w - n_brk * brk_w) / max(1, n_teach)
    xs, x = [], M + day_w
    for k in cols:
        xs.append(x)
        x += brk_w if k["is_break"] else slot_w
    x_end = x
    top = y
    ty0 = top - head_h

    # header row
    c.setFillColor(colors.HexColor("#1E3A8A"))
    c.rect(M, ty0, x_end - M, head_h, stroke=0, fill=1)
    c.setFillColor(colors.white)
    c.setFont("Helvetica-Bold", 8.5)
    c.drawCentredString(M + day_w / 2, ty0 + head_h / 2 - 3, "Day / Time")
    for i, k in enumerate(cols):
        cw = brk_w if k["is_break"] else slot_w
        if k["is_break"]:
            continue
        c.setFont("Helvetica-Bold", 8)
        c.drawCentredString(xs[i] + cw / 2, ty0 + head_h / 2 + 3, f"{k['start']}".replace(" AM", "").replace(" PM", "") if k["start"] else f"Slot {k['slot']}")
        c.setFont("Helvetica", 7)
        c.drawCentredString(xs[i] + cw / 2, ty0 + head_h / 2 - 7, f"to {k['end']}" if k["end"] else "")

    # day labels + empty cells + break columns
    c.setLineWidth(0.5)
    c.setStrokeColor(colors.HexColor("#CBD5E1"))
    for r, day in enumerate(days):
        ry = ty0 - (r + 1) * row_h
        c.setFillColor(colors.HexColor("#F1F5F9"))
        c.rect(M, ry, day_w, row_h, stroke=1, fill=1)
        c.setFillColor(colors.HexColor("#0F172A"))
        c.setFont("Helvetica-Bold", 9)
        c.drawCentredString(M + day_w / 2, ry + row_h / 2 - 3, day[:3].upper() if len(day) > 4 else day)
        for i, k in enumerate(cols):
            cw = brk_w if k["is_break"] else slot_w
            c.setFillColor(colors.HexColor("#E2E8F0") if k["is_break"] else colors.white)
            c.rect(xs[i], ry, cw, row_h, stroke=1, fill=1)
            if not k["is_break"]:
                c.setFillColor(colors.HexColor("#CBD5E1"))
                c.setFont("Helvetica", 8)
                c.drawCentredString(xs[i] + cw / 2, ry + row_h / 2 - 2.5, "-")
    # vertical break captions
    for i, k in enumerate(cols):
        if k["is_break"]:
            c.saveState()
            c.setFillColor(colors.HexColor("#475569"))
            c.setFont("Helvetica-Bold", 6.5)
            cy = ty0 - (len(days) * row_h) / 2
            c.translate(xs[i] + brk_w / 2 + 2.3, cy)
            c.rotate(90)
            c.drawCentredString(0, 0, (k["label"] or "BREAK").upper()[:18])
            c.restoreState()
            c.setFillColor(colors.HexColor("#CBD5E1"))
            c.setFont("Helvetica", 5.5)

    # subject blocks (uniform blue for all Lectures, uniform purple for all Labs)
    for b in blocks:
        bx = xs[b["col"]]
        bw = sum((brk_w if cols[j]["is_break"] else slot_w) for j in range(b["col"], b["col"] + b["span"]))
        by = ty0 - (b["row"] + 1) * row_h
        n = len(b["items"])
        ih = row_h / n
        for k, it in enumerate(b["items"]):
            fill, txt, brd = cmap[it["subject"]]
            iy = by + row_h - (k + 1) * ih
            c.setFillColor(_hex(fill))
            c.setStrokeColor(_hex(brd))
            c.setLineWidth(0.75)
            c.rect(bx + 0.5, iy + 0.5, bw - 1.0, ih - 1.0, stroke=1, fill=1)
            # Crisp left accent bar distinguishing Lectures vs Labs clearly
            c.setFillColor(_hex(brd))
            c.rect(bx + 0.5, iy + 0.5, 2.5, ih - 1.0, stroke=0, fill=1)
            _draw_cell_text(c, it, bx, iy, bw, ih, txt, b["combined"] and k == 0 and n == 1)
        if b["combined"]:
            c.setStrokeColor(colors.HexColor("#0F172A"))
            c.setLineWidth(1.5)
            c.rect(bx + 0.8, by + 0.8, bw - 1.6, row_h - 1.6, stroke=1, fill=0)
    # outer frame
    c.setStrokeColor(colors.HexColor("#334155"))
    c.setLineWidth(1)
    c.rect(M, ty0 - len(days) * row_h, x_end - M, len(days) * row_h + head_h, stroke=1, fill=0)

    # ---- legend --------------------------------------------------------------------
    ly = ty0 - len(days) * row_h - gap
    if n_leg:
        # Colour key bar: clearly shows single Lecture colour and single Lab colour
        c.setFillColor(colors.HexColor("#0F172A"))
        c.setFont("Helvetica-Bold", 8.5)
        c.drawString(M, ly - 9, "Subjects & Teachers")
        kx = M + 102
        for swatch_fill, swatch_brd, swatch_txt in (
            (LECTURE_COLOR[0], LECTURE_COLOR[2], "Lecture (Theory)"),
            (LAB_COLOR[0], LAB_COLOR[2], "Lab / Practical (parallel batches stacked)"),
        ):
            c.setFillColor(_hex(swatch_fill))
            c.setStrokeColor(_hex(swatch_brd))
            c.setLineWidth(0.75)
            c.rect(kx, ly - 10.5, 11, 8.5, stroke=1, fill=1)
            c.setFillColor(colors.HexColor("#334155"))
            c.setFont("Helvetica-Bold", 7.8)
            c.drawString(kx + 15, ly - 9, swatch_txt)
            kx += 18 + c.stringWidth(swatch_txt, "Helvetica-Bold", 7.8) + 18
        ly -= 15
        col_w = (W - 2 * M) / leg_cols
        fs = 7.4 if leg_row_h >= 11 else 6.4
        for idx, e in enumerate(legend):
            cx = M + (idx // leg_rows) * col_w
            cy = ly - (idx % leg_rows) * leg_row_h
            fill, _, brd = cmap[e["subject"]]
            c.setFillColor(_hex(fill))
            c.setStrokeColor(_hex(brd))
            c.setLineWidth(0.6)
            c.rect(cx, cy - leg_row_h + 2.2, 11, leg_row_h - 3.2, stroke=1, fill=1)
            cnt = []
            if e["lectures"]:
                cnt.append(f"{e['lectures']} lec")
            if e["lab_sessions"]:
                batch_info = f" [{', '.join(e['batches'])}]" if e.get("batches") else ""
                cnt.append(f"{e['lab_sessions']} lab{'s' if e['lab_sessions'] != 1 else ''} ({e['lab_hours']}h){batch_info}")
            full_text = f"{e['subject']}  -  {', '.join(e['faculty'])}  -  {'; '.join(cnt)}"
            text = full_text
            c.setFillColor(colors.HexColor("#0F172A"))
            c.setFont("Helvetica", fs)
            maxw = col_w - 18
            while c.stringWidth(text, "Helvetica", fs) > maxw and len(text) > 8:
                text = text[:-2]
            if text != full_text:
                text = text.rstrip() + "…"
            c.drawString(cx + 15, cy - leg_row_h + 4.2, text)

    # ---- signature block -----------------------------------------------------------
    if signatures:
        n = len(signatures)
        sw = (W - 2 * M) / n
        sy = M + 30
        for i, s in enumerate(signatures):
            cx = M + i * sw + sw / 2
            c.setStrokeColor(colors.HexColor("#334155"))
            c.setLineWidth(0.7)
            c.line(cx - sw / 2 + 24, sy, cx + sw / 2 - 24, sy)
            c.setFillColor(colors.HexColor("#0F172A"))
            c.setFont("Helvetica-Bold", 9)
            c.drawCentredString(cx, sy - 11, s.get("label", ""))
            if s.get("name"):
                c.setFont("Helvetica", 8.5)
                c.drawCentredString(cx, sy - 21, s["name"])
    return model


def render_pdf(*, views: "OrderedDict[str, Dict[str, List[str]]]", days: List[str], time_slots: List[Dict[str, Any]],
               header: Dict[str, str], class_teachers: Optional[Dict[str, str]] = None,
               signatures: Optional[List[Dict[str, str]]] = None, view_type: str = "class",
               all_grids_for_combined: Optional[Dict[str, Dict[str, List[str]]]] = None) -> bytes:
    """One page per view. `all_grids_for_combined` (every class) lets combined lectures be tagged."""
    buf = io.BytesIO()
    c = canvas.Canvas(buf, pagesize=landscape(A4))
    class_teachers = class_teachers or {}
    signatures = [s for s in (signatures or []) if (s.get("label") or "").strip()]
    combined = detect_combined(all_grids_for_combined or views) if view_type == "class" else {}
    if not views:
        views = OrderedDict([("Timetable", {})])
    for name, grid in views.items():
        label = {"class": "Class", "faculty": "Faculty", "room": "Room"}.get(view_type, "")
        draw_page(c, grid=grid, days=days, time_slots=time_slots, header=header,
                  view_line=f"{label}: {name}" if label else name,
                  class_teacher=class_teachers.get(name, "") if view_type == "class" else "",
                  signatures=signatures, combined_keys=combined.get(name, set()),
                  show_room_line=(view_type == "class"))
        c.showPage()          # exactly one page per view
    c.save()
    return buf.getvalue()
