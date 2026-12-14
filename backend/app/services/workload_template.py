"""Structured workload template: build a blank/sample workbook and read a filled one.

Why a structured template
-------------------------
The old HOD sheet is a printed report (merged cells, class names such as "T. Y(AIML A)", one faculty per block).
Guessing from it caused duplicates, wrong divisions and parallel electives that were not parallel.  The template
makes every fact explicit, so nothing has to be guessed:

  Regular           one row per (class, course, faculty): theory hours per week.  Several classes in the Class
                    cell = ONE combined lecture for all of them (e.g. Honors).
  Parallel Groups   courses that students CHOOSE between (MDM, PE, OE ...).  Rows with the same Group run at the
                    same time, each course in its own room.  Hours = lectures per week of that course.
  Labs              one row per (class, lab, batch, faculty).  Batch 1 and Batch 2 of a class run different labs
                    at the same time; Hours = length of ONE lab session for that batch per week.

Nothing here knows any department, class, subject or faculty name.
"""
from __future__ import annotations

import io
import re
from typing import Any, Dict, List, Tuple

import openpyxl
from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
from openpyxl.utils import get_column_letter

REGULAR = "Regular"
PARALLEL = "Parallel Groups"
LABS = "Labs"
README = "Read Me"

HEAD = {
    REGULAR: ["Class", "Course Name", "Course Code", "Faculty", "Theory Hours / week", "Continuous Periods (optional)"],
    PARALLEL: ["Group", "Class", "Course Name", "Course Code", "Faculty", "Theory Hours / week", "Continuous Periods (optional)"],
    LABS: ["Class", "Lab Name", "Course Code", "Batch", "Faculty", "Hours per batch / week", "Parallel Batches (Yes/No, optional)"],
}

_TITLES = re.compile(r"\b(dr|mr|mrs|ms|miss|prof|professor|shri|smt)\b\.?", re.I)


def _s(v: Any) -> str:
    return re.sub(r"\s+", " ", str(v if v is not None else "")).strip()


def person_key(name: str) -> str:
    """'Dr. A. Kumar ' and 'a kumar' are the same person."""
    k = _TITLES.sub(" ", name.lower())
    return re.sub(r"[^a-z0-9]+", " ", k).strip()


def _slug(text: str, n: int = 40) -> str:
    return re.sub(r"[^A-Za-z0-9]+", "-", text).strip("-")[:n]


def split_classes(cell: Any) -> List[str]:
    return [c.upper() for c in (_s(x) for x in re.split(r"[,;\n]", str(cell or ""))) if c]


def _hours(v: Any) -> int:
    try:
        return int(float(str(v).strip()))
    except (TypeError, ValueError):
        return 0


# ----------------------------------------------------------------------------------------------
# build
# ----------------------------------------------------------------------------------------------
_BAND = {REGULAR: "1F4E79", PARALLEL: "7B3F00", LABS: "1E6B3A"}
_LIGHT = {REGULAR: "DDEBF7", PARALLEL: "FCE4D6", LABS: "E2F0D9"}


