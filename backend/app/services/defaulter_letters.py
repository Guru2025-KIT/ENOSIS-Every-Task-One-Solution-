"""
Defaulter Letters Generator.

Pipeline
--------
1. ``read_table`` / ``build_rows``  - read the faculty's Excel/CSV, find the header row, map the columns
   to the letter fields (automatically, or with the faculty's manual mapping) and clean the values.
2. ``analyze_template``              - look into a Word (.docx) template and list the fields it contains.
   A field is either a ``{{PLACEHOLDER}}`` or the plain label the faculty typed in the letter
   (for example the bold words "Parents Full Name" or "Student Name").
3. ``build_template_docx``           - the "designer": makes such a template from a simple form
   (header, logo, fixed text, date, signatures) without Word.
4. ``build_consolidated_docx``       - page 1 = the blank template, then one letter per student,
   each starting on a new page. The template XML is copied as it is, so fonts, Marathi text,
   header/logo and layout are preserved exactly.
5. ``docx_to_pdf``                   - the same document as PDF (LibreOffice when it is installed,
   otherwise a built-in renderer).

Nothing here knows any college or person: every name, text and logo comes from the faculty.
"""
from __future__ import annotations

import base64
import csv
import io
import os
import re
import shutil
import subprocess
import tempfile
import zipfile
from copy import deepcopy
from datetime import date
from typing import Any, Dict, List, Optional, Tuple

from docx import Document
from docx.enum.section import WD_ORIENT  # noqa: F401  (kept for template designers extending this)
from docx.enum.table import WD_ALIGN_VERTICAL, WD_TABLE_ALIGNMENT
from docx.enum.text import WD_ALIGN_PARAGRAPH
from docx.oxml import OxmlElement
from docx.oxml.ns import qn
from docx.shared import Cm, Pt
from docx.table import Table
from docx.text.paragraph import Paragraph

MAX_DOCX_BYTES = 10 * 1024 * 1024
MAX_SHEET_BYTES = 10 * 1024 * 1024
MAX_LETTERS = 1500

# ───────────────────────────── 1. EXCEL → ROWS ──────────────────────────────

# The five facts printed on a letter that change per student.
FIELDS = ("student_name", "parent_name", "address", "mobile", "attendance")
FIELD_TITLES = {
    "student_name": "Student Name",
    "parent_name": "Parent Name",
    "address": "Address",
    "mobile": "Mobile Number",
    "attendance": "Attendance %",
}

# Pseudo columns the faculty can pick in manual mapping.
JOIN_FML = "__first_middle_last__"   # First + Middle + Last Name
JOIN_ML = "__middle_last__"          # Middle + Last Name (the parent's name in a Marathi full name)
JOIN_FL = "__first_last__"
COMPOSED = {JOIN_FML: ("first", "middle", "last"), JOIN_ML: ("middle", "last"), JOIN_FL: ("first", "last")}
COMPOSED_TITLES = {
    JOIN_FML: "First + Middle + Last Name",
    JOIN_ML: "Middle + Last Name",
    JOIN_FL: "First + Last Name",
}

_ALIASES: Dict[str, List[str]] = {
    "first": ["firstname", "first", "fname", "givenname"],
    "middle": ["middlename", "middle", "mname", "fathername", "fathersname"],
    "last": ["lastname", "last", "surname", "lname", "familyname"],
    "student_name": ["studentname", "nameofstudent", "nameofthestudent", "studentfullname", "fullname", "name"],
    "parent_name": ["parentname", "parentsname", "parentfullname", "parentsfullname", "guardianname",
                    "nameofparent"],
    "address": ["address", "fulladdress", "permanentaddress", "residentialaddress", "parentaddress",
                "correspondenceaddress", "homeaddress"],
    "mobile": ["mobileno", "mobile", "mobilenumber", "parentmobile", "parentsmobileno", "parentmobileno",
               "contactno", "contactnumber", "phone", "phoneno", "phonenumber", "parentcontact"],
    "attendance": ["totalattendance", "attendance", "attendancepercentage", "attendancepercent",
                   "totalattendancepercent", "percentage", "attendanceper", "overallattendance"],
}


def _norm(h: Any) -> str:
    return re.sub(r"[^a-z0-9]", "", str(h or "").lower())


def _kind(header: Any) -> Optional[str]:
    """Which alias group a header belongs to (exact match after normalising, then 'contains')."""
    n = _norm(header)
    if not n:
        return None
    for kind, names in _ALIASES.items():
        if n in names:
            return kind
    # "Total Attendance (%)" -> totalattendance ; "Mobile No." -> mobileno ...
    n2 = n.replace("percent", "").replace("per", "") if "attendance" in n else n
    for kind, names in _ALIASES.items():
        if n2 in names:
            return kind
    if "attendance" in n:
        return "attendance"
    if "mobile" in n or "phone" in n or "contact" in n:
        return "mobile"
    if "address" in n:
        return "address"
    return None


def _cell_text(v: Any) -> str:
    if v is None:
        return ""
    if isinstance(v, float):
        return str(int(v)) if v == int(v) else str(v)
    return str(v).strip()


def read_table(data: bytes, filename: str) -> Tuple[List[List[Any]], str]:
    """Rows of the best sheet in the file (.xls, .xlsx, .xlsm or .csv). Returns (rows, sheet name)."""
    if not data:
        raise ValueError("The file is empty.")
    if len(data) > MAX_SHEET_BYTES:
        raise ValueError("The file is too large (limit 10 MB).")
    name = (filename or "").lower()
    sheets: List[Tuple[str, List[List[Any]]]] = []
    try:
        if name.endswith(".csv") or name.endswith(".txt"):
            text = data.decode("utf-8-sig", errors="replace")
            sheets.append(("CSV", [row for row in csv.reader(io.StringIO(text))]))
        elif name.endswith(".xls"):
            import xlrd  # imported late: only needed for the old .xls format

            wb = xlrd.open_workbook(file_contents=data)
            for s in wb.sheets():
                sheets.append((s.name, [s.row_values(r) for r in range(s.nrows)]))
        else:
            from openpyxl import load_workbook

            wb = load_workbook(io.BytesIO(data), data_only=True, read_only=True)
            for ws in wb.worksheets:
                sheets.append((ws.title, [list(r) for r in ws.iter_rows(values_only=True)]))
    except Exception as exc:  # unreadable / wrong format
        raise ValueError(
            "This file could not be read as an Excel workbook. Upload a .xls, .xlsx or .csv file."
        ) from exc
    best, best_score = None, -1
    for sheet_name, rows in sheets:
        idx, score = _header_row(rows)
        if score > best_score:
            best, best_score = (sheet_name, rows), score
    if best is None:
        raise ValueError("The workbook has no sheets.")
    return best[1], best[0]


def _header_row(rows: List[List[Any]]) -> Tuple[int, int]:
    best_i, best = 0, -1
    for i, row in enumerate(rows[:20]):
        kinds = {k for k in (_kind(c) for c in row) if k}
        if len(kinds) > best:
            best_i, best = i, len(kinds)
    return best_i, best


