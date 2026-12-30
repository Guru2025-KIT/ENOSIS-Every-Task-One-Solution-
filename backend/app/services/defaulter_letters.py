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
from docx.enum.table import WD_TABLE_ALIGNMENT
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


def _para_matches(text: str) -> List[Tuple[int, int, str]]:
    found: List[Tuple[int, int, str]] = []
    for f, rx in _FIELD_RE:
        for m in rx.finditer(text):
            found.append((m.start(), m.end(), f))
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
    """Fields the template uses, plus anything that needs the faculty's attention."""
    doc = _open_docx(docx_bytes)
    counts = {f: 0 for f in FIELDS}
    leftovers: List[str] = []
    for el in _body_units(doc):
        for p in _paragraphs(el):
            text = "".join(r.text for r in p.runs)
            for _, _, f in _para_matches(text):
                counts[f] += 1
            for m in _LEFTOVER_BRACKET.finditer(text):
                leftovers.append(m.group(0))
    warnings: List[str] = []
    if not counts["student_name"]:
        warnings.append("The letter has no Student Name field, so every letter would look the same.")
    if not counts["attendance"]:
        warnings.append("The letter has no attendance percentage field (write Percentage% or {{PERCENTAGE}}).")
    for f in ("parent_name", "address", "mobile"):
        if not counts[f]:
            warnings.append(f"The letter has no {FIELD_TITLES[f]} field.")
    if leftovers:
        shown = ", ".join(dict.fromkeys(leftovers[:6]))
        warnings.append(f"The template still has text to fill in: {shown}. Replace it in the designer.")
    return {"fields": counts, "warnings": warnings}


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
    matches = _para_matches(full)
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


