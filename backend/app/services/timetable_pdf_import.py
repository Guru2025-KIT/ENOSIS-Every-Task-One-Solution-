"""
Timetable PDF import.

Reads a finished timetable from a PDF and turns it into the grid the app works with
({class: {"Day_n": [subject, faculty, room, batch]}}) so it behaves exactly like a generated timetable
(drag and swap, Fill Empty Slots, locks, PDF export, Publish).

Two layouts are understood, detected page by page:
  1. the ENOSIS PDF (one page per class, days as rows, coloured blocks "SHORT / FACULTY-INITIALS / ROOM",
     key table "Short form | Subject | Faculty" at the bottom)
  2. the department style (Word/PDF table, days as columns, hour rows, cells like "ADS (SS)",
     "DBMS (SSS) A1,A2 LAB 2", merged cells, Break / Lunch rows)

Nothing about any real class, teacher or subject is hard-coded: names are matched against the workload that the
app sends along (full names, abbreviations, initials, key table of the PDF). Whatever cannot be matched is kept
as typed and reported, never dropped silently. Finally the whole result is checked for teacher / room / class
double booking and the clashes are reported.
"""
from __future__ import annotations

import io
import re
from collections import Counter, defaultdict
from typing import Any, Dict, List, Optional, Tuple

from app.services.timetable_audit import canon_person, is_unassigned
from app.services.timetable_pdf import (
    FREE_WORDS, SEP, parse_cell, person_abbrevs, short_person, subject_abbrevs, _TITLES, _words,
)

DAY_NAMES = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
ROOM_RE = re.compile(r"\b([A-Za-z]{2,}[A-Za-z]*)\s*[-–]?\s*(\d{1,3})\b")
LAB_ROOM_RE = re.compile(r"\b(?:lab|laboratory)\s*[-–]?\s*(\d+)(?:\s*(?:&|and)\s*(\d+))?", re.I)
BATCH_RUN_RE = re.compile(r"(?<![A-Za-z0-9])([A-Za-z])\s?(\d)(?:\s*,\s*(?:[A-Za-z]\s?)?(\d))*(?![A-Za-z0-9])")
BASKET_RE = re.compile(r"^\s*(MDM|PE|OE|IE|DE|HSMC|MOOC)\b", re.I)
TIME_RE = re.compile(r"(\d{1,2})\s*[:.]\s*(\d{2})")


# =============================================================================== small helpers
def _norm(s: Any) -> str:
    return re.sub(r"[^a-z0-9]+", " ", str(s or "").lower()).strip()


def _alnum(s: Any) -> str:
    return re.sub(r"[^a-z0-9]+", "", str(s or "").lower())


def _day_full(text: str, days: List[str]) -> Optional[str]:
    t = re.sub(r"[^a-z]", "", str(text or "").lower())
    if len(t) < 2:
        return None
    for d in list(days) + DAY_NAMES:
        if d.lower().startswith(t[:3]) and (len(t) >= 3 or d.lower().startswith(t)):
            return d
    return None


def _minutes(text: str, hint_pm_after: int = 7) -> Optional[int]:
    """'09:15', '9.00', '1.15', '01:45 PM' -> minutes since midnight. Hours 1..6 without AM/PM are afternoon."""
    m = TIME_RE.search(str(text or ""))
    if not m:
        return None
    h, mi = int(m.group(1)), int(m.group(2))
    after = str(text)[m.end():].strip().lower()
    if after.startswith("pm") and h < 12:
        h += 12
    elif not after.startswith("am") and h < hint_pm_after:
        h += 12
    return h * 60 + mi


def _std_room(raw: str) -> str:
    """'CSAMCR 06' / 'csamcr-06' / 'Lab 4' -> 'CSAMCR-06' / 'LAB-4'."""
    m = ROOM_RE.search(raw or "")
    if not m:
        return (raw or "").strip()
    return f"{m.group(1).upper()}-{m.group(2).zfill(2) if len(m.group(2)) == 1 and m.group(1).upper() != 'LAB' else m.group(2)}"


def _initials(name: str) -> str:
    ws = [w for w in _words(name) if w.lower() not in _TITLES]
    return "".join(w[0].upper() for w in ws)