def build_workbook(rows: Dict[str, List[List[Any]]] | None = None, review: List[List[Any]] | None = None,
                   readme_lines: List[str] | None = None, title: str = "") -> bytes:
    """rows = {sheet: [[cells...], ...]}.  None -> a blank template with two example rows per sheet."""
    sample = rows is None
    if rows is None:
        rows = {
            REGULAR: [["TY-XX-A", "Operating Systems", "XX501", "Dr. Faculty One", 3],
                      ["SY-XX-A, SY-XX-B", "Honors: Cryptography", "XXH401", "Dr. Faculty Two", 3]],
            PARALLEL: [["TY MDM", "TY-XX-A, TY-XX-B", "MDM: Embedded Systems", "XXM01", "Dr. Faculty Three", 3],
                       ["TY MDM", "TY-XX-A, TY-XX-B", "MDM: Finance", "XXM02", "Dr. Faculty Four", 3]],
            LABS: [["TY-XX-A", "Operating Systems Lab", "XX531", "Batch 1", "Dr. Faculty One", 2],
                   ["TY-XX-A", "Operating Systems Lab", "XX531", "Batch 2", "Dr. Faculty Five", 2]],
        }
    wb = openpyxl.Workbook()
    ws0 = wb.active
    ws0.title = README
    lines = readme_lines or [
        "ENOSIS WORKLOAD TEMPLATE",
        "",
        "Fill the three sheets: Regular, Parallel Groups and Labs.  One row = one fact.  Do not change the headers.",
        "",
        "REGULAR - theory lectures of one class.  Class = exact class name (e.g. TY-AIML-A).",
        "   Several classes in one cell (comma separated) = ONE combined lecture for all of them (same teacher, one room).",
        "PARALLEL GROUPS - courses students choose between (MDM, Program Elective, Open Elective).",
        "   All rows with the same Group name run in the SAME time slot, every course in a different room.",
        "   Class = every class whose students choose from this group.  Hours = lectures per week of that course.",
        "CONTINUOUS PERIODS (optional, Regular and Parallel Groups): 2 = every lecture of this subject is 2 periods in a row (e.g. a 2-hour session);",
        "   leave empty for ordinary 1-hour lectures. Hours / week = total periods, e.g. 4 hours with 2 continuous = two 2-hour lectures.",
        "",
        "LABS - the batches of a class (Batch 1, Batch 2, Batch 3 ...) run different labs at the same time (as many labs at once as the class has batches).",
        "   One row per batch: Class + Lab + Batch + Faculty.  Hours = length of one lab session (2 = two consecutive periods).",
        "   Give the SAME lab to Batch 1 and Batch 2 with different faculty if you want two teachers, or the same faculty",
        "   if one teacher takes both batches (they then run on different days).",
        "   PARALLEL BATCHES (optional): write Yes on the rows of a lab (e.g. a mini project) whose batches (2, 3 or more) must run at the SAME",
        "   time in different labs. This needs one teacher per batch; both batches must have the same hours.",
        "",
        "Rules: no duplicate rows; write a faculty name the same way every time; project phase / internships are not scheduled.",
    ]
    for i, t in enumerate(lines, 1):
        ws0.cell(i, 1, t).font = Font(bold=(i == 1), size=14 if i == 1 else 11)
    ws0.column_dimensions["A"].width = 120

    thin = Side(style="thin", color="BFBFBF")
    for sheet in (REGULAR, PARALLEL, LABS):
        ws = wb.create_sheet(sheet)
        ws.append(HEAD[sheet])
        for c in range(1, len(HEAD[sheet]) + 1):
            cell = ws.cell(1, c)
            cell.font = Font(bold=True, color="FFFFFF")
            cell.fill = PatternFill("solid", fgColor=_BAND[sheet])
            cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
        for r in rows.get(sheet, []):
            ws.append(r)
        # parallel / lab rows of one group or one class+lab share a tint so the grouping is visible
        key_cols = {REGULAR: None, PARALLEL: 0, LABS: (0, 1)}[sheet]
        last, tint = None, False
        for r in range(2, ws.max_row + 1):
            if key_cols is not None:
                key = ws.cell(r, key_cols + 1).value if isinstance(key_cols, int) else tuple(ws.cell(r, k + 1).value for k in key_cols)
                if key != last:
                    tint, last = not tint, key
            for c in range(1, len(HEAD[sheet]) + 1):
                cell = ws.cell(r, c)
                cell.border = Border(left=thin, right=thin, top=thin, bottom=thin)
                cell.alignment = Alignment(vertical="center", wrap_text=True)
                if tint:
                    cell.fill = PatternFill("solid", fgColor=_LIGHT[sheet])
        widths = {REGULAR: [26, 46, 14, 28, 12, 16], PARALLEL: [18, 30, 46, 14, 28, 12, 16], LABS: [14, 46, 14, 12, 28, 12]}[sheet]
        for i, w in enumerate(widths, 1):
            ws.column_dimensions[get_column_letter(i)].width = w
        ws.freeze_panes = "A2"
        ws.auto_filter.ref = ws.dimensions
    if review:
        wr = wb.create_sheet("Needs Review")
        wr.append(["Sheet", "Class", "Course", "Faculty", "Why it was left out / needs a decision"])
        for c in range(1, 6):
            wr.cell(1, c).font = Font(bold=True, color="FFFFFF")
            wr.cell(1, c).fill = PatternFill("solid", fgColor="9C0006")
        for r in review:
            wr.append(r)
        for i, w in enumerate([16, 22, 46, 28, 90], 1):
            wr.column_dimensions[get_column_letter(i)].width = w
    buf = io.BytesIO()
    wb.save(buf)
    return buf.getvalue()