def detect_columns(rows: List[List[Any]]) -> Dict[str, Any]:
    """Header row, header names and the automatic mapping of fields to columns."""
    if not rows:
        raise ValueError("The sheet is empty.")
    hi, score = _header_row(rows)
    if score < 2:
        raise ValueError(
            "Could not find the column headings. The first rows of the sheet must have headings such as "
            "Student Name, Address, Mobile No and Attendance."
        )
    headers = [_cell_text(c) for c in rows[hi]]
    kinds = {}
    for i, h in enumerate(headers):
        k = _kind(h)
        if k and k not in kinds:
            kinds[k] = h
    mapping: Dict[str, Optional[str]] = {f: None for f in FIELDS}
    # Student name: First + Middle + Last when those columns exist, else the "Student Name" column
    if all(k in kinds for k in ("first", "last")):
        mapping["student_name"] = JOIN_FML if "middle" in kinds else JOIN_FL
    elif "student_name" in kinds:
        mapping["student_name"] = kinds["student_name"]
    # Parent name: a parent column, else Middle + Last name
    if "parent_name" in kinds:
        mapping["parent_name"] = kinds["parent_name"]
    elif "middle" in kinds and "last" in kinds:
        mapping["parent_name"] = JOIN_ML
    for f in ("address", "mobile", "attendance"):
        if f in kinds:
            mapping[f] = kinds[f]
    return {"header_index": hi, "headers": headers, "mapping": mapping, "kinds": kinds}


def _tidy_name(s: str) -> str:
    out = []
    for w in re.split(r"\s+", s.strip()):
        if not w:
            continue
        out.append(w.capitalize() if (w.isupper() or w.islower()) else w)
    return " ".join(out)