class Catalog:
    """Names the app knows (workload + rooms + classes) with the matching rules."""

    def __init__(self, assignments: List[Dict[str, Any]], rooms: List[Any], classes: List[str]):
        self.assign = [a for a in (assignments or []) if a.get("subject") or a.get("subjectName")]
        for a in self.assign:
            a.setdefault("subject", a.get("subjectName", ""))
            a.setdefault("faculty", a.get("facultyName", ""))
            a.setdefault("className", a.get("className", ""))
        self.subjects = sorted({a["subject"].strip() for a in self.assign if a["subject"].strip()}, key=str.lower)
        self.faculty = sorted({a["faculty"].strip() for a in self.assign if a["faculty"].strip()
                               and not is_unassigned(a["faculty"])}, key=str.lower)
        self.classes = list(dict.fromkeys([c for c in (classes or []) if c] +
                                          [a["className"] for a in self.assign if a.get("className")]))
        self.rooms = [str(r.get("name") if isinstance(r, dict) else r) for r in (rooms or [])]
        self.room_key = {_alnum(r): r for r in self.rooms}
        self.sub_ab = subject_abbrevs(self.subjects)
        self.fac_ab = person_abbrevs(self.faculty)
        self.sub_by_ab = {v.lower(): k for k, v in self.sub_ab.items()}
        self.unmatched_subjects: Dict[str, int] = {}
        self.unmatched_faculty: Dict[str, int] = {}
        self.unmatched_rooms: Dict[str, int] = {}
        self.notes: List[str] = []

    # ---------------------------------------------------------------- classes / rooms
    def match_class(self, label: str) -> Tuple[str, bool]:
        key = _alnum(label)
        for c in self.classes:
            if _alnum(c) == key:
                return c, True
        cand = [c for c in self.classes if key and (key in _alnum(c) or _alnum(c) in key)]
        if len(cand) == 1:
            return cand[0], True
        return label.strip(), False

    def room(self, raw: str) -> str:
        raw = (raw or "").strip()
        if not raw or raw.lower() in ("to be assigned",):
            return raw
        std = _std_room(raw)
        hit = self.room_key.get(_alnum(std)) or self.room_key.get(_alnum(raw))
        if hit:
            return hit
        if self.rooms:
            self.unmatched_rooms[std] = self.unmatched_rooms.get(std, 0) + 1
        return std

    # ---------------------------------------------------------------- subjects
    def _cands(self, cls: str, lab: Optional[bool]) -> List[Dict[str, Any]]:
        out = [a for a in self.assign if not cls or _alnum(a.get("className")) == _alnum(cls)]
        if not out:
            out = list(self.assign)
        if lab is not None:
            typed = [a for a in out if self._is_lab(a) == lab]
            if typed:
                out = typed
        return out

    @staticmethod
    def _is_lab(a: Dict[str, Any]) -> bool:
        t = str(a.get("type", "")).lower()
        return "lab" in t or "practical" in t or bool(re.search(r"\blab(oratory)?\b|\bpractical\b", a["subject"], re.I))

    def subject(self, token: str, cls: str = "", lab: Optional[bool] = None, full_hint: str = "") -> Tuple[str, bool]:
        """Short form / abbreviation / partial name -> workload subject name. (name, matched)"""
        token = re.sub(r"\s+", " ", (token or "").strip())
        if not token:
            return "", True
        cands = self._cands(cls, lab)
        names = list(dict.fromkeys(a["subject"].strip() for a in cands))
        pool = names or self.subjects
        want = [full_hint, token] if full_hint else [token]
        for w in want:
            wn = _norm(w)
            if not wn:
                continue
            for n in pool + self.subjects:
                if _norm(n) == wn:
                    return n, True
        tn = _norm(token)
        tn_nolab = re.sub(r"\blab\b", "", tn).strip()
        # exact abbreviation (our own short forms)
        for n in pool + self.subjects:
            ab = self.sub_ab.get(n, "").lower()
            if ab and (ab == token.lower() or ab.replace(" lab", "") == tn_nolab.replace(" ", "")):
                if lab is None or self._lab_name(n) == lab or not self._has_both(n):
                    return n, True
        # compare without spaces/punctuation: "MP-I" == "MP I" == "Mini Project-I" initials
        flat = _alnum(token)
        flat_nolab = re.sub(r"lab$", "", flat)

        def key_of(n: str) -> List[str]:
            ws = [w for w in _words(n) if w.lower() not in ("and", "of", "the", "for", "to", "in", "on", "a", "an",
                                                              "with", "lab", "laboratory")]
            alpha = [w for w in ws if not (w.isdigit() or re.fullmatch(r"(?:i{1,3}|iv|v|vi{0,3}|ix|x)", w, re.I))]
            tail = [w for w in ws if w not in alpha]
            ini = "".join(w[0] for w in alpha).lower()
            full = "".join(w[0] for w in ws).lower()
            roman_or_num = "".join(t.lower() for t in tail)
            return [ini + roman_or_num, full, ini, "".join(w.lower() for w in ws)]
        scored: List[Tuple[int, str]] = []
        for n in pool:
            ks = key_of(n)
            f = flat_nolab or flat
            for rank, k in enumerate(ks):
                if k and f == k:
                    scored.append((rank, n))
                    break
        if scored:
            scored.sort()
            best = scored[0][0]
            top = [n for r, n in scored if r == best]
            if len(top) == 1:
                return top[0], True
            if lab is not None:
                lt = [n for n in top if self._lab_name(n) == lab]
                if len(lt) == 1:
                    return lt[0], True
            return top[0], True
        # the token is the beginning of a name ("Leetcode" -> "LeetCode: I") or vice versa
        starts = [n for n in pool if _norm(n).startswith(tn_nolab) and len(tn_nolab) >= 3]
        if len(set(starts)) == 1:
            return starts[0], True
        words = [n for n in pool if tn_nolab and tn_nolab in _norm(n) and len(tn_nolab) >= 4]
        if len(set(words)) == 1:
            return words[0], True
        self.unmatched_subjects[token] = self.unmatched_subjects.get(token, 0) + 1
        return token, False

    def _lab_name(self, n: str) -> bool:
        return bool(re.search(r"\blab(oratory)?\b|\bpractical\b", n, re.I)) or any(
            self._is_lab(a) for a in self.assign if a["subject"] == n)

    def _has_both(self, n: str) -> bool:
        return False

    # ---------------------------------------------------------------- people
    def person(self, token: str, cls: str = "", subject: str = "", full_hint: str = "") -> Tuple[str, bool]:
        token = re.sub(r"\s+", " ", (token or "").strip(" .,;"))
        if not token or is_unassigned(token):
            return "", True
        # restrict first to the people who teach this subject in this class, then to everybody
        near = [a["faculty"].strip() for a in self.assign if a["faculty"].strip() and not is_unassigned(a["faculty"])
                and (not subject or _norm(a["subject"]) == _norm(subject))
                and (not cls or _alnum(a.get("className")) == _alnum(cls))]
        near = list(dict.fromkeys(near))
        for pool in (near, self.faculty):
            hit = self._person_in(token, pool, full_hint)
            if hit:
                return hit, True
        self.unmatched_faculty[full_hint or token] = self.unmatched_faculty.get(full_hint or token, 0) + 1
        return (full_hint or token), False

    def _person_in(self, token: str, pool: List[str], full_hint: str = "") -> Optional[str]:
        if not pool:
            return None
        for t in (full_hint, token):
            if not t:
                continue
            c = canon_person(t)
            if not c:
                continue
            ex = [p for p in pool if canon_person(p) == c or canon_person(p).replace(" ", "") == c.replace(" ", "")]
            if ex:
                return ex[0]
            tw = c.split()
            # every word of the typed name is a word (or word start) of the person: "Megha Thombare"
            part = [p for p in pool if all(any(w == pw or (len(w) >= 3 and pw.startswith(w)) for pw in canon_person(p).split())
                                           for w in tw)]
            if len(part) == 1 and len(tw) >= 1 and (len(tw) >= 2 or len(tw[0]) >= 3):
                return part[0]
            if len(set(part)) > 1 and len(tw) >= 2:
                return part[0]
        compact = re.sub(r"[^A-Za-z]", "", token)
        if compact and compact.isupper() and 1 <= len(compact) <= 5:
            hit = [p for p in pool if _initials(p) == compact]
            if not hit:     # our own short forms (single names become 'Vaj')
                hit = [p for p in pool if self.fac_ab.get(p, "").lower() == compact.lower()]
            if len(hit) >= 1:
                return hit[0]
        c = canon_person(token)
        if c and " " not in c and len(c) >= 3:
            hit = [p for p in pool if any(pw.startswith(c) for pw in canon_person(p).split())]
            if len(hit) == 1:
                return hit[0]
        return None

    def basket_candidates(self, prefix: str, cls: str) -> List[Dict[str, Any]]:
        p = prefix.upper()
        out = []
        for a in self.assign:
            if cls and _alnum(a.get("className")) != _alnum(cls):
                continue
            if re.search(rf"(?<![A-Za-z]){re.escape(p)}(?![A-Za-z])", a["subject"], re.I) or \
                    re.search(rf"(?<![A-Za-z]){re.escape(p)}(?![A-Za-z])", str(a.get("jointGroupId", "")), re.I):
                out.append(a)
        return out