# ----------------------------------------------------------------------------------------------
# parse
# ----------------------------------------------------------------------------------------------
def _header(ws) -> Tuple[int, Dict[str, int]]:
    for r in range(1, min(ws.max_row, 15) + 1):
        cells = {c: _s(ws.cell(r, c).value).lower() for c in range(1, ws.max_column + 1)}
        cols: Dict[str, int] = {}
        for c, t in cells.items():
            if not t:
                continue
            if "parallel" in t and "batch" in t:
                cols.setdefault("par", c)
            elif "faculty" in t or t == "teacher":
                cols.setdefault("faculty", c)
            elif t.startswith("class") or "division" in t:
                cols.setdefault("class", c)
            elif "code" in t:
                cols.setdefault("code", c)
            elif t.startswith("group"):
                cols.setdefault("group", c)
            elif "continuous" in t or t.startswith("block"):
                cols.setdefault("block", c)
            elif "hour" in t:
                cols.setdefault("hours", c)
            elif "batch" in t:
                cols.setdefault("batch", c)
            elif "course" in t or "lab name" in t or "subject" in t:
                cols.setdefault("course", c)
        if {"faculty", "class", "course", "hours"} <= set(cols):
            return r, cols
    return 0, {}


def parse_workbook(data: bytes) -> Dict[str, Any]:
    """-> {structured, assignments[], warnings[], counts{}}.  structured=False when the file is not in this template."""
    try:
        wb = openpyxl.load_workbook(io.BytesIO(data), data_only=True)
    except Exception as e:                                           # noqa: BLE001
        raise ValueError(f"Invalid Excel file: {e}")
    out: List[Dict[str, Any]] = []
    warnings: List[str] = []
    seen: set = set()
    spelling: Dict[str, str] = {}                                    # person_key -> first spelling
    theory_owner: Dict[Tuple[str, str], str] = {}
    counts = {REGULAR: 0, PARALLEL: 0, LABS: 0}
    found = False

    def faculty(raw: str, where: str) -> str:
        name = _s(raw)
        k = person_key(name)
        if k in spelling and spelling[k] != name:
            warnings.append(f"{where}: faculty '{name}' is the same person as '{spelling[k]}' - merged.")
            return spelling[k]
        spelling.setdefault(k, name)
        return name

    for ws in wb.worksheets:
        hdr_row, cols = _header(ws)
        if not cols:
            continue
        kind = PARALLEL if "group" in cols else (LABS if "batch" in cols else REGULAR)
        found = True
        for r in range(hdr_row + 1, ws.max_row + 1):
            g = lambda k: _s(ws.cell(r, cols[k]).value) if k in cols else ""          # noqa: E731
            course, fac_raw, hours = g("course"), g("faculty"), _hours(g("hours"))
            if not (course or fac_raw or g("class")):
                continue
            where = f"{ws.title} row {r}"
            classes = split_classes(g("class"))
            if not course or not fac_raw or not classes or hours <= 0:
                warnings.append(f"{where}: skipped - class, course, faculty and hours are all required.")
                continue
            if re.search(r"project\s*phase|internship", course, re.I):
                continue
            fac = faculty(fac_raw, where)
            code = g("code")
            block = _hours(g("block")) if g("block") else 1
            block = block if 1 < block <= hours else 1
            if kind == LABS:
                batch = g("batch") or "Batch 1"
                for cl in classes:
                    key = (cl, course.lower(), "lab", batch.lower(), person_key(fac))
                    if key in seen:
                        warnings.append(f"{where}: duplicate lab row ({cl}, {course}, {batch}) ignored.")
                        continue
                    seen.add(key)
                    out.append(dict(facultyName=fac, subjectName=course, subjectCode=code, className=cl, batch=batch,
                                    weeklyHours=hours, type="Lab", jointGroupId="",
                                    **({"parallelBatches": True} if str(g("par")).strip().lower() in ("yes", "y", "true", "1") else {})))
                    counts[LABS] += 1
            else:
                if kind == PARALLEL:
                    grp = g("group")
                    if not grp:
                        warnings.append(f"{where}: skipped - a Group name is required.")
                        continue
                    joint = "PG:" + _slug(grp, 60)
                else:
                    joint = ("JG:" + _slug(f"{course}-{fac}", 40) + "-" + _slug("-".join(sorted(classes)), 14)) if len(classes) > 1 else ""
                for cl in classes:
                    key = (cl, course.lower(), "theory", joint, person_key(fac))
                    if key in seen:
                        warnings.append(f"{where}: duplicate row ({cl}, {course}) ignored.")
                        continue
                    seen.add(key)
                    if kind == REGULAR and not joint:
                        owner = theory_owner.setdefault((cl, course.lower()), person_key(fac))
                        if owner != person_key(fac):
                            warnings.append(f"{where}: {cl} / {course} already has another faculty - two teachers for one lecture would be scheduled twice.")
                    # the block length travels in the (otherwise unused) theory batch field, so it survives saving to the database
                    out.append(dict(facultyName=fac, subjectName=course, subjectCode=code, className=cl,
                                    batch=(f"Block {block}" if block > 1 else "-"),
                                    weeklyHours=hours, type="Theory", jointGroupId=joint, **({"blockSize": block} if block > 1 else {})))
                    counts[kind] += 1
    if found:
        warnings.extend(division_balance_notes(out))
    return {"structured": found, "assignments": out, "warnings": warnings, "counts": counts}