def tidy_address(s: str) -> str:
    """Removes the clutter of an ERP export (',VILLAGE- ', double commas, an address repeated twice)."""
    s = re.sub(r"\s+", " ", s or "").strip()
    s = re.sub(r"\s*,?\s*VILLAGE\s*-\s*", ", ", s, flags=re.I)
    parts = [p.strip() for p in s.split(",")]
    parts = [p for p in parts if p]
    # drop exact consecutive repeats
    cleaned: List[str] = []
    for p in parts:
        if not cleaned or cleaned[-1].lower() != p.lower():
            cleaned.append(p)
    # an address typed twice: "A, B, A, B, C"  ->  "A, B, C"
    changed = True
    while changed:
        changed = False
        low = [c.lower() for c in cleaned]
        for size in range(len(low) // 2, 0, -1):
            for i in range(0, len(low) - 2 * size + 1):
                if low[i:i + size] == low[i + size:i + 2 * size]:
                    del cleaned[i + size:i + 2 * size]
                    changed = True
                    break
            if changed:
                break
    return ", ".join(cleaned)


def _clean_mobile(v: Any) -> str:
    t = _cell_text(v)
    t = re.sub(r"\.0+$", "", t)
    return re.sub(r"\s+", " ", t).strip()


def _parse_percent(v: Any) -> Optional[float]:
    if v is None or v == "":
        return None
    if isinstance(v, (int, float)):
        return float(v)
    t = str(v).replace("%", "").replace(",", ".").strip()
    try:
        return float(t)
    except ValueError:
        return None


def format_percent(p: Optional[float]) -> str:
    return "" if p is None else f"{p:.2f}"


def build_rows(
    rows: List[List[Any]],
    mapping: Optional[Dict[str, Optional[str]]] = None,
    min_attendance: float = 75.0,
    include_all: bool = False,
    tidy: bool = True,
) -> Dict[str, Any]:
    """Letter rows from the sheet. ``mapping`` overrides the automatic one (field -> header or pseudo column)."""
    info = detect_columns(rows)
    headers: List[str] = info["headers"]
    auto = info["mapping"]
    use: Dict[str, Optional[str]] = dict(auto)
    for f, col in (mapping or {}).items():
        if f in FIELDS:
            use[f] = col or None
    kinds = info["kinds"]
    col_of = {h: i for i, h in enumerate(headers) if h}

    problems: List[str] = []
    for f in ("student_name", "attendance"):
        if not use.get(f):
            problems.append(f"Choose the column for {FIELD_TITLES[f]}.")
    for f, col in use.items():
        if col and col not in COMPOSED and col not in col_of:
            problems.append(f"The column '{col}' chosen for {FIELD_TITLES[f]} is not in the sheet.")
        if col in COMPOSED:
            for part in COMPOSED[col]:
                if part not in kinds:
                    problems.append(
                        f"'{COMPOSED_TITLES[col]}' needs a {part.title()} Name column, which the sheet does not have."
                    )
    if problems:
        return {"ok": False, "problems": problems, "headers": headers, "mapping": use, "auto_mapping": auto,
                "rows": [], "counts": {"total": 0, "included": 0}, "warnings": []}

    def value(f: str, row: List[Any]) -> Any:
        col = use.get(f)
        if not col:
            return ""
        if col in COMPOSED:
            parts = []
            for part in COMPOSED[col]:
                i = col_of[kinds[part]]
                parts.append(_cell_text(row[i]) if i < len(row) else "")
            return " ".join(p for p in parts if p)
        i = col_of[col]
        return row[i] if i < len(row) else ""

    out: List[Dict[str, Any]] = []
    warnings: List[str] = []
    seen: Dict[Tuple[str, str], int] = {}
    for ridx in range(info["header_index"] + 1, len(rows)):
        row = rows[ridx]
        if not any(_cell_text(c) for c in row):
            continue
        name = _tidy_name(_cell_text(value("student_name", row)))
        if not name:
            continue
        att = _parse_percent(value("attendance", row))
        item = {
            "source_row": ridx + 1,
            "student_name": name,
            "parent_name": _tidy_name(_cell_text(value("parent_name", row))),
            "address": _cell_text(value("address", row)),
            "mobile": _clean_mobile(value("mobile", row)),
            "attendance": att,
            "warnings": [],
        }
        if tidy:
            item["address"] = tidy_address(item["address"])
        w: List[str] = item["warnings"]
        if att is None:
            w.append("Attendance is missing or not a number")
        elif att < 0 or att > 100:
            w.append("Attendance is outside 0-100")
        if not item["parent_name"]:
            w.append("Parent name is missing")
        if not item["address"]:
            w.append("Address is missing")
        if not item["mobile"]:
            w.append("Mobile number is missing")
        elif len(re.sub(r"\D", "", item["mobile"])) < 10:
            w.append("Mobile number looks too short")
        key = (name.lower(), item["mobile"])
        if key in seen:
            w.append(f"Same student and mobile as row {seen[key]}")
        else:
            seen[key] = ridx + 1
        valid_att = att is not None and 0 <= att <= 100
        item["included"] = bool(valid_att and (include_all or att < min_attendance))
        out.append(item)
    if not out:
        warnings.append("No student rows were found under the headings.")
    inc = sum(1 for r in out if r["included"])
    if out and inc == 0:
        warnings.append(
            f"No student is below {min_attendance:g}%. Tick 'Include all students' or change the minimum."
        )
    return {
        "ok": True, "problems": [], "headers": headers, "mapping": use, "auto_mapping": auto,
        "rows": out, "counts": {"total": len(out), "included": inc}, "warnings": warnings,
    }


# ───────────────────────────── 2. TEMPLATE FIELDS ───────────────────────────

# A field can be written as {{PLACEHOLDER}} or as the plain label used in the faculty's own letter.
_FIELD_PATTERNS: List[Tuple[str, str]] = [
    ("parent_name", r"\{\{\s*PARENT_NAME\s*\}\}|Parents?(?:'s)?\s+Full\s+Name"),
    ("address", r"\{\{\s*ADDRESS\s*\}\}|Full\s+Address(?:\s*\([^)]*\))?"),
    ("mobile", r"\{\{\s*MOBILE\s*\}\}|Parents?(?:'s)?\s+Mobile\s+No\.?"),
    ("student_name", r"\{\{\s*STUDENT_NAME\s*\}\}|Student\s+Name"),
    ("attendance", r"\{\{\s*(?:PERCENTAGE|ATTENDANCE)\s*\}\}|Percentage(?=\s*%)"),
]
_FIELD_RE = [(f, re.compile(p, re.I)) for f, p in _FIELD_PATTERNS]
_LEFTOVER_BRACKET = re.compile(r"\[[^\]\n]{1,60}\]")


def _paragraphs(el) -> List[Paragraph]:
    """Every paragraph below ``el`` (tables and text boxes included)."""
    return [Paragraph(p, None) for p in el.iter(qn("w:p"))]


_EXTRA_RE = re.compile(r"\[[^\]\n]{1,60}\]|\{\{\s*[A-Za-z][A-Za-z0-9_ ]{0,40}?\s*\}\}")
_KNOWN_BRACES = re.compile(r"\{\{\s*(?:PARENT_NAME|ADDRESS|MOBILE|STUDENT_NAME|PERCENTAGE|ATTENDANCE)\s*\}\}", re.I)
# friendly labels for the usual {{PLACEHOLDER}} names a letter may use
_EXTRA_LABELS = {
    "ACADEMIC_YEAR": "Academic year (शैक्षणिक वर्ष)", "YEAR": "Academic year (शैक्षणिक वर्ष)",
    "BRANCH": "Branch (शाखा)", "DEPARTMENT": "Branch (शाखा)",
    "CLASS": "Class (वर्ग)", "DIVISION": "Class (वर्ग)",
    "PERIOD": "Period (कालावधी)", "DURATION": "Period (कालावधी)",
}
_MARATHI_HINTS = {
    "शैक्षणिक वर्ष": "e.g. 2025-26", "शाखा": "e.g. Computer Science and Engineering",
    "वर्ग": "e.g. Second Year", "कालावधी": "e.g. 01 July 2025 to 31 October 2025",
}


def extra_key(token: str) -> str:
    """The stable key of a fill-in token such as ``[शाखा]`` or ``{{BRANCH}}``."""
    t = re.sub(r"\s+", " ", token.strip())
    if t.startswith("{{"):
        return "{{" + t[2:-2].strip().upper().replace(" ", "_") + "}}"
    return "[" + t[1:-1].strip() + "]"


def extra_label(key: str) -> Tuple[str, str]:
    """(label shown to the faculty, example text)."""
    if key.startswith("{{"):
        name = key[2:-2]
        label = _EXTRA_LABELS.get(name, name.replace("_", " ").title())
        hint = ""
        for m, h in _MARATHI_HINTS.items():
            if m in label:
                hint = h
        return label, hint
    inner = key[1:-1]
    return inner, _MARATHI_HINTS.get(inner, "")


def _para_matches(text: str, extras: bool = False) -> List[Tuple[int, int, str]]:
    found: List[Tuple[int, int, str]] = []
    for f, rx in _FIELD_RE:
        for m in rx.finditer(text):
            found.append((m.start(), m.end(), f))
    if extras:
        for m in _EXTRA_RE.finditer(text):
            if not _KNOWN_BRACES.fullmatch(m.group(0)):
                found.append((m.start(), m.end(), "extra:" + extra_key(m.group(0))))
    found.sort()
    out: List[Tuple[int, int, str]] = []
    last = -1
    for s, e, f in found:
        if s >= last:
            out.append((s, e, f))
            last = e
    return out


def _body_units(doc) -> List[Any]:
    body = doc.element.body
    return [el for el in body if el.tag != qn("w:sectPr")]


def analyze_template(docx_bytes: bytes) -> Dict[str, Any]:
    """Fields the template uses, the fill-in blanks (academic year, branch ...) and anything needing attention."""
    doc = _open_docx(docx_bytes)
    counts = {f: 0 for f in FIELDS}
    extras: Dict[str, int] = {}
    for el in _body_units(doc):
        for p in _paragraphs(el):
            text = "".join(r.text for r in p.runs)
            for _, _, f in _para_matches(text, extras=True):
                if f.startswith("extra:"):
                    extras[f[6:]] = extras.get(f[6:], 0) + 1
                else:
                    counts[f] += 1
    extra_fields = []
    for key, n in extras.items():
        label, hint = extra_label(key)
        extra_fields.append({"key": key, "label": label, "hint": hint, "count": n})
    warnings: List[str] = []
    if not counts["student_name"]:
        warnings.append("The letter has no Student Name field, so every letter would look the same.")
    if not counts["attendance"]:
        warnings.append("The letter has no attendance percentage field (write Percentage% or {{PERCENTAGE}}).")
    for f in ("parent_name", "address", "mobile"):
        if not counts[f]:
            warnings.append(f"The letter has no {FIELD_TITLES[f]} field.")
    dup = _duplicate_dates(doc)
    if dup:
        warnings.append(f"The date {dup} is written more than once in the letter. The repeat is removed "
                        "automatically when the letters are made.")
    return {"fields": counts, "warnings": warnings, "extra_fields": extra_fields}


def _open_docx(data: bytes):
    if not data:
        raise ValueError("The Word file is empty.")
    if len(data) > MAX_DOCX_BYTES:
        raise ValueError("The Word file is too large (limit 10 MB).")
    if not zipfile.is_zipfile(io.BytesIO(data)):
        raise ValueError("This is not a Word .docx file. Save the letter as .docx (not .doc) and try again.")
    try:
        return Document(io.BytesIO(data))
    except Exception as exc:
        raise ValueError("The Word file could not be opened. Save it again as .docx and retry.") from exc


def _fill_paragraph(p: Paragraph, values: Dict[str, str]) -> None:
    runs = p.runs
    if not runs:
        return
    texts = [r.text for r in runs]
    full = "".join(texts)
    matches = _para_matches(full, extras=True)
    # a blank the faculty has not filled stays visible instead of silently disappearing
    matches = [m for m in matches if not m[2].startswith("extra:") or values.get(m[2])]
    if not matches:
        return
    owner: List[int] = []
    for i, t in enumerate(texts):
        owner.extend([i] * len(t))
    chars: List[List[str]] = [list(t) for t in texts]
    offs, pos = [], 0
    for t in texts:
        offs.append(pos)
        pos += len(t)
    flat: List[Tuple[int, int]] = []  # (run index, char index) for each position
    for i, t in enumerate(texts):
        for j in range(len(t)):
            flat.append((i, j))
    for s, e, f in matches:
        ri, ci = flat[s]
        chars[ri][ci] = values.get(f, "")
        for k in range(s + 1, e):
            rj, cj = flat[k]
            chars[rj][cj] = ""
    for r, cs, old in zip(runs, chars, texts):
        new = "".join(cs)
        if new != old:
            r.text = new


def fill_fields(units: List[Any], values: Dict[str, str]) -> None:
    for el in units:
        for p in _paragraphs(el):
            _fill_paragraph(p, values)


def letter_values(row: Dict[str, Any], extras: Optional[Dict[str, str]] = None) -> Dict[str, str]:
    fixed = {}
    for k, v in (extras or {}).items():
        v = str(v or "").strip()
        if v:
            fixed["extra:" + extra_key(k)] = v
    return {
        **fixed,
        "student_name": row.get("student_name") or "",
        "parent_name": row.get("parent_name") or "",
        "address": row.get("address") or "",
        "mobile": row.get("mobile") or "",
        "attendance": format_percent(row.get("attendance")),
    }


# ───────────────────────────── 3. CONSOLIDATED WORD FILE ────────────────────

def _set_page_break_before(unit_first) -> Any:
    """Makes the first block of a letter start on a new page. Returns an element to insert before it (or None)."""
    if unit_first.tag == qn("w:p"):
        pPr = unit_first.find(qn("w:pPr"))
        if pPr is None:
            pPr = OxmlElement("w:pPr")
            unit_first.insert(0, pPr)
        if pPr.find(qn("w:pageBreakBefore")) is None:
            pb = OxmlElement("w:pageBreakBefore")
            # w:pStyle must stay first; everything else follows
            idx = 1 if pPr.find(qn("w:pStyle")) is not None else 0
            pPr.insert(idx, pb)
        return None
    # first block is a table: a tiny paragraph carries the page break
    p = OxmlElement("w:p")
    pPr = OxmlElement("w:pPr")
    pb = OxmlElement("w:pageBreakBefore")
    sp = OxmlElement("w:spacing")
    sp.set(qn("w:before"), "0")
    sp.set(qn("w:after"), "0")
    sp.set(qn("w:line"), "20")
    sp.set(qn("w:lineRule"), "exact")
    pPr.append(pb)
    pPr.append(sp)
    p.append(pPr)
    return p


def _renumber_drawings(body) -> None:
    n = 1
    for el in body.iter():
        if el.tag.endswith("}docPr"):
            el.set("id", str(n))
            n += 1


_DATE_RE = re.compile(r"\b\d{1,2}\s*[-/.]\s*\d{1,2}\s*[-/.]\s*\d{2,4}\b")
_DATE_LABEL_RE = re.compile(r"(?:दिनांक|दि\.?|date|dated)\s*[:.\-–]?\s*$", re.I)


def _norm_date(t: str) -> str:
    return re.sub(r"\s+", "", t)


def _duplicate_dates(doc) -> str:
    """The date text that appears in more than one paragraph of the letter ('' if none)."""
    seen: Dict[str, int] = {}
    for el in _body_units(doc):
        for p in _paragraphs(el):
            text = "".join(r.text for r in p.runs)
            for d in {_norm_date(m.group(0)) for m in _DATE_RE.finditer(text)}:
                seen[d] = seen.get(d, 0) + 1
    for d, n in seen.items():
        if n > 1:
            return d
    return ""


def _remove_duplicate_dates(units: List[Any]) -> None:
    """If one letter writes the same date in two places, keep the first and drop the repeat (with its label)."""
    seen: set = set()
    for el in units:
        for p_el in list(el.iter(qn("w:p"))):
            p = Paragraph(p_el, None)
            runs = p.runs
            full = "".join(r.text for r in runs)
            hits = [m for m in _DATE_RE.finditer(full)]
            if not hits:
                continue
            kill: List[Tuple[int, int]] = []
            for m in hits:
                nd = _norm_date(m.group(0))
                if nd in seen:
                    start = m.start()
                    lm = _DATE_LABEL_RE.search(full[:start])
                    if lm:
                        start = lm.start()
                    kill.append((start, m.end()))
                else:
                    seen.add(nd)
            if not kill:
                continue
            flat = []
            for i, r in enumerate(runs):
                flat.extend((i, j) for j in range(len(r.text)))
            chars = [list(r.text) for r in runs]
            for a, b in kill:
                for k in range(a, b):
                    ri, ci = flat[k]
                    chars[ri][ci] = ""
            for r, cs in zip(runs, chars):
                r.text = "".join(cs)
            if not "".join(r.text for r in runs).strip() and not list(p_el.iter(qn("w:drawing"))):
                parent = p_el.getparent()
                if parent is not None and parent.tag == qn("w:body") and len(parent) > 2:
                    parent.remove(p_el)


def build_consolidated_docx(template: bytes, rows: List[Dict[str, Any]],
                            extras: Optional[Dict[str, str]] = None) -> bytes:
    """Page 1: the blank reference template. Then one letter per row, each on its own page."""
    if len(rows) > MAX_LETTERS:
        raise ValueError(f"Too many letters at once (limit {MAX_LETTERS}).")
    doc = _open_docx(template)
    body = doc.element.body
    sect = body.find(qn("w:sectPr"))
    units = _body_units(doc)
    if not units:
        raise ValueError("The Word template is empty.")
    for row in rows:
        values = letter_values(row, extras)
        copies = [deepcopy(u) for u in units]
        fill_fields(copies, values)
        _remove_duplicate_dates(copies)
        lead = _set_page_break_before(copies[0])
        if lead is not None:
            copies.insert(0, lead)
        for c in copies:
            if sect is not None:
                sect.addprevious(c)
            else:
                body.append(c)
    _renumber_drawings(body)
    out = io.BytesIO()
    doc.save(out)
    return out.getvalue()


# ───────────────────────────── 4. DESIGNER (form → template) ────────────────

DEFAULT_DESIGN: Dict[str, Any] = {
    "logo_b64": "",
    "header_title": "",
    "header_subtitle": "",
    "reference_label": "संदर्भ. क्र.",
    "date_label": "दि.",
    "date_text": "",  # empty = the day the letters are made (dd-mm-yyyy)
    "title": "बुक – पोस्ट",
    "to_label": "प्रती,",
    "address_lines": [
        "**Parents Full Name**",
        "**Full Address(where your parent is leaving for company verification)**",
        "**Parents Mobile No.**",
    ],
    "greeting": "प्रिय पालक,",
    "paragraphs": [
        "शैक्षणिक वर्ष **[शैक्षणिक वर्ष]** मध्ये आपला / आपली पाल्य कु **Student Name** हा / ही **[शाखा]** या "
        "विभागामध्ये **[वर्ग]** या वर्गात शिकत आहे. याबाबत आम्ही आपणास निदर्शनास आणू इच्छितो कि, आपल्या "
        "पाल्याची **[कालावधी]** अखेर पर्यंतची एकूण उपस्थिती **Percentage%** आहे.",
        "सदरची उपस्थिती असमाधानकारक आहे. विद्यापीठ परीक्षेला बसण्यासाठी विद्यार्थ्यांची वर्गात किमान उपस्थिती "
        "**७५** टक्के असणे आवश्यक आहे. ज्या विद्यार्थ्यांची वर्गातील उपस्थिती ७५ टक्केपेक्षा कमी आहे, अशा "
        "विद्यार्थ्यांच्या पालकांना सूचित करण्यात येते की, त्यांनी त्वरित विभागप्रमुख यांना समक्ष येऊन भेटावे.",
    ],
    "signatories": [
        {"name": "", "role": "Class Coordinator", "extra": ""},
        {"name": "", "role": "Academic Coordinator", "extra": ""},
        {"name": "", "role": "Head of Dept.", "extra": ""},
    ],
    "latin_font": "Calibri",
    "devanagari_font": "Mangal",
    "font_size": 12,
}


def clean_design(raw: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """The designer form values, with every field present and of the right type."""
    d = deepcopy(DEFAULT_DESIGN)
    raw = raw or {}
    for k in ("logo_b64", "header_title", "header_subtitle", "reference_label", "date_label", "date_text",
              "title", "to_label", "greeting", "latin_font", "devanagari_font"):
        if k in raw and raw[k] is not None:
            d[k] = str(raw[k]).strip() if k != "logo_b64" else str(raw[k]).strip()
    for k in ("address_lines", "paragraphs"):
        if isinstance(raw.get(k), list):
            d[k] = [str(x).strip() for x in raw[k] if str(x).strip()]
    if isinstance(raw.get("signatories"), list):
        sig = []
        for s in raw["signatories"][:5]:
            if isinstance(s, dict):
                sig.append({k: str(s.get(k, "") or "").strip() for k in ("name", "role", "extra")})
        d["signatories"] = [s for s in sig if s["name"] or s["role"] or s["extra"]]
    try:
        d["font_size"] = max(9, min(16, float(raw.get("font_size", d["font_size"]))))
    except (TypeError, ValueError):
        pass
    # the date is written once: a date typed into the reference line or twice into the date box is cleaned
    d["reference_label"] = _DATE_RE.sub("", d["reference_label"]).strip()
    lab = d["date_label"].strip()
    txt = d["date_text"].strip()
    if lab and txt.lower().startswith(lab.lower()):
        txt = txt[len(lab):].strip()
    d["date_text"] = txt
    return d


def _decode_logo(b64: str) -> Optional[bytes]:
    """The faculty's logo, cropped to its real content and flattened to a clean PNG (None if there is none)."""
    if not b64:
        return None
    if "," in b64[:80]:
        b64 = b64.split(",", 1)[1]
    try:
        data = base64.b64decode(b64, validate=False)
    except Exception as exc:
        raise ValueError("The logo image could not be read.") from exc
    if len(data) > 4 * 1024 * 1024:
        raise ValueError("The logo is too large (limit 4 MB).")
    from PIL import Image, ImageChops

    try:
        img = Image.open(io.BytesIO(data))
        img.load()
    except Exception as exc:
        raise ValueError("The logo must be a PNG or JPG image.") from exc
    try:
        rgba = img.convert("RGBA")
        white = Image.new("RGBA", rgba.size, (255, 255, 255, 255))
        flat = Image.alpha_composite(white, rgba).convert("RGB")
        # content = anything that is neither transparent nor (nearly) white
        diff = ImageChops.difference(flat, Image.new("RGB", flat.size, (255, 255, 255))).convert("L")
        mask = diff.point(lambda v: 255 if v > 18 else 0)
        box = mask.getbbox()
        if box:
            pad = max(2, int(max(box[2] - box[0], box[3] - box[1]) * 0.02))
            box = (max(0, box[0] - pad), max(0, box[1] - pad), min(flat.width, box[2] + pad), min(flat.height, box[3] + pad))
            flat = flat.crop(box)
        flat.thumbnail((900, 900))
        out = io.BytesIO()
        flat.save(out, "PNG", optimize=True)
        return out.getvalue()
    except Exception as exc:
        raise ValueError("The logo must be a PNG or JPG image.") from exc


LOGO_BOX_CM = (3.6, 2.4)  # the logo is fitted inside this box, keeping its shape


def _logo_size_cm(png: bytes) -> Tuple[float, float]:
    from PIL import Image

    w, h = Image.open(io.BytesIO(png)).size
    k = min(LOGO_BOX_CM[0] / w, LOGO_BOX_CM[1] / h)
    return round(w * k, 2), round(h * k, 2)


def _font(run, latin: str, deva: str, size: float, bold: bool = False) -> None:
    run.font.size = Pt(size)
    run.font.bold = bold
    rPr = run._r.get_or_add_rPr()
    fonts = rPr.find(qn("w:rFonts"))
    if fonts is None:
        fonts = OxmlElement("w:rFonts")
        rPr.insert(0, fonts)
    for a in ("w:ascii", "w:hAnsi"):
        fonts.set(qn(a), latin)
    fonts.set(qn("w:cs"), deva)
    # complex-script (Devanagari) size and bold are separate switches in Word
    szcs = rPr.find(qn("w:szCs"))
    if szcs is None:
        szcs = OxmlElement("w:szCs")
        rPr.append(szcs)
    szcs.set(qn("w:val"), str(int(size * 2)))
    if bold and rPr.find(qn("w:bCs")) is None:
        rPr.append(OxmlElement("w:bCs"))


def _add_marked_text(p, text: str, latin: str, deva: str, size: float, bold_all: bool = False) -> None:
    """Writes text where **double stars** mean bold."""
    parts = re.split(r"(\*\*.+?\*\*)", text)
    for part in parts:
        if not part:
            continue
        bold = bold_all
        if part.startswith("**") and part.endswith("**") and len(part) > 4:
            part, bold = part[2:-2], True
        _font(p.add_run(part), latin, deva, size, bold)


def _no_borders(table) -> None:
    tblPr = table._tbl.tblPr
    borders = OxmlElement("w:tblBorders")
    for side in ("top", "left", "bottom", "right", "insideH", "insideV"):
        el = OxmlElement(f"w:{side}")
        el.set(qn("w:val"), "nil")
        borders.append(el)
    tblPr.append(borders)


def _bottom_border(paragraph) -> None:
    pPr = paragraph._p.get_or_add_pPr()
    pb = OxmlElement("w:pBdr")
    b = OxmlElement("w:bottom")
    b.set(qn("w:val"), "single")
    b.set(qn("w:sz"), "12")
    b.set(qn("w:space"), "4")
    b.set(qn("w:color"), "000000")
    pb.append(b)
    pPr.append(pb)



# ── one-page fitting ──────────────────────────────────────────────────────────
_PAGE_W_CM, _PAGE_H_CM = 21.0, 29.7
_SIDE_CM = 2.2
_BOTTOM_CM = 1.5
_WORST_ADDRESS_LINES = 3


def _text_width_pt(text: str, size: float, bold: bool = False) -> float:
    from PIL import ImageFont

    key = "NotoSansDevanagari-Bold.ttf" if bold else "NotoSansDevanagari-Regular.ttf"
    font = _FONT_CACHE.get(key)
    if font is None:
        font = ImageFont.truetype(os.path.join(os.path.dirname(__file__), "fonts", key), 100)
        _FONT_CACHE[key] = font
    return font.getlength(text) * size / 100.0


_FONT_CACHE: Dict[str, Any] = {}


def _wrap_lines(text: str, size: float, width_pt: float, first_indent_pt: float = 0.0) -> int:
    text = text.replace("**", "")
    words = text.split()
    if not words:
        return 1
    lines, cur, avail = 1, 0.0, width_pt - first_indent_pt
    space = _text_width_pt(" ", size)
    for w in words:
        ww = _text_width_pt(w, size) * 1.03
        if cur and cur + space + ww > avail:
            lines += 1
            cur, avail = ww, width_pt
        else:
            cur = cur + (space if cur else 0) + ww
    return lines


def _body_top_cm(header_h_cm: float) -> float:
    if header_h_cm <= 0:
        return 1.2
    return max(1.2, 0.8 + header_h_cm + 0.55)


def _plan_layout(d: Dict[str, Any], header_h_cm: float) -> Dict[str, float]:
    """Largest font size / line spacing that keeps the whole letter on ONE A4 page, then spreads what is left
    over so the page is used without a big hole at the bottom."""
    avail_h = (_PAGE_H_CM - _body_top_cm(header_h_cm) - _BOTTOM_CM) * 28.3465
    width = (_PAGE_W_CM - 2 * _SIDE_CM) * 28.3465
    LH = 1.42  # line height of a single-spaced line, in font sizes (Devanagari fonts are tall)

    def height(size: float, ls: float, g: float, sig_before: float) -> float:
        h = 10 * g + size * LH  # reference + date line
        if d["title"]:
            h += 8 * g + 6 * g + (size + 1) * LH
        if d["to_label"]:
            h += 4 * g + size * LH
        for line in d["address_lines"]:
            n = _wrap_lines(line, size, width)
            if re.search(r"address", line, re.I):
                n = max(n, _WORST_ADDRESS_LINES)
            h += n * size * LH
        if d["greeting"]:
            h += 14 * g + 10 * g + (size + 1) * LH
        for t in d["paragraphs"]:
            n = _wrap_lines(t, size, width, 1.0 * 28.3465)
            h += n * size * LH * ls + 14 * g
        if d["signatories"]:
            lines = max(sum(1 for k in ("name", "role", "extra") if s[k]) for s in d["signatories"])
            h += sig_before + size * LH + lines * (size - 1) * LH + 6
        return h

    best = None
    top = min(float(d["font_size"]), 12.0)
    size = top
    while size >= 9.0 - 1e-6 and best is None:
        for ls in (1.5, 1.35, 1.25, 1.15, 1.05):
            if height(size, ls, 1.0, 24) <= avail_h * 0.93:
                best = (size, ls)
                break
        size -= 0.5
    if best is None:
        best = (9.0, 1.0)
    size, ls = best
    # spread the free space: breathing room between blocks first, the rest above the signatures
    g, sig_before = 1.0, 24.0
    free = avail_h * 0.95 - height(size, ls, g, sig_before)
    if free > 0:
        step = min(0.9, free / max(1.0, height(size, ls, 1.0, 0) - height(size, ls, 0.0, 0)) * 1.0)
        g += step * 0.5
        free = avail_h * 0.95 - height(size, ls, g, sig_before)
        sig_before += max(0.0, min(free, 230.0))
    return {"size": size, "ls": ls, "g": g, "sig_before": sig_before}


def build_template_docx(design: Optional[Dict[str, Any]]) -> bytes:
    """A letter template (.docx) made from the designer form. The letter always fits one A4 page."""
    d = clean_design(design)
    latin, deva = d["latin_font"] or "Calibri", d["devanagari_font"] or "Mangal"
    logo = _decode_logo(d["logo_b64"])
    logo_w, logo_h = _logo_size_cm(logo) if logo else (0.0, 0.0)
    has_header = bool(logo or d["header_title"] or d["header_subtitle"])
    text_h = 0.0
    if d["header_title"] or d["header_subtitle"]:
        base = float(d["font_size"])
        text_h = ((base + 2) * 1.4 if d["header_title"] else 0) + (base * 1.4 if d["header_subtitle"] else 0)
        text_h = text_h / 28.3465
    header_h = max(logo_h, text_h) + 0.2 if has_header else 0.0
    plan = _plan_layout(d, header_h)
    size, ls, g, sig_before = plan["size"], plan["ls"], plan["g"], plan["sig_before"]

    doc = Document()
    sec = doc.sections[0]
    sec.page_width, sec.page_height = Cm(_PAGE_W_CM), Cm(_PAGE_H_CM)
    sec.left_margin = sec.right_margin = Cm(_SIDE_CM)
    sec.top_margin, sec.bottom_margin = Cm(_body_top_cm(header_h)), Cm(_BOTTOM_CM)
    sec.header_distance = Cm(0.8)
    style = doc.styles["Normal"]
    style.font.name = latin
    style.font.size = Pt(size)
    rpr = style.element.get_or_add_rPr()
    rf = rpr.find(qn("w:rFonts"))
    if rf is None:
        rf = OxmlElement("w:rFonts")
        rpr.insert(0, rf)
    rf.set(qn("w:ascii"), latin)
    rf.set(qn("w:hAnsi"), latin)
    rf.set(qn("w:cs"), deva)
    style.paragraph_format.space_after = Pt(0)
    style.paragraph_format.space_before = Pt(0)

    # header: logo (fitted, never stretched) on the left, institution lines on the right, a rule below
    if has_header:
        hdr = sec.header
        hdr.is_linked_to_previous = False
        first = hdr.paragraphs[0]
        t = hdr.add_table(rows=1, cols=2, width=Cm(16.6))
        _no_borders(t)
        t.alignment = WD_TABLE_ALIGNMENT.CENTER
        t.autofit = False
        left_w = (logo_w + 0.5) if logo else 0.3
        widths = (Cm(left_w), Cm(16.6 - left_w))
        for i, w in enumerate(widths):
            t.columns[i].width = w
            t.rows[0].cells[i].width = w
        left, right = t.rows[0].cells
        for c in (left, right):
            c.vertical_alignment = WD_ALIGN_VERTICAL.CENTER
        if logo:
            lp = left.paragraphs[0]
            lp.add_run().add_picture(io.BytesIO(logo), width=Cm(logo_w), height=Cm(logo_h))
        rp = right.paragraphs[0]
        rp.alignment = WD_ALIGN_PARAGRAPH.CENTER
        # Auto-resize college name & subtitle proportionally to the planned letter font size and title length
        title_str = d["header_title"]
        title_len = len(title_str)
        base_h = max(9.5, min(float(d["font_size"]), size + 1.0))
        if title_len > 60:
            title_size = max(10.0, base_h - 0.5)
        elif title_len > 42:
            title_size = base_h + 1.0
        else:
            title_size = base_h + 2.5
        if title_str:
            _font(rp.add_run(title_str), latin, deva, title_size, True)
        if d["header_subtitle"]:
            sub_size = max(9.0, min(base_h, title_size - 1.5))
            sp = right.add_paragraph() if title_str else rp
            sp.alignment = WD_ALIGN_PARAGRAPH.CENTER
            _font(sp.add_run(d["header_subtitle"]), latin, deva, sub_size, True)
        first._p.getparent().remove(first._p)
        rule = hdr.add_paragraph()
        rule.paragraph_format.space_before = Pt(0)
        rule.paragraph_format.space_after = Pt(0)
        _font(rule.add_run(""), latin, deva, 2)
        _bottom_border(rule)

    def para(text="", align=None, bold=False, before=0, after=0, size_=None):
        p = doc.add_paragraph()
        if align:
            p.alignment = align
        p.paragraph_format.space_before = Pt(before * g)
        p.paragraph_format.space_after = Pt(after * g)
        if text:
            _add_marked_text(p, text, latin, deva, size_ or size, bold)
        return p

    # reference number (left) and the date (right) - the date is written once, here
    date_txt = d["date_text"] or date.today().strftime("%d-%m-%Y")
    ref = doc.add_paragraph()
    ref.paragraph_format.space_before = Pt(10 * g)
    ref.paragraph_format.tab_stops.add_tab_stop(Cm(16.6), alignment=2)  # right aligned tab
    _font(ref.add_run(d["reference_label"] + "\t" + (d["date_label"] + " " if d["date_label"] else "") + date_txt),
          latin, deva, size)
    if d["title"]:
        para(d["title"], WD_ALIGN_PARAGRAPH.CENTER, True, before=8, after=6, size_=size + 1)
    if d["to_label"]:
        para(d["to_label"], before=4)
    for line in d["address_lines"]:
        para(line)
    if d["greeting"]:
        para(d["greeting"], before=14, after=10, size_=size + 1)
    for text in d["paragraphs"]:
        p = para(text, WD_ALIGN_PARAGRAPH.JUSTIFY, before=0, after=14)
        p.paragraph_format.first_line_indent = Cm(1.0)
        p.paragraph_format.line_spacing = ls
    sigs = d["signatories"]
    if sigs:
        sp = para("", before=0)
        sp.paragraph_format.space_before = Pt(sig_before)
        sp.paragraph_format.keep_with_next = True
        t = doc.add_table(rows=1, cols=len(sigs))
        _no_borders(t)
        for i, s_ in enumerate(sigs):
            c = t.rows[0].cells[i]
            first_line = True
            for text, bold in ((s_["name"], False), (s_["role"], True), (s_["extra"], False)):
                if not text:
                    continue
                p = c.paragraphs[0] if first_line else c.add_paragraph()
                first_line = False
                _font(p.add_run(text), latin, deva, size - 1, bold)
    out = io.BytesIO()
    doc.save(out)
    return out.getvalue()


# ───────────────────────────── 5. PREVIEW STRUCTURE ─────────────────────────

def _images_of(el, part) -> List[str]:
    """Pictures (as base64) drawn inside a paragraph, e.g. the college logo."""
    out: List[str] = []
    if part is None:
        return out
    for blip in el.iter("{http://schemas.openxmlformats.org/drawingml/2006/main}blip"):
        rid = blip.get("{http://schemas.openxmlformats.org/officeDocument/2006/relationships}embed")
        try:
            if rid:
                out.append(base64.b64encode(part.related_parts[rid].blob).decode())
        except Exception:
            continue
    return out


def _describe_paragraph(p: Paragraph, part=None) -> Dict[str, Any]:
    runs = []
    for r in p.runs:
        if r.text:
            runs.append({
                "text": r.text.replace("\t", "    "),
                "bold": bool(r.bold),
                "size": round(r.font.size.pt, 1) if r.font.size else None,
            })
    a = p.alignment
    align = a.name.lower() if a is not None else "left"
    if align not in ("left", "center", "right", "justify"):
        align = "left"
    return {"type": "p", "align": align, "runs": runs, "images": _images_of(p._p, part)}


def _describe(el, parent=None, part=None) -> List[Dict[str, Any]]:
    out: List[Dict[str, Any]] = []
    if el.tag == qn("w:p"):
        out.append(_describe_paragraph(Paragraph(el, parent), part))
    elif el.tag == qn("w:tbl"):
        tbl = Table(el, parent)
        rows = []
        for r in tbl.rows:
            cells, seen = [], set()
            for c in r.cells:
                if id(c._tc) in seen:
                    continue
                seen.add(id(c._tc))
                cells.append([_describe_paragraph(p, part) for p in c.paragraphs])
            rows.append(cells)
        out.append({"type": "table", "rows": rows})
    return out


def describe_letter(template: bytes, row: Optional[Dict[str, Any]],
                    extras: Optional[Dict[str, str]] = None) -> Dict[str, Any]:
    """What one letter looks like, as plain data the app draws as a paper preview."""
    doc = _open_docx(template)
    units = [deepcopy(u) for u in _body_units(doc)]
    if row is not None:
        fill_fields(units, letter_values(row, extras))
    elif extras:
        fill_fields(units, letter_values({}, extras))
    header: List[Dict[str, Any]] = []
    try:
        sec = doc.sections[0]
        for el in sec.header._element:
            header.extend(_safe_describe(el, sec.header.part))
    except Exception:
        header = []
    blocks: List[Dict[str, Any]] = []
    for u in units:
        blocks.extend(_safe_describe(u, doc.part))
    return {"header": header, "blocks": blocks}


def _safe_describe(el, part) -> List[Dict[str, Any]]:
    """A block that Word allows but the preview cannot draw (text boxes, odd tables) is skipped, not fatal."""
    try:
        return _describe(el, None, part)
    except Exception:
        return []


# ───────────────────────────── 6. PDF ───────────────────────────────────────

def _soffice() -> Optional[str]:
    for name in ("soffice", "libreoffice"):
        path = shutil.which(name)
        if path:
            return path
    for path in (
        r"C:\Program Files\LibreOffice\program\soffice.exe",
        r"C:\Program Files (x86)\LibreOffice\program\soffice.exe",
        "/Applications/LibreOffice.app/Contents/MacOS/soffice",
    ):
        if os.path.exists(path):
            return path
    return None


def _convert_with_libreoffice(docx_bytes: bytes) -> Optional[bytes]:
    exe = _soffice()
    if not exe:
        return None
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "defaulter_letters.docx")
        with open(src, "wb") as fh:
            fh.write(docx_bytes)
        profile = os.path.join(tmp, "profile")
        try:
            subprocess.run(
                [exe, f"-env:UserInstallation=file://{profile.replace(os.sep, '/')}", "--headless",
                 "--convert-to", "pdf", "--outdir", tmp, src],
                check=True, capture_output=True, timeout=240,
            )
        except Exception:
            return None
        pdf = os.path.join(tmp, "defaulter_letters.pdf")
        if os.path.exists(pdf):
            with open(pdf, "rb") as fh:
                return fh.read()
    return None


_FONT_DIR = os.path.join(os.path.dirname(__file__), "fonts")


def _fallback_pdf(docx_bytes: bytes) -> bytes:
    """Simple built-in renderer used when LibreOffice is not installed (text, bold, alignment, tables, logo).
    Every letter is shrunk, if needed, so that it stays on one page."""
    from fpdf import FPDF

    doc = _open_docx(docx_bytes)
    LM, RM, TOP, BOTTOM = 22.0, 22.0, 14.0, 12.0
    width = 210 - LM - RM

    def new_pdf() -> "FPDF":
        pdf = FPDF(unit="mm", format="A4")
        pdf.set_auto_page_break(False)
        pdf.add_font("Deva", "", os.path.join(_FONT_DIR, "NotoSansDevanagari-Regular.ttf"))
        pdf.add_font("Deva", "B", os.path.join(_FONT_DIR, "NotoSansDevanagari-Bold.ttf"))
        pdf.set_text_shaping(True)
        return pdf

    # split the document into letters at every page-break-before
    pages: List[List[Any]] = []
    for u in _body_units(doc):
        pb = u.find(".//" + qn("w:pageBreakBefore"))
        starts = pb is not None and (u.tag == qn("w:p"))
        if starts or not pages:
            pages.append([])
        pages[-1].append(u)
    header_desc: List[Dict[str, Any]] = []
    try:
        for el in doc.sections[0].header._element:
            header_desc.extend(_safe_describe(el, doc.sections[0].header.part))
    except Exception:
        header_desc = []

    logo_blob = None
    header_lines: List[Dict[str, Any]] = []

    def collect(blocks: List[Dict[str, Any]]) -> None:
        nonlocal logo_blob
        for b_ in blocks:
            if b_["type"] == "table":
                for row in b_["rows"]:
                    for cell in row:
                        collect([c for c in cell])
            elif b_["type"] == "p":
                if b_["images"] and logo_blob is None:
                    logo_blob = base64.b64decode(b_["images"][0])
                if b_["runs"]:
                    header_lines.append(b_)

    collect(header_desc)
    logo_dims = None
    if logo_blob:
        try:
            from PIL import Image

            iw, ih = Image.open(io.BytesIO(logo_blob)).size
            k = min(LOGO_BOX_CM[0] * 10 / iw, LOGO_BOX_CM[1] * 10 / ih)
            logo_dims = (iw * k, ih * k)
        except Exception:
            logo_blob = None

    def md(par: Dict[str, Any]) -> str:
        return "".join(("**" + r["text"] + "**") if r["bold"] and r["text"].strip() else r["text"] for r in par["runs"])

    def draw_page(pdf, units: List[Any], sc: float) -> float:
        """Draws one letter at scale ``sc`` and returns the y where it ends."""
        pdf.add_page()
        top = TOP
        text_x = LM
        if logo_blob and logo_dims:
            try:
                pdf.image(io.BytesIO(logo_blob), x=LM, y=top, w=logo_dims[0], h=logo_dims[1])
                text_x = LM + logo_dims[0] + 4
            except Exception:
                pass
        y = top
        block_h = 0.0
        tw = 210 - RM - text_x
        if header_lines:
            y = top + max(0.0, (logo_dims[1] if logo_dims else 0) / 2 - 6 * len(header_lines) / 2)
            for ln in header_lines:
                pdf.set_xy(text_x, y)
                pdf.set_font("Deva", "B", 13)
                pdf.multi_cell(tw, 6, md(ln), align="C", markdown=True)
                y = pdf.get_y()
            block_h = y - top
        yb = max(y, top + (logo_dims[1] if logo_dims else 0), top + block_h) + 2
        if header_lines or logo_blob:
            pdf.set_draw_color(0, 0, 0)
            pdf.set_line_width(0.5)
            pdf.line(LM - 10, yb, 210 - RM + 10, yb)
            pdf.set_y(yb + 5 * sc)

        def draw_par(par: Dict[str, Any], x: float, w: float, size: float) -> None:
            text = md(par)
            if not text.strip():
                pdf.ln(size * 0.45 * sc)
                return
            pdf.set_font("Deva", "", size)
            pdf.set_x(x)
            align = {"center": "C", "right": "R", "justify": "J"}.get(par["align"], "L")
            pdf.multi_cell(w, size * 0.55, text, align=align, markdown=True, new_x="LMARGIN", new_y="NEXT")

        base = 11.5 * sc
        for u in units:
            for d in _describe(u):
                if d["type"] == "p":
                    texts = [r["text"] for r in d["runs"]]
                    if len(d["runs"]) == 1 and "    " in texts[0]:  # reference no. (left) and date (right)
                        left, right = texts[0].split("    ", 1)
                        pdf.set_font("Deva", "", base)
                        y0 = pdf.get_y()
                        pdf.set_x(LM)
                        pdf.cell(width / 2, 6 * sc, left.strip())
                        pdf.set_xy(LM + width / 2, y0)
                        pdf.cell(width / 2, 6 * sc, right.strip(), align="R", new_x="LMARGIN", new_y="NEXT")
                    else:
                        draw_par(d, LM, width, base)
                        if d["align"] == "justify":
                            pdf.ln(3 * sc)
                elif d["type"] == "table":
                    pdf.ln(18 * sc)
                    for row in d["rows"]:
                        n = max(1, len(row))
                        cw = width / n
                        y0 = pdf.get_y()
                        ymax = y0
                        for i, cell in enumerate(row):
                            pdf.set_y(y0)
                            for par in cell:
                                if par.get("type") == "p":
                                    draw_par(par, LM + i * cw, cw - 2, 10.5 * sc)
                            ymax = max(ymax, pdf.get_y())
                        pdf.set_y(ymax)
        return pdf.get_y()

    def fit_scale(units: List[Any]) -> float:
        sc = 1.2  # grow a short letter to use the page, shrink a long one to fit it
        while sc > 0.55:
            probe = new_pdf()
            if draw_page(probe, units, sc) <= 297 - BOTTOM:
                return sc
            sc -= 0.04
        return 0.55

    pdf = new_pdf()
    for units in pages:
        draw_page(pdf, units, fit_scale(units))
    return bytes(pdf.output())


def docx_to_pdf(docx_bytes: bytes) -> Tuple[bytes, str]:
    """(pdf bytes, engine). The engine is 'libreoffice' (exact copy of the Word layout) or 'builtin'."""
    pdf = _convert_with_libreoffice(docx_bytes)
    if pdf:
        return pdf, "libreoffice"
    return _fallback_pdf(docx_bytes), "builtin"


def count_pdf_pages(pdf: bytes) -> Optional[int]:
    try:
        from pypdf import PdfReader

        return len(PdfReader(io.BytesIO(pdf)).pages)
    except Exception:
        n = len(re.findall(rb"/Type\s*/Page[^s]", pdf))
        return n or None


def letters_fit_one_page(template: bytes) -> Optional[bool]:
    """True/False when it can be checked (needs LibreOffice), None when it cannot. Uses a long worst-case letter."""
    if not _soffice():
        return None
    sample = {"student_name": "Sample Student Name", "parent_name": "Sample Parent Full Name",
              "address": "Flat No. 12, Sample Apartments, Example Road, Near Landmark, Sample City, State - 416001",
              "mobile": "9876543210", "attendance": 55.5}
    try:
        pdf = _convert_with_libreoffice(build_consolidated_docx(template, [sample]))
        n = count_pdf_pages(pdf) if pdf else None
    except Exception:
        return None
    return None if n is None else n <= 2  # page 1 is the blank template, page 2 the letter


def missing_extras(template: bytes, extras: Optional[Dict[str, str]]) -> List[str]:
    """Labels of the fill-in blanks of the letter that have no value yet."""
    given = {extra_key(k): str(v or "").strip() for k, v in (extras or {}).items()}
    return [f["label"] for f in analyze_template(template)["extra_fields"] if not given.get(f["key"])]