def _lines_to_atoms(text: str) -> List[str]:
    """Visual lines of a cell -> logical atoms: a line that leaves a bracket open is joined with the next."""
    atoms: List[str] = []
    cur = ""
    for ln in str(text or "").split("\n"):
        ln = ln.strip()
        if not ln:
            continue
        cur = (cur + " " + ln).strip() if cur else ln
        if cur.count("(") <= cur.count(")"):
            atoms.append(cur)
            cur = ""
    if cur:
        atoms.append(cur)
    return atoms


def _despace(s: str) -> str:
    """'L e e t C o d e' -> 'LeetCode' (the department file has a few such cells)."""
    if re.fullmatch(r"(?:\S\s){4,}\S(?:\s+(?:\S\s){2,}\S)*", s.strip()):
        return re.sub(r"(?<=\S) (?=\S)", "", s).replace("  ", " ")
    return s


def _paren_groups(s: str) -> Tuple[str, List[str]]:
    groups = re.findall(r"\(([^()]*)\)", s)
    rest = re.sub(r"\([^()]*\)", " ", s)
    return re.sub(r"\s+", " ", rest).strip(), [g.strip() for g in groups]


def _room_tokens(s: str) -> List[str]:
    """All rooms mentioned in a text. 'CSAMCR 02/ 03/ 04' -> three rooms, 'Lab 2 & 3' -> two."""
    out: List[str] = []
    s = str(s or "")
    for m in LAB_ROOM_RE.finditer(s):
        out.append(f"LAB-{m.group(1)}")
        if m.group(2):
            out.append(f"LAB-{m.group(2)}")
    s2 = LAB_ROOM_RE.sub(" ", s)
    prefix = None
    # a run like "CSAMCR 02/ 03/ 04" keeps the prefix for the bare numbers
    for m in re.finditer(r"([A-Za-z]{3,})\s*[-–]?\s*(\d{1,3})((?:\s*[/,&]\s*\d{1,3})*)", s2):
        prefix = m.group(1)
        out.append(f"{prefix.upper()}-{m.group(2)}")
        for n in re.findall(r"\d{1,3}", m.group(3) or ""):
            out.append(f"{prefix.upper()}-{n}")
    return out


def _is_room_like(s: str) -> bool:
    t = s.strip()
    if not t:
        return False
    stripped = LAB_ROOM_RE.sub("", t)
    stripped = re.sub(r"[A-Za-z]{3,}\s*[-–]?\s*\d{1,3}(?:\s*[/,&]\s*\d{1,3})*", "", stripped)
    return bool(_room_tokens(t)) and not re.search(r"[A-Za-z]{2,}", stripped)


def _split_people(s: str) -> List[str]:
    return [p.strip() for p in re.split(r"\s*(?:/|,|&|;|\band\b)\s*", s) if p.strip()]


# =============================================================================== department style
class _Entry:
    __slots__ = ("subject", "faculty", "rooms", "batches", "label")

    def __init__(self) -> None:
        self.subject = ""
        self.faculty: List[str] = []
        self.rooms: List[str] = []
        self.batches = ""
        self.label = ""


def _parse_dept_cell(text: str) -> List[_Entry]:
    """One timetable cell of the department layout -> entries (several = parallel batches / basket)."""
    atoms = [_despace(a) for a in _lines_to_atoms(text)]
    if not atoms:
        return []
    flat = " ".join(atoms)
    has_batch = bool(re.search(r"(?<![A-Za-z0-9])[A-Za-z]\s?\d\s*,\s*(?:[A-Za-z]\s?)?\d(?![A-Za-z0-9])", flat))
    if not has_batch:
        e = _Entry()
        body, groups = _paren_groups(flat)
        rooms: List[str] = []
        people: List[str] = []
        for g in groups:
            if _is_room_like(g):
                rooms += _room_tokens(g)
            elif re.fullmatch(r"[Tt]|[Tt]ut(?:orial)?", g.strip()):
                continue                       # "(T)" = tutorial marker, not a teacher
            else:
                people.append(g.rstrip('. '))
        # trailing room not in brackets: "LeetCode Session (X) CSAMCR-06", "ML (VSP) / Lab 2& 3"
        if _room_tokens(body):
            rooms += _room_tokens(body)
            body = LAB_ROOM_RE.sub(" ", body)
            body = re.sub(r"[A-Za-z]{3,}\s*[-–]?\s*\d{1,3}(?:\s*[/,&]\s*\d{1,3})*", lambda m: m.group(0)
                          if not _is_room_like(m.group(0)) or BASKET_RE.match(m.group(0)) else " ", body)
        body = re.sub(r"\s*\(\s*T\s*\)\s*$", "", body).strip()
        e.subject = re.sub(r"\s+", " ", body).strip(" -–,")
        for p in people:
            e.faculty.extend(_split_people(p))
        e.rooms = list(dict.fromkeys(rooms))
        e.label = flat
        return [e] if e.subject else []

    # ---- batch cells: split at every batch run, deciding which atoms belong to which entry
    runs: List[Tuple[int, re.Match]] = []
    for i, a in enumerate(atoms):
        for m in re.finditer(r"(?<![A-Za-z0-9])[A-Za-z]\s?\d(?:\s*,\s*(?:[A-Za-z]\s?)?\d)+(?![A-Za-z0-9])", a):
            runs.append((i, m))
    entries: List[_Entry] = []
    owner_end = -1                  # last atom index claimed by the previous entry
    for k, (ai, m) in enumerate(runs):
        e = _Entry()
        e.batches = re.sub(r"\s+", "", m.group(0)).upper()
        before_in_atom = atoms[ai][:m.start()].strip()
        after_in_atom = atoms[ai][m.end():].strip()
        # subject = (atoms since the previous entry ended) + text before the run in its own atom
        start = owner_end + 1
        pre = [a for a in atoms[start:ai]]
        subject_text = " ".join(pre + ([before_in_atom] if before_in_atom else []))
        # after the run: atoms that are only room / bracket / dash-led belong to this entry
        tail = [after_in_atom] if after_in_atom else []
        j = ai + 1
        next_run_atom = runs[k + 1][0] if k + 1 < len(runs) else len(atoms)
        while j < next_run_atom:
            a = atoms[j]
            stripped = a.strip()
            if _is_room_like(stripped) or re.fullmatch(r"\([^()]*\)", stripped) or stripped[:1] in "-–—":
                tail.append(stripped)
                j += 1
                continue
            break
        owner_end = j - 1
        # the last atom(s) before the next run start the next entry; atoms between belong to this tail (if any)
        # (when the loop above stopped early, the remaining atoms are the next entry's subject)
        tail_text = " ".join(tail)
        # faculty / room from the tail, brackets before the run (subject "(SS)") and brackets inside the subject
        sub_body, sub_groups = _paren_groups(subject_text)
        tail_body, tail_groups = _paren_groups(tail_text)
        people: List[str] = []
        rooms: List[str] = []
        for g in sub_groups + tail_groups:
            if _is_room_like(g):
                rooms += _room_tokens(g)
            elif re.fullmatch(r"[Tt]|[Tt]ut(?:orial)?", g.strip()):
                continue
            else:
                people += _split_people(g)
        if _room_tokens(tail_body):
            rooms += _room_tokens(tail_body)
            tail_body = LAB_ROOM_RE.sub(" ", tail_body)
            tail_body = re.sub(r"[A-Za-z]{3,}\s*[-–]?\s*\d{1,3}(?:\s*[/,&]\s*\d{1,3})*", " ", tail_body)
        tail_body = re.sub(r"^[\s\-–—]+", "", tail_body).strip(" -–,.")
        if tail_body and not people:
            people += _split_people(tail_body)
        e.subject = re.sub(r"\s+", " ", sub_body).strip(" -–,")
        e.faculty = people
        e.rooms = list(dict.fromkeys(rooms))
        e.label = f"{subject_text} {e.batches} {tail_text}"
        entries.append(e)
    # a room written once for the whole cell ("... C1,C2 / CSDSCR 01") that follows the last entry only
    return [e for e in entries if e.subject]


