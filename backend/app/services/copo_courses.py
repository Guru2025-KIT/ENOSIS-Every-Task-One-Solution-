"""
CO-PO course catalogue built from the WORKLOAD (teaching assignments), grouped semester-wise.

Nothing here is hard-coded to a department: the subjects come from the workload sheet the admin
uploaded, the year comes from the class (division), and the semester is worked out from that year
and the current term (Odd / Even) set in the timetable schedule.
"""
import re
from typing import Any, Dict, Iterable, List, Optional, Tuple

ROMAN = {1: "I", 2: "II", 3: "III", 4: "IV", 5: "V", 6: "VI", 7: "VII", 8: "VIII"}
YEAR_LABEL = {1: "F.Y. B.Tech", 2: "S.Y. B.Tech", 3: "T.Y. B.Tech", 4: "Final Year B.Tech"}

# Words that name a year inside a class name, e.g. "SY-A", "S.Y. CSE B", "TE Comp", "Final Year AIML".
_YEAR_WORDS = [
    (1, r"\b(?:f\.?\s?y\.?|f\.?\s?e\.?|first\s*year|1st\s*year|year\s*1)\b"),
    (2, r"\b(?:s\.?\s?y\.?|s\.?\s?e\.?|second\s*year|2nd\s*year|year\s*2)\b"),
    (3, r"\b(?:t\.?\s?y\.?|t\.?\s?e\.?|third\s*year|3rd\s*year|year\s*3)\b"),
    (4, r"\b(?:b\.?\s?e\.?|l\.?\s?y\.?|final\s*year|fourth\s*year|4th\s*year|year\s*4)\b"),
]
_SEM_WORD = re.compile(r"(?:sem(?:ester)?\.?\s*)?(\b[ivx]+\b|\b[1-8]\b)", re.I)
_ROMAN_TO_INT = {v.lower(): k for k, v in ROMAN.items()}


def year_from_class_name(name: str) -> Optional[int]:
    text = (name or "").strip().lower()
    if not text:
        return None
    for year, pattern in _YEAR_WORDS:
        if re.search(pattern, text):
            return year
    return None


def term_parity(term_text: Optional[str]) -> str:
    """'Even 2026' -> 'even', anything else (including empty) -> 'odd'."""
    return "even" if "even" in (term_text or "").lower() else "odd"


def semester_number(year: int, parity: str) -> int:
    year = min(max(int(year or 1), 1), 4)
    return year * 2 if parity == "even" else year * 2 - 1


def parse_semester_text(text: Optional[str]) -> Optional[int]:
    """'Semester IV', 'Sem 4', 'IV', '4' -> 4. Returns None if it is not a semester."""
    raw = (text or "").strip().lower()
    if not raw:
        return None
    m = re.search(r"\b([1-8])\b", raw)
    if m:
        return int(m.group(1))
    m = re.search(r"\b(viii|vii|vi|iv|v|iii|ii|i)\b", raw)
    if m:
        return _ROMAN_TO_INT.get(m.group(1))
    return None


def semester_label(number: int) -> str:
    return f"Semester {ROMAN.get(number, number)}"


def class_year_and_semester(division_name: str, division_year: int, division_semester: Optional[str], parity: str) -> Tuple[int, int]:
    """Year of study and semester number for one class."""
    year = year_from_class_name(division_name) or division_year or 1
    year = min(max(int(year), 1), 4)
    sem = parse_semester_text(division_semester)
    if sem is not None:
        # a semester stored on the class wins, and tells us the year too
        return (sem + 1) // 2, sem
    return year, semester_number(year, parity)


def _norm(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", " ", (text or "").lower()).strip()


def build_courses(rows: Iterable[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """
    rows: one dict per (subject, class) pair from the workload with keys
      subject_id, code, name, is_lab, division_name, year, semester (number)
    Same subject taught to several classes of one semester becomes ONE course with a class list.
    """
    merged: Dict[Tuple[str, int], Dict[str, Any]] = {}
    for r in rows:
        key = ((r.get("code") or "").strip().upper() or _norm(r["name"]), r["semester"])
        c = merged.get(key)
        if c is None:
            c = {
                "code": (r.get("code") or "").strip() or _auto_code(r["name"]),
                "name": r["name"],
                "year": YEAR_LABEL.get(r["year"], f"Year {r['year']}"),
                "year_number": r["year"],
                "semester": semester_label(r["semester"]),
                "semester_number": r["semester"],
                "divisions": [],
                "types": [],
                "is_custom": False,
                "is_assigned": True,
            }
            merged[key] = c
        if r.get("division_name") and r["division_name"] not in c["divisions"]:
            c["divisions"].append(r["division_name"])
        t = "Lab" if r.get("is_lab") else "Theory"
        if t not in c["types"]:
            c["types"].append(t)
    out = list(merged.values())
    out.sort(key=lambda c: (c["semester_number"], c["name"].lower()))
    return out


def _auto_code(name: str) -> str:
    letters = "".join(w[0] for w in re.findall(r"[A-Za-z0-9]+", name or "")[:5]).upper()
    return f"SUB-{letters or 'X'}"


def group_by_semester(courses: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    groups: Dict[int, Dict[str, Any]] = {}
    for c in courses:
        g = groups.setdefault(c["semester_number"], {
            "semester": c["semester"], "semester_number": c["semester_number"],
            "year": c["year"], "courses": [],
        })
        g["courses"].append(c)
    return [groups[k] for k in sorted(groups)]


def record_progress(payload: Dict[str, Any]) -> int:
    """How much of the seven data-entry steps is filled in (0-100)."""
    def any_marks_ise(ex):
        return any((s or {}).get("marks") is not None for s in (ex or {}).get("scores", []))

    def any_marks_q(ex):
        for s in (ex or {}).get("student_scores", []):
            if any(v is not None for v in (s.get("scores") or {}).values()):
                return True
        return False

    survey = payload.get("survey") or []
    steps = [
        any(v for row in (payload.get("matrix") or []) for v in row),
        bool(payload.get("roster")),
        any_marks_ise(payload.get("ise1")),
        any_marks_q(payload.get("mse")),
        any_marks_ise(payload.get("ise2")),
        any_marks_q(payload.get("ese")),
        any((r.get("strongly_agree_3", 0) + r.get("agree_2", 0) + r.get("neutral_1", 0)) > 0 for r in survey),
    ]
    return round(100 * sum(1 for s in steps if s) / len(steps))
