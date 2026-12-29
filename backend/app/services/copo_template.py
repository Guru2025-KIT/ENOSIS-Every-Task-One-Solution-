"""
Template engine for the CO-PO Excel export.

The faculty's own attainment workbook is the template: every sheet's fonts, fills, borders, merged cells,
column widths, row heights and fixed wording are copied from it, so the export looks exactly like it.
Only the numbers (and the names that belong to the course / college) are filled in by the app.

`templates/copo_attainment_template.xlsx` is that workbook with ALL student, college, faculty and course data
removed and every repeated block (student rows, CO rows, ...) collapsed to ONE sample row. At export time a
sample row is cloned as many times as the course needs. `make_stripped_template()` builds the template file
from the original workbook (see backend/scripts/make_copo_template.py).
"""
from __future__ import annotations

from copy import copy
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

from openpyxl import Workbook, load_workbook
from openpyxl.utils import get_column_letter
from openpyxl.worksheet.worksheet import Worksheet

TEMPLATE_PATH = Path(__file__).resolve().parent / "templates" / "copo_attainment_template.xlsx"

# Segments of every sheet of the ORIGINAL workbook: (first_row, last_row, is_body). A body segment is a block of
# repeated rows (students, COs, ...) that is collapsed to its first row and cloned once per item.
# `cols` = how many columns are copied; `tail` columns are cleared from the stripped template (see CLEAR).
SPEC: Dict[str, dict] = {
    "MASTER": dict(segs=[(1, 11, 0), (12, 16, 1), (17, 20, 0), (21, 25, 1), (26, 31, 0)], cols=15),
    "Roll Call": dict(segs=[(1, 6, 0), (7, 250, 1)], cols=7),
    "ISE 1-A B C": dict(segs=[(1, 11, 0), (12, 255, 1), (256, 271, 0), (272, 276, 1), (277, 277, 0)], cols=10),
    "ISE 2-A B C": dict(segs=[(1, 11, 0), (12, 255, 1), (256, 271, 0), (272, 276, 1), (277, 277, 0)], cols=10),
    "MSE-A B C": dict(segs=[(1, 10, 0), (11, 254, 1), (255, 268, 0), (269, 271, 1), (272, 274, 0)], cols=14, qcol=7, nq=6),
    "ESE-A B C": dict(segs=[(1, 9, 0), (10, 253, 1), (254, 267, 0), (268, 272, 1), (273, 274, 0)], cols=18, qcol=7, nq=10),
    "Direct CO Attainment": dict(segs=[(1, 7, 0), (8, 12, 1), (13, 29, 0)], cols=14),
    "Indirect Course Exit Survey": dict(segs=[(1, 16, 0), (17, 21, 1), (22, 22, 0)], cols=12),
    "Final CO Attainment": dict(segs=[(1, 9, 0), (10, 14, 1), (15, 41, 0)], cols=11),
    "CO-PO Matrix": dict(segs=[(1, 7, 0), (8, 12, 1), (13, 15, 0), (16, 20, 1), (21, 25, 0)], cols=15),
}

# cells holding data of the original class / college / faculty: cleared when the template is stripped
CLEAR: Dict[str, List[str]] = {
    "MASTER": ["A1", "A2", "B4", "B5", "B6", "B7", "B8", "A30", "A31"],
    "Roll Call": ["B1", "B2", "B3", "B5"],
    "ISE 1-A B C": ["A1", "A2", "A3", "E7", "E8"],
    "ISE 2-A B C": ["A1", "A2", "A3", "E7", "E8"],
    "MSE-A B C": ["A1", "A2", "A3"],
    "ESE-A B C": ["A1", "A2", "A3"],
    "Direct CO Attainment": ["A1", "A2", "A3"],
    "Indirect Course Exit Survey": ["A3", "A4", "A5", "A7"],
    "Final CO Attainment": ["A1", "A2", "A3", "A4", "K16", "E40"],
    "CO-PO Matrix": ["A2", "A3", "A5"],
}


def collapsed(segs: List[Tuple[int, int, int]]) -> List[Tuple[int, int, int]]:
    """The same segments in the coordinates of the stripped template (each body is one row)."""
    out, d = [], 1
    for s, e, body in segs:
        if body:
            out.append((d, d, 1))
            d += 1
        else:
            out.append((d, d + e - s, 0))
            d += e - s + 1
    return out


@dataclass
class RowMap:
    """Maps template rows to the rows of the generated sheet."""
    segs: List[Tuple[int, int, int]]
    counts: List[int]                       # one per body segment, in order
    parts: List[Tuple[int, int, int, int, int]] = field(default_factory=list)   # (s, e, body, dst_start, rep)

    def __post_init__(self):
        d, ci = 1, 0
        for s, e, body in self.segs:
            if body:
                cnt = max(self.counts[ci], 0)
                ci += 1
                self.parts.append((s, e, 1, d, cnt))
                d += cnt
            else:
                self.parts.append((s, e, 0, d, 1))
                d += e - s + 1
        self.total = d - 1

    def dst(self, src_row: int, k: int = 0) -> int:
        for s, e, body, d, rep in self.parts:
            if s <= src_row <= e:
                return d + k if body else d + (src_row - s)
        raise KeyError(src_row)

    def pairs(self) -> List[Tuple[int, int]]:
        out = []
        for s, e, body, d, rep in self.parts:
            if body:
                out += [(s, d + k) for k in range(rep)]
            else:
                out += [(r, d + r - s) for r in range(s, e + 1)]
        return out

    def part_of(self, src_row: int) -> Optional[Tuple[int, int, int, int, int]]:
        for p in self.parts:
            if p[0] <= src_row <= p[1]:
                return p
        return None