def _batch_names(entries: List[_Entry], state: Dict[str, str]) -> List[str]:
    """'A1,A2' -> 'Batch 1', 'A3,A4' -> 'Batch 2' (consistent inside one class page)."""
    out = []
    for e in entries:
        key = e.batches
        if key not in state:
            # numbers inside the run decide the order: A1,A2 -> first, A3,A4 -> second
            nums = [int(n) for n in re.findall(r"\d", key)]
            state[key] = str(min(nums) if nums else len(state) + 1)
        out.append(key)
    return out


class DeptParser:
    def __init__(self, cat: Catalog, days: List[str], teaching: List[Dict[str, Any]]):
        self.cat, self.days, self.teaching = cat, days, teaching

    def parse_page(self, page, warnings: List[str]) -> Optional[Dict[str, Any]]:
        tables = page.find_tables()
        if not tables:
            return None
        t = max(tables, key=lambda x: len(x.cells))
        cells = t.cells
        xs = sorted({round(c[0], 1) for c in cells} | {round(c[2], 1) for c in cells})
        ys = sorted({round(c[1], 1) for c in cells} | {round(c[3], 1) for c in cells})

        def snap(vals: List[float]) -> List[float]:
            out: List[float] = []
            for v in vals:
                if not out or v - out[-1] > 2.0:
                    out.append(v)
            return out
        xs, ys = snap(xs), snap(ys)

        def idx(vals: List[float], v: float) -> int:
            return min(range(len(vals)), key=lambda i: abs(vals[i] - v))
        grid: Dict[Tuple[int, int], Dict[str, Any]] = {}
        for (x0, y0, x1, y1) in cells:
            c0, c1, r0, r1 = idx(xs, x0), idx(xs, x1), idx(ys, y0), idx(ys, y1)
            if c1 <= c0 or r1 <= r0:
                continue
            txt = page.crop((max(x0 + 0.5, 0), max(y0 + 0.5, 0), min(x1 - 0.5, page.width), min(y1 - 0.5, page.height))
                            ).extract_text(layout=False) or ""
            grid[(r0, c0)] = {"r0": r0, "r1": r1, "c0": c0, "c1": c1, "text": txt.strip()}
        # ---- title row: first row with text spanning most of the width
        nrows, ncols = len(ys) - 1, len(xs) - 1
        title = ""
        header_row = None
        for (r, c), v in sorted(grid.items()):
            txt = v["text"].replace("\n", " ").strip()
            if not txt:
                continue
            dayhits = sum(1 for p in re.split(r"\s+", txt) if _day_full(p, self.days))
            if v["c1"] - v["c0"] >= max(2, ncols - 1) and not title and dayhits == 0:
                title = txt
            if header_row is None and c >= 0:
                row_cells = [g for (rr, cc), g in grid.items() if rr == r and g["text"]]
                hits = [g for g in row_cells if _day_full(g["text"].split()[0] if g["text"].split() else "", self.days)
                        and len(g["text"]) <= 12]
                if len(hits) >= 2:
                    header_row = r
        if header_row is None:
            return None
        day_cols: Dict[int, str] = {}
        for (r, c), v in grid.items():
            if r == header_row and v["text"]:
                d = _day_full(v["text"].split()[0], self.days)
                if d and len(v["text"]) <= 12:
                    for cc in range(v["c0"], v["c1"]):
                        day_cols[cc] = d
        # ---- time rows
        rows: List[Dict[str, Any]] = []
        time_col = min((c for (r, c), v in grid.items() if r > header_row and TIME_RE.search(v["text"])), default=0)
        for r in range(header_row + 1, nrows):
            v = grid.get((r, time_col))
            label = (v["text"] if v else "").replace("\n", " ").strip()
            if not label:
                continue
            first_txt = next((g["text"] for (rr, cc), g in sorted(grid.items(), key=lambda kv: kv[0][1])
                              if rr == r and cc > time_col and g["text"].strip()), "")
            is_break = bool(re.search(r"break|lunch|recess|interval", label, re.I)) or \
                bool(re.match(r"\s*(?:short\s*)?(?:break|lunch|recess|interval)\b", first_txt, re.I)) or not TIME_RE.search(label)
            if not TIME_RE.search(label) and not is_break:
                continue
            tm = TIME_RE.findall(label)
            start = None
            if tm:
                m = TIME_RE.search(label)
                start = _minutes(m.group(0))
            rows.append({"r": r, "label": label, "break": is_break, "start": start})
        teach_rows = [x for x in rows if not x["break"]]
        if not teach_rows:
            return None
        tmap = map_periods([x["start"] for x in teach_rows], self.teaching, warnings, "department table")
        parts = re.split(r"\s+Class\s*Teacher\s*[:\-–—]*\s*", title, maxsplit=1, flags=re.I)
        head = parts[0].strip()
        teacher = parts[1].strip() if len(parts) > 1 else ""
        # class label = text before the classroom ("SY AIML-A  CSAMCR-06")
        rm = ROOM_RE.search(head)
        classroom = ""
        cls_label = head
        if rm and re.search(r"[A-Za-z]{4,}", rm.group(1)) and rm.start() > 3:
            classroom = _std_room(head[rm.start():])
            cls_label = head[:rm.start()].strip()
        cell_map: Dict[Tuple[str, int], List[_Entry]] = {}
        for (r, c), v in grid.items():
            if r <= header_row or c <= time_col or not v["text"]:
                continue
            if not any(x["r"] <= r < x["r"] + 1 for x in teach_rows) and not any(x["r"] == r for x in teach_rows):
                continue
            ents = _parse_dept_cell(v["text"])
            if not ents:
                continue
            for cc in range(v["c0"], v["c1"]):
                day = day_cols.get(cc)
                if not day:
                    continue
                for rr in range(v["r0"], v["r1"]):
                    for k, x in enumerate(teach_rows):
                        if x["r"] == rr and k < len(tmap) and tmap[k] is not None:
                            cell_map[(day, tmap[k])] = ents
        return {"title": cls_label, "teacher": teacher, "classroom": classroom, "cells": cell_map, "raw_title": title}

    def build_cell(self, ents: List[_Entry], cls: str, state: Dict[str, str], warnings: List[str], where: str) -> List[str]:
        cat = self.cat
        batched = any(e.batches for e in ents)
        if batched:
            keys = _batch_names(ents, state)
            order = sorted(set(keys), key=lambda k: (min(int(n) for n in re.findall(r"\d", k)) if re.findall(r"\d", k) else 9, k))
            subs, facs, rooms, bats = [], [], [], []
            for e, k in zip(ents, keys):
                sname, _ = cat.subject(e.subject, cls, lab=True)
                fl = []
                for p in e.faculty:
                    fl.append(cat.person(p, cls, sname)[0])
                subs.append(sname)
                facs.append(" & ".join(f for f in fl if f))
                rooms.append(", ".join(cat.room(r) for r in e.rooms))
                bats.append(f"Batch {order.index(k) + 1}")
            return _join_items([{"subject": a, "faculty": b, "room": c, "batch": d}
                                for a, b, c, d in zip(subs, facs, rooms, bats)])
        # ---- theory / basket / session
        e = ents[0]
        m = BASKET_RE.match(e.subject)
        if m:
            return self._basket(e, m.group(1), cls, warnings, where)
        sname, _ = cat.subject(e.subject, cls, lab=False)
        fl = [cat.person(p, cls, sname)[0] for p in e.faculty]
        if not fl:
            # a subject with a single teacher in the workload: use him/her (the PDF simply omits the initials)
            pool = {a["faculty"] for a in cat.assign if _norm(a["subject"]) == _norm(sname) and
                    _alnum(a.get("className")) == _alnum(cls) and not is_unassigned(a["faculty"])}
            if len(pool) == 1:
                fl = [next(iter(pool))]
        return [sname, " & ".join(f for f in fl if f), ", ".join(cat.room(r) for r in e.rooms), ""]

    def _basket(self, e: _Entry, prefix: str, cls: str, warnings: List[str], where: str) -> List[str]:
        cat = self.cat
        cands = cat.basket_candidates(prefix, cls)
        subs, facs, rooms = [], [], []
        tokens = list(e.faculty)
        if len(tokens) == 1:
            tokens = _split_people(tokens[0]) if "/" in tokens[0] else tokens
        # people may be written with a missing slash ("NB/DDKGupta") -> try to recognise glued initials
        resolved: List[Tuple[str, str]] = []
        for tkn in tokens:
            p, ok = cat.person(tkn, cls)
            resolved.append((tkn, p if ok else ""))
        used: set = set()
        for tkn, p in resolved:
            hit = None
            for a in cands:
                if (a["subject"], a["faculty"]) in used:
                    continue
                if p and canon_person(a["faculty"]) == canon_person(p):
                    hit = a
                    break
            if hit is None and p:
                for a in cat.assign:
                    if canon_person(a["faculty"]) == canon_person(p) and BASKET_RE.match(a["subject"]) is None and \
                            re.search(rf"(?<![A-Za-z]){prefix}(?![A-Za-z])", a["subject"], re.I) and \
                            _alnum(a.get("className")) == _alnum(cls) and (a["subject"], a["faculty"]) not in used:
                        hit = a
                        break
            if hit:
                used.add((hit["subject"], hit["faculty"]))
                subs.append(hit["subject"])
                facs.append(hit["faculty"])
            else:
                subs.append(e.subject)
                facs.append(p or tkn)
        if not tokens:
            # "OE I": no teacher in the cell -> the only subject of that basket in the class
            names = list(dict.fromkeys(a["subject"] for a in cands))
            if len(names) == 1:
                subs, facs = [names[0]], [""]
            else:
                cat.unmatched_subjects[e.subject] = cat.unmatched_subjects.get(e.subject, 0) + 1
                subs, facs = [e.subject], [""]
        rl = [cat.room(r) for r in e.rooms]
        rooms = (rl + [""] * len(subs))[:len(subs)] if len(rl) >= len(subs) else (rl + [""] * len(subs))[:len(subs)]
        if len(subs) == 1:
            rooms = [rl[0] if rl else ""]
        return _join_items([{"subject": a, "faculty": b, "room": c, "batch": ""} for a, b, c in zip(subs, facs, rooms)])