def letter_values(row: Dict[str, Any]) -> Dict[str, str]:
    return {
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


def build_consolidated_docx(template: bytes, rows: List[Dict[str, Any]]) -> bytes:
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
        values = letter_values(row)
        copies = [deepcopy(u) for u in units]
        fill_fields(copies, values)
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
    return d


def _decode_logo(b64: str) -> Optional[bytes]:
    if not b64:
        return None
    if "," in b64[:80]:
        b64 = b64.split(",", 1)[1]
    try:
        data = base64.b64decode(b64, validate=False)
    except Exception as exc:
        raise ValueError("The logo image could not be read.") from exc
    if len(data) > 2 * 1024 * 1024:
        raise ValueError("The logo is too large (limit 2 MB).")
    from PIL import Image

    try:
        img = Image.open(io.BytesIO(data))
        img.verify()
    except Exception as exc:
        raise ValueError("The logo must be a PNG or JPG image.") from exc
    return data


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


def build_template_docx(design: Optional[Dict[str, Any]]) -> bytes:
    """A letter template (.docx) made from the designer form."""
    d = clean_design(design)
    latin, deva, size = d["latin_font"] or "Calibri", d["devanagari_font"] or "Mangal", d["font_size"]
    logo = _decode_logo(d["logo_b64"])

    doc = Document()
    sec = doc.sections[0]
    sec.page_width, sec.page_height = Cm(21.0), Cm(29.7)
    sec.left_margin = sec.right_margin = Cm(2.2)
    sec.top_margin, sec.bottom_margin = Cm(1.2), Cm(1.5)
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

    # header: logo on the left, institution lines on the right, a rule below
    if logo or d["header_title"] or d["header_subtitle"]:
        hdr = sec.header
        hdr.is_linked_to_previous = False
        first = hdr.paragraphs[0]
        t = hdr.add_table(rows=1, cols=2, width=Cm(16.6))
        _no_borders(t)
        t.alignment = WD_TABLE_ALIGNMENT.CENTER
        t.autofit = False
        widths = (Cm(4.6), Cm(12.0))
        for i, w in enumerate(widths):
            t.columns[i].width = w
            t.rows[0].cells[i].width = w
        left, right = t.rows[0].cells
        lp = left.paragraphs[0]
        if logo:
            lp.add_run().add_picture(io.BytesIO(logo), width=Cm(4.2))
        rp = right.paragraphs[0]
        rp.alignment = WD_ALIGN_PARAGRAPH.CENTER
        if d["header_title"]:
            _font(rp.add_run(d["header_title"]), latin, deva, size + 2, True)
        if d["header_subtitle"]:
            sp = right.add_paragraph()
            sp.alignment = WD_ALIGN_PARAGRAPH.CENTER
            _font(sp.add_run(d["header_subtitle"]), latin, deva, size, True)
        # the empty paragraph that Word requires after a table also carries the rule
        first._p.getparent().remove(first._p)
        rule = hdr.add_paragraph()
        _bottom_border(rule)

    def para(text="", align=None, bold=False, before=0, after=0, size_=None):
        p = doc.add_paragraph()
        if align:
            p.alignment = align
        p.paragraph_format.space_before = Pt(before)
        p.paragraph_format.space_after = Pt(after)
        if text:
            _add_marked_text(p, text, latin, deva, size_ or size, bold)
        return p

    # reference number (left) and date (right)
    date_txt = d["date_text"] or date.today().strftime("%d-%m-%Y")
    ref = doc.add_paragraph()
    ref.paragraph_format.space_before = Pt(10)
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
        p.paragraph_format.line_spacing = 1.5
    sigs = d["signatories"]
    if sigs:
        para("", before=60)
        t = doc.add_table(rows=1, cols=len(sigs))
        _no_borders(t)
        for i, s in enumerate(sigs):
            c = t.rows[0].cells[i]
            first_line = True
            for text, bold in ((s["name"], False), (s["role"], True), (s["extra"], False)):
                if not text:
                    continue
                p = c.paragraphs[0] if first_line else c.add_paragraph()
                first_line = False
                _font(p.add_run(text), latin, deva, size - 1, bold)
    # python-docx's blank starter paragraph is not needed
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
            runs.append({"text": r.text.replace("\t", "    "), "bold": bool(r.bold)})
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


def describe_letter(template: bytes, row: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """What one letter looks like, as plain data the app draws as a paper preview."""
    doc = _open_docx(template)
    units = [deepcopy(u) for u in _body_units(doc)]
    if row is not None:
        fill_fields(units, letter_values(row))
    header: List[Dict[str, Any]] = []
    sec = doc.sections[0]
    if sec.header is not None:
        for el in sec.header._element:
            header.extend(_describe(el, None, sec.header.part))
    blocks: List[Dict[str, Any]] = []
    for u in units:
        blocks.extend(_describe(u, None, doc.part))
    return {"header": header, "blocks": blocks}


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
    """Simple built-in renderer used when LibreOffice is not installed (text, bold, alignment, tables, logo)."""
    from fpdf import FPDF

    doc = _open_docx(docx_bytes)
    pdf = FPDF(unit="mm", format="A4")
    pdf.set_auto_page_break(False)
    pdf.add_font("Deva", "", os.path.join(_FONT_DIR, "NotoSansDevanagari-Regular.ttf"))
    pdf.add_font("Deva", "B", os.path.join(_FONT_DIR, "NotoSansDevanagari-Bold.ttf"))
    pdf.set_text_shaping(True)
    LM, RM, TOP = 22.0, 22.0, 14.0
    width = 210 - LM - RM

    logo_blob = None
    for rel in doc.part.package.iter_parts():
        if str(rel.partname).startswith("/word/media/"):
            logo_blob = rel.blob
            break

    def md(par: Dict[str, Any]) -> str:
        return "".join(("**" + r["text"] + "**") if r["bold"] and r["text"].strip() else r["text"] for r in par["runs"])

    def draw_par(par: Dict[str, Any], x: float, w: float, size: float = 11.5) -> None:
        text = md(par)
        if not text.strip():
            pdf.ln(size * 0.45)
            return
        pdf.set_font("Deva", "", size)
        pdf.set_x(x)
        align = {"center": "C", "right": "R", "justify": "J"}.get(par["align"], "L")
        pdf.multi_cell(w, size * 0.55, text, align=align, markdown=True, new_x="LMARGIN", new_y="NEXT")

    # split the document into letters at every page-break-before
    body_units = _body_units(doc)
    pages: List[List[Any]] = []
    for u in body_units:
        pb = u.find(".//" + qn("w:pageBreakBefore"))
        starts = pb is not None and (u.tag == qn("w:p"))
        if starts or not pages:
            pages.append([])
        pages[-1].append(u)
    header_desc = []
    sec = doc.sections[0]
    for el in sec.header._element:
        header_desc.extend(_describe(el))

    def draw_header() -> None:
        pdf.set_xy(LM, TOP)
        top = TOP
        lines: List[Dict[str, Any]] = []
        for b in header_desc:
            if b["type"] == "table":
                for row in b["rows"]:
                    for cell in row:
                        lines.extend([p for p in cell if p.get("type") == "p" and p["runs"]])
            elif b["type"] == "p" and b["runs"]:
                lines.append(b)
        if logo_blob:
            try:
                import io as _io
                pdf.image(_io.BytesIO(logo_blob), x=LM, y=top, w=38)
            except Exception:
                pass
        y = top + 2
        for ln in lines:
            pdf.set_xy(LM + 44, y)
            pdf.set_font("Deva", "B", 13)
            pdf.multi_cell(width - 44, 6, md(ln), align="C", markdown=True)
            y = pdf.get_y()
        yb = max(y, top + 22) + 2
        pdf.set_draw_color(0, 0, 0)
        pdf.set_line_width(0.5)
        pdf.line(LM - 10, yb, 210 - RM + 10, yb)
        pdf.set_y(yb + 6)

    for units in pages:
        pdf.add_page()
        draw_header()
        for u in units:
            for d in _describe(u):
                if d["type"] == "p":
                    # a left/right split written with a tab (reference no. and date)
                    texts = [r["text"] for r in d["runs"]]
                    if any("    " in t for t in texts) and len(d["runs"]) == 1 and "    " in texts[0]:
                        left, right = texts[0].split("    ", 1)
                        pdf.set_font("Deva", "", 11.5)
                        y0 = pdf.get_y()
                        pdf.set_x(LM)
                        pdf.cell(width / 2, 6, left.strip())
                        pdf.set_xy(LM + width / 2, y0)
                        pdf.cell(width / 2, 6, right.strip(), align="R", new_x="LMARGIN", new_y="NEXT")
                    else:
                        draw_par(d, LM, width)
                        if d["align"] == "justify":
                            pdf.ln(3)
                elif d["type"] == "table":
                    pdf.ln(18)
                    for row in d["rows"]:
                        n = max(1, len(row))
                        cw = width / n
                        y0 = pdf.get_y()
                        ymax = y0
                        for i, cell in enumerate(row):
                            pdf.set_y(y0)
                            for par in cell:
                                if par.get("type") == "p":
                                    draw_par(par, LM + i * cw, cw - 2, 10.5)
                            ymax = max(ymax, pdf.get_y())
                        pdf.set_y(ymax)
    out = pdf.output()
    return bytes(out)


def docx_to_pdf(docx_bytes: bytes) -> Tuple[bytes, str]:
    """(pdf bytes, engine). The engine is 'libreoffice' (exact copy of the Word layout) or 'builtin'."""
    pdf = _convert_with_libreoffice(docx_bytes)
    if pdf:
        return pdf, "libreoffice"
    return _fallback_pdf(docx_bytes), "builtin"