def division_balance_notes(assignments, limit: int = 6) -> list:
    """Divisions of one year should teach the same subjects. Reports a subject that some divisions have and
    others lack (a missing row in the sheet is the usual reason one division has more free periods).

    `assignments`: dicts with className / subjectName / type (the keys used by the app and the solver)."""
    import re as _re
    from collections import defaultdict as _dd

    def g(a, *keys):
        for k in keys:
            if a.get(k):
                return str(a[k])
        return ""

    def norm(x):
        return _re.sub(r"[^a-z0-9]", "", x.lower())

    cohorts = _dd(lambda: _dd(set))                # cohort -> class -> {(type, subject-key)}
    names = {}
    for a in assignments:
        cls = g(a, "className", "class_name", "facultyClass").strip()
        sub = g(a, "subjectName", "subject")
        if not cls or not sub or " | " in sub:
            continue
        if str(g(a, "joint_group_id", "jointGroupId")).startswith(("PG:", "JG:")):
            continue
        typ = "Lab" if g(a, "type").lower() == "lab" else "Theory"
        coh = _re.sub(r"[\s\-_]+[A-Za-z0-9]$", "", cls)
        cohorts[coh][cls].add((typ, norm(sub)))
        names[(typ, norm(sub))] = sub
    out = []
    for coh, by_cls in cohorts.items():
        if len(by_cls) < 2:
            continue
        allsubs = set().union(*by_cls.values())
        for key in sorted(allsubs, key=lambda k: names[k]):
            have = [c for c, s in by_cls.items() if key in s]
            lack = [c for c, s in by_cls.items() if key not in s]
            if lack and len(have) >= len(by_cls) / 2:
                out.append(f"{', '.join(sorted(lack))} {'has' if len(lack) == 1 else 'have'} no {key[0].lower()} '{names[key]}' "
                           f"although {', '.join(sorted(have))} {'has' if len(have) == 1 else 'have'} it - check the workload sheet "
                           f"(this is why some divisions have more free periods).")
    return out[:limit]