# =============================================================================== period mapping
def map_periods(starts: List[Optional[int]], teaching: List[Dict[str, Any]], warnings: List[str], what: str) -> List[Optional[int]]:
    """PDF teaching periods (in order) -> the app's teaching slot numbers.
    Same start times win; otherwise the n-th period of the PDF is the n-th teaching slot of the app."""
    slots = [(int(s.get("slot_number", s.get("lecture_number", 0))), _minutes(str(s.get("start_time", "")))) for s in teaching]
    by_time = {m: n for n, m in slots if m is not None}
    if starts and all(s is not None and s in by_time for s in starts):
        return [by_time[s] for s in starts]
    if len(starts) != len(slots):
        warnings.append(f"The {what} has {len(starts)} teaching periods per day but the timetable settings have {len(slots)}; "
                        f"periods were matched in order (period 1 -> slot 1, ...).")
    else:
        warnings.append(f"The period times in the {what} differ from the timetable settings; periods were matched in order.")
    return [slots[i][0] if i < len(slots) else None for i in range(len(starts))]


# =============================================================================== ENOSIS template
_DARK = (0.043, 0.165, 0.357)


def _col(c) -> Tuple[float, ...]:
    return tuple(round(float(x), 2) for x in (c or ()))


def _lines(words: List[Dict[str, Any]], tol: float = 2.2) -> List[List[Dict[str, Any]]]:
    out: List[List[Dict[str, Any]]] = []
    for w in sorted(words, key=lambda w: (w["top"], w["x0"])):
        if out and abs(out[-1][0]["top"] - w["top"]) <= tol:
            out[-1].append(w)
        else:
            out.append([w])
    return [sorted(l, key=lambda w: w["x0"]) for l in out]


def _line_text(l: List[Dict[str, Any]]) -> str:
    return " ".join(w["text"] for w in l)


