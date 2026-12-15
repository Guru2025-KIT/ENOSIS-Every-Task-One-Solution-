"""Generic importer for a department "workload distribution" workbook.

Test/dev utility only - the engine itself never sees spreadsheets. It mirrors what the
Flutter uploader does (merged faculty cells, class-name clean-up, theory/practical hours)
and derives everything from the sheet: no class, teacher or subject names are hard-coded.
"""
from __future__ import annotations

import re
from collections import defaultdict
from typing import Dict, List, Optional

import openpyxl

YEAR_WORDS = [
    (r"\b(first|fy|f\.?\s*y)\b", "FY"),
    (r"\b(second|sy|s\.?\s*y)\b", "SY"),
    (r"\b(third|ty|t\.?\s*y)\b", "TY"),
    (r"\b(final|last|b\.?\s*tech|btech)\b", "BTECH"),
]


def _year(raw: str) -> Optional[str]:
    t = raw.lower().replace("\n", " ")
    t2 = re.sub(r"[.\s]+", "", t)
    for key, label in (("firstyear", "FY"), ("fy", "FY"), ("sy", "SY"), ("ty", "TY"), ("btech", "BTECH")):
        if t2.startswith(key):
            return label
    return None


def parse_class(raw: str, known_streams: List[str]) -> List[str]:
    """'T. Y(AIML A)' -> ['TY-AIML-A'];  'T. Y(AIML )-TY(DS)' -> ['TY-AIML','TY-DS'] (division-less)."""
    parts = [p for p in re.split(r"\s*[,&]\s*|\)\s*-\s*(?=[A-Za-z. ]+\()", raw.replace("\n", " ")) if p.strip()]
    out: List[str] = []
    for p in parts:
        y = _year(p)
        if not y:
            continue
        up = re.sub(r"[^A-Z0-9 ]", " ", p.upper())
        toks = up.split()
        streams = [s for s in known_streams if s in toks] or [s for s in known_streams if s in up]
        # division: a single letter AFTER the stream token (or the last single-letter token that follows the year)
        div = None
        after = toks[1:]
        for i, t in enumerate(after):
            if t in known_streams:
                after = after[i + 1:]
                break
        for t in after:
            if len(t) == 1 and t.isalpha() and t not in ("Y",):
                div = t
                break
        for st in streams or ["CORE"]:
            out.append("-".join(x for x in (y, st, div) if x))
    return out


def load_workload(path: str, streams: Optional[List[str]] = None) -> List[dict]:
    wb = openpyxl.load_workbook(path, data_only=True)
    ws = wb.worksheets[0]
    rows = list(ws.iter_rows(values_only=True))
    hdr = next(i for i, r in enumerate(rows) if r and r[0] and "sr" in str(r[0]).lower() and r[1] and "faculty" in str(r[1]).lower())
    head = [str(c or "").lower() for c in rows[hdr]]

    def col(*keys, default):
        for i, h in enumerate(head):
            if any(k in h for k in keys):
                return i
        return default

    c_fac, c_cls = col("faculty", default=1), col("class", default=3)
    c_name, c_th, c_pr = col("course", default=4), col("theory", default=5), col("pract", default=7)

    if streams is None:  # discover stream tokens from the sheet itself (upper-case words inside brackets)
        cnt: Dict[str, int] = defaultdict(int)
        for r in rows[hdr + 1:]:
            for tok in re.findall(r"[A-Z]{2,}", str(r[c_cls] or "").upper()):
                if tok not in ("FIRST", "YEAR", "BTECH", "TECH", "SY", "TY", "FY"):
                    cnt[tok] += 1
        streams = [t for t, n in cnt.items() if n >= 3]

    raw: List[dict] = []
    last = ""
    for r in rows[hdr + 1:]:
        fac = str(r[c_fac] or "").strip()
        if fac and fac not in ("*", "x"):
            last = fac
        cls_raw, name = str(r[c_cls] or "").strip(), re.sub(r"\s+", " ", str(r[c_name] or "")).strip()
        if not cls_raw or not name or "total" in cls_raw.lower() or "project phase" in name.lower():
            continue
        th = int(r[c_th] or 0) if str(r[c_th] or "").replace(".0", "").isdigit() else 0
        pr = int(r[c_pr] or 0) if str(r[c_pr] or "").replace(".0", "").isdigit() else 0
        if th == 0 and pr == 0:
            continue
        m = re.match(r"^\(?([A-Z]{3,}\d+[A-Z0-9]*)\)?[\s\-]*(.*)$", name)
        code, title = (m.group(1), m.group(2)) if m else ("", name)
        raw.append({"faculty": last, "code": code, "name": title.strip(" -") or name, "theory": th, "prac": pr, "classes": parse_class(cls_raw, streams)})
    return expand(raw)


def expand(raw: List[dict]) -> List[dict]:
    """Division-less classes ('TY-AIML') expand to every division seen for that year+stream."""
    divs: Dict[str, set] = defaultdict(set)
    for r in raw:
        for c in r["classes"]:
            p = c.split("-")
            if len(p) == 3:
                divs["-".join(p[:2])].add(p[2])
    out: List[dict] = []
    for r in raw:
        cls: List[str] = []
        for c in r["classes"]:
            cls += [f"{c}-{d}" for d in sorted(divs[c])] if (len(c.split("-")) == 2 and divs.get(c)) else [c]
        for c in cls:
            if r["theory"]:
                out.append({"faculty": r["faculty"], "subject": r["name"], "code": r["code"], "class": c, "type": "Theory", "hours": r["theory"]})
            if r["prac"]:
                P = r["prac"]
                # a teacher's practical hours = (groups covered) x (session length); an odd short
                # remainder (e.g. 3h) is one single block rather than silently losing an hour
                if P % 2 and P <= 3:
                    sizes = [P]
                else:
                    sizes = [2] * max(1, P // 2) + ([P % 2] if P % 2 and P > 3 else [])
                for h in sizes:
                    out.append({"faculty": r["faculty"], "subject": r["name"], "code": r["code"], "class": c, "type": "Lab", "hours": h})
    return out
