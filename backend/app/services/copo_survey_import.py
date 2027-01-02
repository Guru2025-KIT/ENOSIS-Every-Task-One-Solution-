"""
Reads an Excel / CSV export of a Google Form (course exit survey) and counts the answers per question.

* Question columns are found automatically: a column whose (non-empty) answers are mostly Likert words
  (Strongly Agree, Agree, Neutral, Disagree, Strongly Disagree). Timestamp, e-mail, name, roll number and
  any other column are ignored.
* Empty cells and answers that are not Likert words are not counted (they are reported as blank / invalid).
* A column is tied to a CO when its heading says so ("CO1", "CO 2", "CO-3"); otherwise the faculty
  chooses the CO in the preview.
Only counts are returned - no student data leaves this function.
"""
from __future__ import annotations

import csv
import io
import re
from typing import Any, Dict, List, Optional, Tuple

MAX_BYTES = 10 * 1024 * 1024

LEVELS = ("strongly_agree", "agree", "neutral", "disagree", "strongly_disagree")

_CO_RE = re.compile(r"(?<![A-Za-z0-9])C\.?O\.?\s*[-_.:]?\s*(\d{1,2})(?!\d)", re.I)


def normalise_answer(value: Any) -> Optional[str]:
    """'Strongly agree ', '5 - Strongly Agree', 'AGREE.' -> level key; anything else -> None."""
    if value is None:
        return None
    t = str(value).strip().lower()
    if not t:
        return None
    t = re.sub(r"^\(?\d+\)?\s*[-–:.)]?\s*", "", t)  # leading scale number: "5 - ", "4.", "(3)"
    t = re.sub(r"[^a-z ]", " ", t)
    t = re.sub(r"\s+", " ", t).strip()
    return {
        "strongly agree": "strongly_agree",
        "agree": "agree",
        "neutral": "neutral",
        "neither agree nor disagree": "neutral",
        "disagree": "disagree",
        "strongly disagree": "strongly_disagree",
    }.get(t)


def _sheets(data: bytes, filename: str) -> List[Tuple[str, List[List[Any]]]]:
    if not data:
        raise ValueError("The file is empty.")
    if len(data) > MAX_BYTES:
        raise ValueError("The file is too large (limit 10 MB).")
    name = (filename or "").lower()
    out: List[Tuple[str, List[List[Any]]]] = []
    try:
        if name.endswith((".csv", ".txt")):
            text = data.decode("utf-8-sig", errors="replace")
            out.append(("CSV", [r for r in csv.reader(io.StringIO(text))]))
        elif name.endswith(".xls"):
            import xlrd

            wb = xlrd.open_workbook(file_contents=data)
            for s in wb.sheets():
                out.append((s.name, [s.row_values(r) for r in range(s.nrows)]))
        else:
            from openpyxl import load_workbook

            wb = load_workbook(io.BytesIO(data), data_only=True, read_only=True)
            for ws in wb.worksheets:
                out.append((ws.title, [list(r) for r in ws.iter_rows(values_only=True)]))
    except Exception as exc:
        raise ValueError("This file could not be read. Upload the .xlsx or .xls file downloaded from Google Forms.") from exc
    return out


def _analyse_sheet(rows: List[List[Any]]) -> List[Dict[str, Any]]:
    if not rows:
        return []
    header_idx = 0
    # header = first non-empty row (Google Forms puts it on row 1)
    for i, r in enumerate(rows[:10]):
        if any(str(c).strip() for c in r if c is not None):
            header_idx = i
            break
    header = rows[header_idx]
    body = rows[header_idx + 1:]
    cols: List[Dict[str, Any]] = []
    for c, head in enumerate(header):
        title = str(head).strip() if head is not None else ""
        if not title:
            continue
        counts = {k: 0 for k in LEVELS}
        invalid = blank = 0
        for r in body:
            v = r[c] if c < len(r) else None
            if v is None or str(v).strip() == "":
                blank += 1
                continue
            lvl = normalise_answer(v)
            if lvl is None:
                invalid += 1
            else:
                counts[lvl] += 1
        valid = sum(counts.values())
        answered = valid + invalid
        if valid == 0 or valid < 0.6 * answered:
            continue  # not a Likert question column
        m = _CO_RE.search(title)
        cols.append({
            "column": c,
            "title": title,
            "co": f"CO{int(m.group(1))}" if m else "",
            "strongly_agree": counts["strongly_agree"],
            "agree": counts["agree"],
            "neutral": counts["neutral"],
            "disagree": counts["disagree"],
            "strongly_disagree": counts["strongly_disagree"],
            "invalid": invalid,
            "blank": blank,
            "responses": answered,
        })
    return cols


def parse_survey(data: bytes, filename: str, co_count: int) -> Dict[str, Any]:
    """-> {sheet, rows_read, questions:[...], warnings:[...]}. Raises ValueError for unusable files."""
    best_name, best_cols, best_rows = "", [], 0
    for name, rows in _sheets(data, filename):
        cols = _analyse_sheet(rows)
        if len(cols) > len(best_cols):
            best_name, best_cols, best_rows = name, cols, max(len(rows) - 1, 0)
    if not best_cols:
        raise ValueError(
            "No survey question columns were found. The answers must be Strongly Agree / Agree / Neutral / "
            "Disagree / Strongly Disagree.")
    warnings: List[str] = []
    valid_cos = {f"CO{i}" for i in range(1, co_count + 1)}
    used: Dict[str, int] = {}
    for q in best_cols:
        if q["co"] and q["co"] not in valid_cos:
            warnings.append(f'"{q["title"]}" mentions {q["co"]}, which this course does not have. Choose the CO in the preview.')
            q["co"] = ""
        if q["co"]:
            used[q["co"]] = used.get(q["co"], 0) + 1
    unmapped = [q for q in best_cols if not q["co"]]
    if unmapped and not used and len(best_cols) == co_count:
        for i, q in enumerate(best_cols, start=1):  # no CO in any heading: columns follow CO order
            q["co"] = f"CO{i}"
        warnings.append("The question headings do not name the COs, so the questions were matched to CO1, CO2, ... "
                        "in the order of the columns. Please check the CO shown against each question.")
    elif unmapped:
        warnings.append(f"{len(unmapped)} question(s) could not be matched to a CO. Choose the CO for them in the preview "
                        "or leave them out.")
    dup = [co for co, n in used.items() if n > 1]
    if dup:
        warnings.append(f"More than one question is tied to {', '.join(sorted(dup))}. Only one question can be used for each CO.")
    return {"sheet": best_name, "rows_read": best_rows, "questions": best_cols, "warnings": warnings}