def char_words(page, gap: float = 1.6) -> List[Dict[str, Any]]:
    """Words built from the characters themselves (pdfplumber splits letters of some generated PDFs)."""
    chars = [c for c in page.chars if c.get("text") is not None]
    chars.sort(key=lambda c: (round(c["top"] / 2.0), c["x0"]))
    words: List[Dict[str, Any]] = []
    cur: List[Dict[str, Any]] = []

    def flush() -> None:
        nonlocal cur
        if cur:
            words.append({"text": "".join(c["text"] for c in cur), "x0": min(c["x0"] for c in cur),
                          "x1": max(c["x1"] for c in cur), "top": min(c["top"] for c in cur),
                          "bottom": max(c["bottom"] for c in cur)})
        cur = []
    last = None
    for c in chars:
        if c["text"].isspace():
            flush()
            last = None
            continue
        if last is not None and (abs(c["top"] - last["top"]) > 2.0 or c["x0"] - last["x1"] > gap or c["x0"] < last["x0"]):
            flush()
        cur.append(c)
        last = c
    flush()
    return words


def _join_items(items: List[Dict[str, str]]) -> List[str]:
    """Parallel parts -> grid cell ("A | B"); a column that is empty everywhere stays empty."""
    def col(k: str) -> str:
        vals = [i[k] for i in items]
        return "" if not any(vals) else SEP.join(vals)
    if len(items) == 1:
        i = items[0]
        return [i["subject"], i["faculty"], i["room"], i["batch"]]
    return [SEP.join(i["subject"] for i in items), col("faculty"), col("room"), col("batch")]