def copy_style(src, dst) -> None:
    if src.has_style:
        dst.font = copy(src.font)
        dst.border = copy(src.border)
        dst.fill = copy(src.fill)
        dst.number_format = src.number_format
        dst.alignment = copy(src.alignment)
        dst.protection = copy(src.protection)


def clone_sheet(src: Worksheet, dst: Worksheet, rows: RowMap, dst_cols: int,
                colsrc: Callable[[int, int], Optional[int]], keep_values: bool,
                merge_cols: Optional[Callable[[int, int], Optional[Tuple[int, int]]]] = None,
                value_ok: Optional[Callable[[object], bool]] = None) -> None:
    """Copy styles (and, optionally, fixed text) of `src` rows into `dst` following `rows`."""
    for sr, dr in rows.pairs():
        h = src.row_dimensions[sr].height
        if h:
            dst.row_dimensions[dr].height = h
        for dc in range(1, dst_cols + 1):
            sc = colsrc(dc, sr)
            if sc is None:
                continue
            s, d = src.cell(sr, sc), dst.cell(dr, dc)
            copy_style(s, d)
            if keep_values and s.value is not None and (value_ok is None or value_ok(s.value)):
                d.value = s.value
    for rng in src.merged_cells.ranges:
        p1, p2 = rows.part_of(rng.min_row), rows.part_of(rng.max_row)
        if not p1 or p1 is not p2:
            continue
        c = (rng.min_col, rng.max_col)
        if merge_cols:
            c = merge_cols(*c)
            if c is None:
                continue
        if p1[2]:                                          # repeated block: only the sample row's merges, once per row
            if rng.min_row == rng.max_row == p1[0]:
                for k in range(p1[4]):
                    dst.merge_cells(start_row=p1[3] + k, start_column=c[0], end_row=p1[3] + k, end_column=c[1])
            continue
        r1 = p1[3] + rng.min_row - p1[0]
        r2 = p1[3] + rng.max_row - p1[0]
        dst.merge_cells(start_row=r1, start_column=c[0], end_row=r2, end_column=c[1])


def copy_widths(src: Worksheet, dst: Worksheet, mapping: Callable[[int], Optional[int]], dst_cols: int) -> None:
    widths: Dict[int, float] = {}
    for key, dim in src.column_dimensions.items():
        lo = dim.min or 0
        hi = dim.max or lo
        for c in range(lo, hi + 1):
            if dim.width:
                widths[c] = dim.width
    default = src.sheet_format.defaultColWidth
    for dc in range(1, dst_cols + 1):
        sc = mapping(dc)
        w = widths.get(sc) if sc else None
        if w:
            dst.column_dimensions[get_column_letter(dc)].width = w
        elif default:
            dst.column_dimensions[get_column_letter(dc)].width = default


def make_stripped_template(original_path: str, out_path: str) -> None:
    """Build the data-free template from the faculty's original workbook."""
    src_wb = load_workbook(original_path)
    out = Workbook()
    out.remove(out.active)
    for name, spec in SPEC.items():
        src = src_wb[name]
        ws = out.create_sheet(name)
        rows = RowMap(spec["segs"], [1] * sum(1 for x in spec["segs"] if x[2]))
        nc = spec["cols"]
        # fixed text only: numbers and formulas are produced by the app
        clone_sheet(src, ws, rows, nc, lambda dc, sr: dc, True,
                    value_ok=lambda v: isinstance(v, str) and not v.startswith("="))
        copy_widths(src, ws, lambda c: c, nc)
        for ref in CLEAR.get(name, []):               # references are in the coordinates of the original workbook
            col = "".join(ch for ch in ref if ch.isalpha())
            row = int("".join(ch for ch in ref if ch.isdigit()))
            ws[f"{col}{rows.dst(row)}"].value = None
        # data cells of the first body row, question headers, CO tags etc. are filled by the app
        for s, e, body in spec["segs"]:
            if body:
                dr = rows.dst(s)
                for c in range(1, nc + 1):
                    if type(ws.cell(dr, c)).__name__ != "MergedCell":
                        ws.cell(dr, c).value = None
        if "qcol" in spec:
            q1 = spec["qcol"]
            tot = q1 + spec["nq"]
            for r in range(1, rows.total + 1):
                for c in range(q1, tot):
                    cell = ws.cell(r, c)
                    if isinstance(cell.value, str):
                        cell.value = None
            for r in range(1, rows.total + 1):
                for c in range(2, nc + 1):
                    cell = ws.cell(r, c)
                    if isinstance(cell.value, str) and cell.value.startswith("CO") and len(cell.value) <= 4:
                        cell.value = None
        for r in range(1, rows.total + 1):          # CO labels (CO1..CO5) are produced by the app
            for c in range(1, nc + 1):
                cell = ws.cell(r, c)
                if isinstance(cell.value, str) and cell.value.startswith("CO") and cell.value[2:].isdigit():
                    cell.value = None
    out.save(out_path)


def load_template() -> Workbook:
    return load_workbook(TEMPLATE_PATH)