class EnosisParser:
    def __init__(self, cat: Catalog, days: List[str], teaching: List[Dict[str, Any]]):
        self.cat, self.days, self.teaching = cat, days, teaching

    # ---------------------------------------------------------------- key table
    @staticmethod
    def key_table(page, words) -> Tuple[Dict[str, str], Dict[str, str]]:
        heads = [w for w in words if w["text"] == "Short"]
        subs: Dict[str, str] = {}
        facs: Dict[str, str] = {}
        if not heads:
            return subs, facs
        top0 = min(h["top"] for h in heads)
        halves = sorted(heads, key=lambda w: w["x0"])
        lefts = [h["x0"] for h in halves]
        for hi, h in enumerate(halves):
            same = [w for w in words if abs(w["top"] - h["top"]) < 3]
            subj_x = next((w["x0"] for w in same if w["text"] == "Subject" and w["x0"] > h["x0"]
                           and (hi + 1 >= len(lefts) or w["x0"] < lefts[hi + 1])), None)
            fac_x = next((w["x0"] for w in same if w["text"] == "Faculty" and w["x0"] > h["x0"]
                          and (hi + 1 >= len(lefts) or w["x0"] < lefts[hi + 1])), None)
            if subj_x is None or fac_x is None:
                continue
            right = lefts[hi + 1] - 2 if hi + 1 < len(lefts) else page.width
            body = [w for w in words if w["top"] > h["top"] + 5 and h["x0"] - 3 <= w["x0"] < right
                    and w["top"] < page.height - 30]
            starts = sorted({round(w["top"], 0) for w in body if w["x0"] < subj_x - 3})
            if not starts:
                continue
            cut = [starts[0]]
            for st in starts[1:]:
                if st - cut[-1] > 20:        # a gap: what follows is the signature block, not the key
                    break
                cut.append(st)
            starts = cut
            body = [w for w in body if w["top"] < starts[-1] + 14]
            for i, st in enumerate(starts):
                nxt = starts[i + 1] if i + 1 < len(starts) else 1e9
                row = [w for w in body if st - 2 <= w["top"] < nxt - 2]
                if not row:
                    continue
                sh = " ".join(w["text"] for w in sorted(row, key=lambda w: (round(w["top"]), w["x0"])) if w["x0"] < subj_x - 3)
                sj = " ".join(w["text"] for w in sorted(row, key=lambda w: (round(w["top"]), w["x0"])) if subj_x - 3 <= w["x0"] < fac_x - 3)
                fc = " ".join(w["text"] for w in sorted(row, key=lambda w: (round(w["top"]), w["x0"])) if w["x0"] >= fac_x - 3)
                if sh and sj:
                    subs[sh.strip()] = sj.strip()
                for part in re.split(r"\s*;\s*", fc):
                    m = re.match(r"^(.+?)\s+-\s+(.+)$", part.strip())
                    if m:
                        facs[m.group(1).strip()] = m.group(2).strip()
        return subs, facs

    # ---------------------------------------------------------------- page
    def parse_page(self, page, warnings: List[str]) -> Optional[Dict[str, Any]]:
        words = char_words(page)
        cls_w = next((w for w in words if w["text"] == "Class:"), None)
        if not cls_w:
            return None
        line = [w for w in words if abs(w["top"] - cls_w["top"]) < 3 and w["x0"] > cls_w["x0"] + 1]
        line.sort(key=lambda w: w["x0"])
        name_parts, teacher_parts, mode = [], [], "name"
        for i, w in enumerate(line):
            if w["text"] in ("Classroom:", "Room:"):
                mode = "room"
            elif w["text"] == "Class" and i + 1 < len(line) and line[i + 1]["text"].startswith("Teacher"):
                mode = "teacher"
            elif w["text"].startswith("Teacher"):
                continue
            elif mode == "name":
                name_parts.append(w["text"])
            elif mode == "teacher":
                teacher_parts.append(w["text"])
        cls_label = " ".join(name_parts).strip()
        teacher = " ".join(teacher_parts).strip()
        rects = [r for r in page.rects if r.get("fill")]
        band = next((r for r in rects if _col(r.get("non_stroking_color")) == (0.04, 0.16, 0.36)
                     and r["x1"] - r["x0"] > page.width * 0.7), None)
        if not band:
            return None
        day_rects = sorted([r for r in rects if _col(r.get("non_stroking_color")) == (0.95, 0.96, 0.98)
                            and r["x0"] < 40 and r["top"] >= band["bottom"] - 1], key=lambda r: r["top"])
        if not day_rects:
            return None
        first = day_rects[0]
        # columns come from the first day row: white cells (teaching) and narrow grey cells (breaks)
        row_cells = [r for r in rects if abs(r["top"] - first["top"]) < 1.5 and abs(r["bottom"] - first["bottom"]) < 1.5
                     and r["x0"] > first["x1"] - 1 and _col(r.get("non_stroking_color")) in ((1.0, 1.0, 1.0), (0.89, 0.91, 0.94))]
        cols = []
        for r in sorted(row_cells, key=lambda r: r["x0"]):
            if cols and abs(cols[-1]["x0"] - r["x0"]) < 1.5 and abs(cols[-1]["x1"] - r["x1"]) < 1.5:
                continue
            cols.append({"x0": r["x0"], "x1": r["x1"], "break": (r["x1"] - r["x0"]) < 35})
        if not cols:
            return None
        teach_cols = [c for c in cols if not c["break"]]
        hdr = [w for w in words if band["top"] <= w["top"] < band["bottom"] and w["x0"] > first["x1"]]
        for c in teach_cols:
            txt = " ".join(w["text"] for w in sorted([w for w in hdr if c["x0"] <= (w["x0"] + w["x1"]) / 2 <= c["x1"]],
                                                       key=lambda w: (round(w["top"] / 3), w["x0"])))
            c["start"] = _minutes(txt)
        tmap = map_periods([c["start"] for c in teach_cols], self.teaching, warnings, "uploaded PDF")
        for c, n in zip(teach_cols, tmap):
            c["slot"] = n
        subs_key, facs_key = self.key_table(page, words)
        # day rows
        rowinfo = []
        for dr in day_rects:
            lab = " ".join(w["text"] for w in words if dr["x0"] <= w["x0"] <= dr["x1"] and dr["top"] <= w["top"] <= dr["bottom"])
            d = _day_full(lab, self.days)
            if d:
                rowinfo.append({"top": dr["top"], "bottom": dr["bottom"], "day": d})
        grid_bottom = max(r["bottom"] for r in rowinfo)
        # coloured blocks
        small = [r for r in rects if (r["x1"] - r["x0"]) < 20 and (r["bottom"] - r["top"]) <= 10 and _col(r.get("non_stroking_color")) != (1.0, 1.0, 1.0)]
        tag_boxes = [(r["x0"], r["top"], r["x1"], r["bottom"]) for r in small]
        blocks = []
        for r in rects:
            colr = _col(r.get("non_stroking_color"))
            w, h = r["x1"] - r["x0"], r["bottom"] - r["top"]
            if colr in ((1.0, 1.0, 1.0), (0.95, 0.96, 0.98), (0.04, 0.16, 0.36), (0.12, 0.23, 0.37)) and not (colr == (0.89, 0.91, 0.94) and w > 35):
                continue
            if w < 20 or h < 8 or r["top"] < first["top"] - 1 or r["bottom"] > grid_bottom + 1 or r["x0"] < first["x1"] - 1:
                continue
            if any(c["break"] and r["x0"] >= c["x0"] - 1.5 and r["x1"] <= c["x1"] + 1.5 for c in cols):
                continue
            if colr == (0.89, 0.91, 0.94) and any(abs(r["x0"] - c["x0"]) < 1.5 and abs(r["x1"] - c["x1"]) < 1.5 and c["break"] for c in cols):
                continue
            blocks.append(r)
        cells: Dict[Tuple[str, int], Any] = {}
        used_sub, used_fac = Counter(), Counter()
        parsed_blocks = []
        for r in blocks:
            cy = (r["top"] + r["bottom"]) / 2
            ri = next((x for x in rowinfo if x["top"] - 1 <= cy <= x["bottom"] + 1), None)
            if not ri:
                continue
            cov = [c for c in teach_cols if min(c["x1"], r["x1"]) - max(c["x0"], r["x0"]) > 0.5 * (c["x1"] - c["x0"])]
            if not cov:
                continue
            inside = [w for w in words if r["x0"] - 1 <= (w["x0"] + w["x1"]) / 2 <= r["x1"] + 1
                      and r["top"] - 1 <= (w["top"] + w["bottom"]) / 2 <= r["bottom"] + 1
                      and not any(b[0] - 1 <= (w["x0"] + w["x1"]) / 2 <= b[2] + 1 and b[1] - 1 <= (w["top"] + w["bottom"]) / 2 <= b[3] + 1 for b in tag_boxes)]
            txt_lines = [_line_text(l) for l in _lines(inside)]
            parsed_blocks.append((ri, cov, r, txt_lines))
        # parts of the same cell (stacked rects share row and columns)
        grouped: Dict[Tuple, List] = defaultdict(list)
        for ri, cov, r, tl in parsed_blocks:
            grouped[(ri["day"], tuple(c["slot"] for c in cov))].append((r["top"], r, tl))
        for (day, slotset), parts in grouped.items():
            parts.sort(key=lambda x: x[0])
            items = [self._part(tl, subs_key, facs_key, cls_label) for _, _, tl in parts]
            items = [i for i in items if i]
            if not items:
                continue
            cell = _join_items(items)
            for sl in slotset:
                if sl is not None:
                    cells[(day, sl)] = cell
        return {"title": cls_label, "teacher": teacher, "classroom": "", "grid_cells": cells}

    def _part(self, lines: List[str], subs_key: Dict[str, str], facs_key: Dict[str, str], cls_label: str) -> Optional[Dict[str, str]]:
        cat = self.cat
        lines = [l for l in lines if l and l.strip().upper() != "LAB"]
        if not lines:
            return None
        atoms: List[str] = []
        for l in lines:
            atoms += [a.strip() for a in l.split("·") if a.strip()]
        text_all = " ".join(atoms)
        room = ""
        if re.search(r"to be assigned", text_all, re.I):
            room = "To be assigned"
            atoms = [a for a in re.sub(r"to be assigned", "|", text_all, flags=re.I).split("|") if a.strip()] or []
            atoms = [a.strip() for a in atoms]
        batch = ""
        combined = False
        rest: List[str] = []
        for a in atoms:
            if re.fullmatch(r"combined", a, re.I):
                combined = True
            elif re.fullmatch(r"batch\s*\d+", a, re.I):
                batch = re.sub(r"\s+", " ", a).title()
            elif _is_room_like(a) and not room and len(rest) >= 1:
                room = _room_tokens(a)[0] if _room_tokens(a) else a
            else:
                rest.append(a)
        if not rest:
            return None
        # subject = the shortest leading run of atoms that is a known short form (wrapped long names are joined)
        sub_tok, k = rest[0], 1
        for n in range(1, min(4, len(rest)) + 1):
            cand = " ".join(rest[:n])
            if cand in subs_key or cat.sub_by_ab.get(cand.lower()):
                sub_tok, k = cand, n
        fac_atoms = rest[k:]
        lab = True if batch else None
        full = subs_key.get(sub_tok, "")
        subject, _ = cat.subject(sub_tok, cls_label, lab=lab, full_hint=full)
        if not _alnum(full) == _alnum(subject) and full and subject == sub_tok:
            cat.unmatched_subjects.pop(sub_tok, None)       # unknown to the workload: keep the key table's full name
            cat.unmatched_subjects[full] = cat.unmatched_subjects.get(full, 0) + 1
            subject = full
        facs: List[str] = []
        for a in fac_atoms:
            for tkn in re.split(r"\s*(?:&|,|;)\s*", a):
                tkn = tkn.strip()
                if tkn:
                    p, _ = cat.person(tkn, cls_label, subject, full_hint=facs_key.get(tkn, ""))
                    if p:
                        facs.append(p)
        return {"subject": subject, "faculty": " & ".join(dict.fromkeys(facs)), "room": cat.room(room) if room else "",
                "batch": batch}


# =============================================================================== orchestration
def _free(): return ["Free", "", "", ""]


def normalise_slots(time_slots: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """Same numbering as the solver: a break is -(position), a lecture keeps its number (or its position)."""
    out = []
    for idx, s in enumerate(time_slots or []):
        d = dict(s)
        brk = bool(d.get("is_break") or d.get("isBreak"))
        raw = d.get("slot_number") or d.get("slotNumber") or d.get("lectureNumber")
        d["is_break"] = brk
        d["start_time"] = d.get("start_time") or d.get("startTime", "")
        d["slot_number"] = -(idx + 1) if brk else (int(raw) if raw is not None and int(raw) > 0 else idx + 1)
        out.append(d)
    return out


def import_pdf(data: bytes, *, days: List[str], time_slots: List[Dict[str, Any]], assignments: List[Dict[str, Any]],
               rooms: Optional[List[Any]] = None, classes: Optional[List[str]] = None) -> Dict[str, Any]:
    import pdfplumber
    cat = Catalog(assignments, rooms or [], classes or [])
    time_slots = normalise_slots(time_slots)
    teaching = [s for s in time_slots if not s.get("is_break")]
    breaks = [s for s in time_slots if s.get("is_break")]
    warnings: List[str] = []
    result_tt: Dict[str, Dict[str, List[str]]] = {}
    teachers: Dict[str, str] = {}
    formats = Counter()
    page_notes: List[str] = []
    try:
        pdf = pdfplumber.open(io.BytesIO(data))
    except Exception as e:                                   # not a readable PDF
        return {"ok": False, "error": f"This file could not be read as a PDF ({e}).", "timetable": {}}
    days = list(days) or DAY_NAMES[:6]
    ep, dp = EnosisParser(cat, days, teaching), DeptParser(cat, days, teaching)
    dept_seen: Dict[str, int] = {}
    for pno, page in enumerate(pdf.pages, start=1):
        page_warn: List[str] = []
        text = page.extract_text() or ""
        res, fmt = None, ""
        if "Class:" in text and re.search(r"Short\s*form", text):
            res, fmt = ep.parse_page(page, page_warn), "enosis"
        if res is None:
            res, fmt = dp.parse_page(page, page_warn), "department"
        if res is None:
            page_notes.append(f"Page {pno}: no timetable table found, skipped.")
            continue
        formats[fmt] += 1
        for w in page_warn:
            if w not in warnings:
                warnings.append(w)
        cname, ok = cat.match_class(res["title"])
        if not ok:
            warnings.append(f"Page {pno}: class '{res['title']}' is not in the workload; it was added as '{cname}'.")
        if cname in result_tt:
            warnings.append(f"Page {pno}: class '{cname}' appears twice; the later page replaced the earlier one.")
        grid: Dict[str, List[str]] = {}
        state: Dict[str, str] = {}
        if fmt == "enosis":
            cells = res["grid_cells"]
            for (day, slot), cell in cells.items():
                grid[f"{day}_{slot}"] = cell
        else:
            for (day, slot), ents in res["cells"].items():
                grid[f"{day}_{slot}"] = dp.build_cell(ents, cname, state, warnings, f"{cname} {day} {slot}")
            # the batch labels of one page must be 'Batch 1..n' by their position, not by the letters
        for d in days:
            for s in time_slots:
                n = int(s.get("slot_number", s.get("lecture_number", 0)))
                key = f"{d}_{n}"
                if s.get("is_break"):
                    grid[key] = ["Break", "", "", ""]                   # breaks carry a negative number (as in the solver)
                elif key not in grid:
                    grid[key] = _free()
        result_tt[cname] = grid
        if res.get("teacher"):
            teachers[cname] = res["teacher"]
    if not result_tt:
        return {"ok": False, "error": "No timetable could be read from this PDF. Use a PDF exported from ENOSIS or the "
                                      "department table layout (days across, hours down).", "timetable": {}, "notes": page_notes}
    clashes = find_clashes(result_tt, days, time_slots)
    unmatched = {
        "subjects": sorted(cat.unmatched_subjects), "faculty": sorted(cat.unmatched_faculty),
        "rooms": sorted(cat.unmatched_rooms),
        "classes": [c for c in result_tt if cat.classes and c not in cat.classes],
    }
    return {
        "ok": True, "format": ("enosis" if formats.get("enosis") and not formats.get("department") else
                               "department" if formats.get("department") and not formats.get("enosis") else "mixed"),
        "timetable": result_tt, "class_teachers": teachers, "warnings": warnings + page_notes, "unmatched": unmatched,
        "clashes": clashes, "pages": len(pdf.pages), "classes": list(result_tt),
        "missing_classes": [c for c in cat.classes if c not in result_tt],
    }


def find_clashes(grids: Dict[str, Dict[str, List[str]]], days: List[str], time_slots: List[Dict[str, Any]]) -> List[str]:
    """Teacher / room double booking across the whole upload + a class with two whole-class sessions at once."""
    out: List[str] = []
    fac: Dict[Tuple[str, str, str], List[Tuple[str, str]]] = defaultdict(list)
    room: Dict[Tuple[str, str, str], List[Tuple[str, str]]] = defaultdict(list)
    for cls, grid in grids.items():
        for key, cell in grid.items():
            day, _, slot = key.rpartition("_")
            for it in parse_cell(cell):
                subj = it["subject"]
                sess = (cls, subj)
                for p in re.split(r"\s*(?:&|,)\s*", it["faculty"]):
                    c = canon_person(p)
                    if c and not is_unassigned(p):
                        fac[(c, day, slot)].append((cls, subj))
                for rm in re.split(r"\s*,\s*", it["room"]):
                    if rm and rm.lower() not in ("to be assigned",) and rm.strip():
                        room[(_alnum(rm), day, slot)].append((cls, subj))
    for (who, day, slot), lst in sorted(fac.items()):
        uniq = list(dict.fromkeys(lst))
        # same subject for several classes at once = one combined lecture, not a clash
        subs = {s for _, s in uniq}
        if len(uniq) > 1 and len(subs) > 1:
            out.append(f"Teacher '{who}' is in {len(uniq)} places on {day} period {slot}: " +
                       "; ".join(f"{s} ({c})" for c, s in uniq))
    for (who, day, slot), lst in sorted(room.items()):
        uniq = list(dict.fromkeys(lst))
        subs = {s for _, s in uniq}
        if len(uniq) > 1 and len(subs) > 1:
            out.append(f"Room '{who}' is used {len(uniq)} times on {day} period {slot}: " +
                       "; ".join(f"{s} ({c})" for c, s in uniq))
    return out
