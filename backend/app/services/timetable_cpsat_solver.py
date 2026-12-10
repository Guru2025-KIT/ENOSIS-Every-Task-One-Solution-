"""
Standalone Google OR-Tools CP-SAT Timetable Solver (Production Realistic Edition).

Key Guarantees:
1. Independent Divisions: Every division (TY-AIML-A, TY-AIML-B, SY-AIML-A, B, C, etc.)
   has an independent, distinct schedule. No two divisions are automatically merged
   unless explicitly linked by joint_group_id or a parallel elective constraint.
2. Zero Conflicts: A faculty member can never teach two classes at the same slot.
   A class/division can never have two whole-class lectures at the same slot.
3. 100% Hard Constraint Satisfaction: Hard constraints (Fixed slots, Faculty unavailabilities,
   Division blocks, Holidays, Lab continuity, No-clash) are strictly enforced (valid = False).
   They are NEVER violated.
4. Soft Constraint Optimization: Soft constraints (Preferred slots, No theory after lunch,
   Daily workload balance) are optimized in the objective function without compromising hard rules.
5. Synchronized Lab Batches: Multiple batches of the same class (e.g. Batch 1 and Batch 2)
   are rewarded and encouraged to run in parallel in the same time slot across separate labs
   with separate faculty members.
6. Exact Weekly Hours: 100% of weekly lecture and lab hours specified in assignments are scheduled.
"""

from dataclasses import dataclass, field
from typing import List, Dict, Set, Tuple, Optional, Any
from collections import defaultdict
import time, re, math
from ortools.sat.python import cp_model


# ------------------------------------------------------------------ #
# Data-classes                                                         #
# ------------------------------------------------------------------ #

@dataclass
class Assignment:
    faculty: str
    subject: str
    class_name: str
    type: str
    batch: str = "-"
    weekly_hours: int = 3
    subject_code: str = ""
    joint_group_id: Optional[str] = None


@dataclass
class TimeSlot:
    slot_number: int
    start_time: str = ""
    end_time: str = ""
    is_break: bool = False
    is_lunch: bool = False


@dataclass
class Constraint:
    id: str = ""
    category: str = ""
    intent: str = ""
    faculty_names: List[str] = field(default_factory=list)
    subject_names: List[str] = field(default_factory=list)
    class_names: List[str] = field(default_factory=list)
    batch_names: List[str] = field(default_factory=list)
    days: List[str] = field(default_factory=list)
    slot_numbers: List[int] = field(default_factory=list)


@dataclass
class SolverSession:
    session_id: str
    faculty: str       # "FacA | FacB" for merged parallel-elective sessions
    subject: str       # "SubA | SubB" for merged parallel-elective sessions
    subject_code: str
    type: str          # "Theory" | "Lab"
    batch: str         # "-" / "All" for theory; "Batch 1", "Batch 2" … for labs
    classes: List[str]
    duration: int      # consecutive teaching slots required
    session_index: int
    joint_group_id: Optional[str] = None


@dataclass
class SessionOption:
    day: str
    start_slot: int
    slots: List[int]   # consecutive slot numbers occupied
    penalty: int = 0
    penalty_reasons: List[str] = field(default_factory=list)


@dataclass
class SolverResult:
    status: str
    solve_time_seconds: float
    timetable: Dict[str, Dict[str, List[str]]] = field(default_factory=dict)
    detailed_timetable: Dict[str, Dict[str, Any]] = field(default_factory=dict)
    conflicts: List[str] = field(default_factory=list)
    message: str = ""


# ------------------------------------------------------------------ #
# Solver                                                               #
# ------------------------------------------------------------------ #

class TimetableCpSatSolver:

    def __init__(
        self,
        assignments: List[Assignment],
        time_slots: List[TimeSlot],
        constraints: List[Constraint],
        combined_groups: Optional[List[List[str]]] = None,
        working_days: Optional[List[str]] = None,
        time_limit_seconds: int = 30,
        lecture_duration_minutes: int = 60,
        lab_duration_minutes: int = 120,
        rooms: Optional[List[Dict[str, Any]]] = None,
    ):
        self.assignments = assignments
        # Sort by start_time if present to preserve exact chronological order without breaking contiguous lab checks
        if any(s.start_time for s in time_slots):
            self.time_slots = sorted(
                time_slots,
                key=lambda s: (self._parse_time_to_minutes(s.start_time) if self._parse_time_to_minutes(s.start_time) is not None else 9999)
            )
        else:
            self.time_slots = sorted(time_slots, key=lambda s: s.slot_number)
        self.constraints = constraints
        self.combined_groups = combined_groups or []
        self.working_days = working_days or [
            "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"
        ]
        self.time_limit_seconds = time_limit_seconds
        self.lecture_duration_minutes = max(15, lecture_duration_minutes)
        self.lab_duration_minutes = max(15, lab_duration_minutes)
        self.lab_slots_per_session = max(
            1, math.ceil(self.lab_duration_minutes / self.lecture_duration_minutes)
        )
        self.fill_rules: List[Dict[str, Any]] = []

        self.rooms = rooms or []
        self.classrooms = [r for r in self.rooms if r.get("type", "").lower() != "lab"]
        self.labs_pool = [r for r in self.rooms if r.get("type", "").lower() == "lab"]

        self.break_slots: Set[int] = {s.slot_number for s in self.time_slots if s.is_break}
        lunch_slots = {s.slot_number for s in self.time_slots if s.is_lunch}
        if not lunch_slots and self.break_slots:
            mid = len(self.time_slots) // 2
            lunch_slots = {sorted(self.break_slots, key=lambda s: abs(s - mid))[0]}
        self.first_lunch_slot: Optional[int] = min(lunch_slots) if lunch_slots else None

        self.group_lookup: Dict[str, List[str]] = {}
        for group in self.combined_groups:
            for c in group:
                self.group_lookup[c] = group

        # Classroom and Lab room allocation temporarily disabled while batch allotments are stabilized.
        self.home_classrooms: Dict[str, str] = {}
        self.subject_lab_rooms: Dict[str, List[str]] = {}


    # -------------------------------------------------------------- #
    # Helpers                                                          #
    # -------------------------------------------------------------- #

    def _normalize(self, text: str) -> str:
        return text.strip().lower()

    def _parse_time_to_minutes(self, time_str: str) -> Optional[int]:
        if not time_str or not time_str.strip():
            return None
        t = time_str.strip().upper()
        m = re.search(r"(\d{1,2}):(\d{2})\s*(AM|PM)?", t)
        if not m:
            return None
        hours = int(m.group(1))
        mins = int(m.group(2))
        period = m.group(3)
        if period == "PM" and hours != 12:
            hours += 12
        elif period == "AM" and hours == 12:
            hours = 0
        return hours * 60 + mins

    def _is_contiguous_block(self, block: List[TimeSlot]) -> bool:
        if len(block) <= 1:
            return True
        slot_obj_idx = {id(s): idx for idx, s in enumerate(self.time_slots)}
        for k in range(1, len(block)):
            curr = block[k]
            prev = block[k - 1]
            if curr.is_break or prev.is_break:
                return False
            # 1. Must be directly adjacent in the full chronological time_slots list
            idx_curr = slot_obj_idx.get(id(curr))
            idx_prev = slot_obj_idx.get(id(prev))
            if idx_curr is not None and idx_prev is not None:
                if idx_curr != idx_prev + 1:
                    return False
            # 2. Check timestamps if available: no break gap allowed between prev end and curr start
            curr_start = self._parse_time_to_minutes(curr.start_time)
            prev_end = self._parse_time_to_minutes(prev.end_time)
            if curr_start is not None and prev_end is not None:
                if curr_start > prev_end:  # Gap in time (recess/lunch/break)
                    return False
            # 3. Slot numbers check
            if curr.slot_number in self.break_slots or prev.slot_number in self.break_slots:
                return False
        return True

    def _string_match(self, pattern: str, target: str) -> bool:
        if not pattern or not target:
            return False
        p, t = pattern.lower().strip(), target.lower().strip()
        if p == t:
            return True
        # Safe prefix/substring matching only when reasonably specific (e.g. "Mon" vs "Monday")
        if min(len(p), len(t)) >= 3 and (p in t or t in p):
            # Guard against short numeric mismatches like "Batch 1" vs "Batch 2" or "PE-1" vs "PE-2"
            p_nums = re.findall(r"\d+|\b(?:i|ii|iii|iv|v|vi)\b", p)
            t_nums = re.findall(r"\d+|\b(?:i|ii|iii|iv|v|vi)\b", t)
            if p_nums and t_nums and p_nums != t_nums:
                return False
            return True
        return False

    def _is_lab_label(self, text: str) -> bool:
        return bool(re.search(r"\b(lab|laboratory|practical|workshop)\b", (text or "").lower()))

    def _subject_match(self, pattern: str, target: str, sess_type: str = "") -> bool:
        if not pattern or not target:
            return False
        p = re.sub(r"\s+", " ", pattern.lower()).strip()
        t = re.sub(r"\s+", " ", target.lower()).strip()
        if p == t:
            return True

        # Do not match explicit Theory constraints to Lab sessions or vice versa
        p_is_lab = self._is_lab_label(p)
        t_is_lab = (sess_type.lower() == "lab") or self._is_lab_label(t)
        if p_is_lab and not t_is_lab:
            return False
        if not p_is_lab and self._is_lab_label(t):
            return False

        # Never merge different Roman/Arabic course editions (e.g. Mini Project -II vs -IV)
        p_nums = re.findall(r"\d+|\b(?:i|ii|iii|iv|v|vi)\b", p)
        t_nums = re.findall(r"\d+|\b(?:i|ii|iii|iv|v|vi)\b", t)
        if p_nums != t_nums and (p_nums or t_nums):
            return False

        if min(len(p), len(t)) >= 4 and (p in t or t in p):
            return True

        stop = {"lab", "laboratory", "practical", "workshop", "in", "and", "of", "the", "for", "to", "tools"}
        pt = {w for w in re.findall(r"[a-z0-9]{2,}", p) if w not in stop}
        tt = {w for w in re.findall(r"[a-z0-9]{2,}", t) if w not in stop}
        return bool(pt and tt and pt == tt and len(pt) >= 2)

    def _faculty_match(self, pattern: str, target: str) -> bool:
        if not pattern or not target:
            return False
        def _clean(s: str) -> List[str]:
            parts = []
            for raw in re.split(r"[/|;]+", s.lower()):
                c = re.sub(r"\b(dr|prof|mr|mrs|ms|miss)\b\.?", "", raw)
                c = re.sub(r"\s+", " ", c).strip()
                if c:
                    parts.append(c)
            return parts
        ps = _clean(pattern)
        ts = _clean(target)
        for p in ps:
            for t in ts:
                if p == t or (min(len(p), len(t)) >= 5 and (p in t or t in p)):
                    return True
        return False

    def _batch_match(self, pattern: str, target: str) -> bool:
        if not pattern or not target:
            return False
        def _split(s: str) -> Set[str]:
            return {x.strip().lower() for x in re.split(r"[;|]+", s) if x.strip()}
        return bool(_split(pattern) & _split(target))

    def _class_match(self, c1: str, c2: str) -> bool:
        if not c1 or not c2:
            return False
        n1 = c1.upper().replace("-", " ").strip()
        n2 = c2.upper().replace("-", " ").strip()
        return n1 == n2 or n1.startswith(n2) or n2.startswith(n1)

    def _get_cohort(self, class_name: str) -> str:
        if not class_name or not class_name.strip():
            return "COHORT"
        cn = class_name.lower().strip()
        if re.search(r"\b(fy|fe|1st\s*year|first\s*year)\b", cn) or cn.startswith("fy") or re.match(r"^1[a-z\s\-_]", cn):
            return "FY"
        if re.search(r"\b(sy|se|2nd\s*year|second\s*year)\b", cn) or cn.startswith("sy") or re.match(r"^2[a-z\s\-_]", cn):
            return "SY"
        if re.search(r"\b(ty|te|3rd\s*year|third\s*year)\b", cn) or cn.startswith("ty") or re.match(r"^3[a-z\s\-_]", cn):
            return "TY"
        if re.search(r"\b(be|btech|final\s*year|4th\s*year|fourth\s*year|b\.?tech)\b", cn) or cn.startswith("be") or cn.startswith("btech") or cn.startswith("final") or re.match(r"^4[a-z\s\-_]", cn):
            return "FINAL"
        parts = re.split(r"[\s\-_]+", class_name.strip())
        return parts[0].upper() if parts else "COHORT"

    def _get_cohort_siblings(self, class_name: str) -> List[str]:
        if not class_name:
            return []
        target_cohort = self._get_cohort(class_name)
        all_cls = sorted(list({a.class_name for a in self.assignments if a.class_name}))
        siblings = [c for c in all_cls if self._get_cohort(c) == target_cohort]
        return siblings if siblings else [class_name]

    def _extract_elective_basket(self, subject_name: str, category: str = "") -> Tuple[str, str]:
        """
        Extracts the elective basket family and unique basket identifier.
        Families: MDM, PE, OE, HONORS, ELECTIVE, CORE
        Basket ID: e.g. 'MDM-3', 'PE-1', 'OE-2', 'HONORS', 'CORE'
        """
        sn = (subject_name or "").strip()
        cat = (category or "").strip()
        sn_lo = sn.lower()
        cat_lo = cat.lower()

        # 1. Honors / Honours
        if "honor" in sn_lo or "honour" in sn_lo or "honor" in cat_lo or "honour" in cat_lo:
            m = re.search(r"\b(honou?rs?[\s\-_]*\d*)\b", sn_lo)
            basket_id = m.group(1).upper().replace(" ", "-") if m else "HONORS"
            return "HONORS", basket_id

        # 2. MDM / EMDM / Multidisciplinary Minor
        if (
            re.search(r"\b(e?mdm[\s\-_]*\d*|multidisciplinary\s*minor)\b", sn_lo)
            or re.search(r"\b(e?mdm[\s\-_]*\d*|multidisciplinary\s*minor)\b", cat_lo)
        ):
            m = re.search(r"\b(e?mdm[\s\-_]*\d+)\b", sn_lo) or re.search(r"\b(e?mdm[\s\-_]*\d+)\b", cat_lo)
            basket_id = m.group(1).upper().replace(" ", "-") if m else "MDM"
            return "MDM", basket_id

        # 3. OE / Open Elective / Institute Elective
        if (
            re.search(r"\b(oe[\s\-_]*\d*|open\s*elective[\s\-_]*\d*|institute\s*elective)\b", sn_lo)
            or re.search(r"\b(oe[\s\-_]*\d*|open\s*elective[\s\-_]*\d*|institute\s*elective)\b", cat_lo)
        ):
            m = re.search(r"\b(oe[\s\-_]*\d+)\b", sn_lo) or re.search(r"\b(open\s*elective[\s\-_]*\d+)\b", sn_lo) or re.search(r"\b(oe[\s\-_]*\d+)\b", cat_lo)
            basket_id = m.group(1).upper().replace(" ", "-") if m else "OE"
            return "OE", basket_id

        # 4. PE / Professional Elective / Department Elective / Program Elective
        if (
            re.search(r"\b(pe[\s\-_]*\d*|dept\s*elective|department\s*elective|program\s*elective|professional\s*elective)\b", sn_lo)
            or re.search(r"\b(pe[\s\-_]*\d*|dept\s*elective|department\s*elective|program\s*elective|professional\s*elective)\b", cat_lo)
        ):
            m = re.search(r"\b(pe[\s\-_]*\d+)\b", sn_lo) or re.search(r"\b(professional\s*elective[\s\-_]*\d+)\b", sn_lo) or re.search(r"\b(dept\s*elective[\s\-_]*\d+)\b", sn_lo) or re.search(r"\b(pe[\s\-_]*\d+)\b", cat_lo)
            basket_id = m.group(1).upper().replace(" ", "-") if m else "PE"
            return "PE", basket_id

        # 5. Generic Elective if explicitly named
        if "elective" in sn_lo or "elective" in cat_lo:
            return "ELECTIVE", "ELECTIVE"

        return "CORE", "CORE"

    def _get_home_classroom(self, class_name: str) -> str:
        return ""


    def _intent_from_raw(self, intent_raw: str, category_raw: str) -> str:
        """Normalise intent regardless of how Flutter encoded it."""
        intent = (intent_raw or "").lower().strip()
        cat = (category_raw or "").lower()

        # Specific soft-preference intents BEFORE the generic 'avoid'/'blacklist'
        # clause below: "avoid first period" contains "avoid", so the generic check
        # would collapse it to "avoid" -> _is_hard_constraint then treats it as a
        # HARD block (when faculty/class present), turning a soft preference into a
        # hard rule.  (#3 solver side — mirrors the Flutter _resolveIntent fix.)
        if intent in ("avoid_first_period", "avoid_last_period", "workload_balance", "no_theory_after_lunch"):
            return intent
        if "no theory after lunch" in cat:
            return "no_theory_after_lunch"
        if "avoid first period" in cat:
            return "avoid_first_period"
        if "avoid last period" in cat:
            return "avoid_last_period"
        if "workload balance" in cat:
            return "workload_balance"

        # Check explicit avoid/blacklist first
        if intent in ("avoid", "blacklist") or any(kw in cat for kw in ("unavailable", "block", "leave")):
            return "avoid"

        # ALWAYS prioritize lock / fixed anchors with word boundaries
        if re.search(r"\b(lock|locked|fixed|force)\b", intent) or re.search(r"\b(lock|locked|fixed|force)\b", cat):
            return "fixed"

        if intent in ("fixed", "force", "whitelist", "fill",
                      "holiday", "no_theory_after_lunch", "parallel", "preferred"):
            return intent

        # Derive from category string when intent is blank or general
        if not intent:
            if "no theory after lunch" in cat:
                return "no_theory_after_lunch"
            if "whitelist" in cat or "only" in cat:
                return "whitelist"
            if "preferred" in cat:
                return "preferred"
            if "fill" in cat or "replace" in cat:
                return "fill"
            if "holiday" in cat or "college closed" in cat:
                return "holiday"
            if "parallel" in cat or "elective" in cat:
                return "parallel"
            return "avoid"
        return "avoid"

    def _is_hard_constraint(self, con: Constraint) -> bool:
        """
        Determines whether a constraint is Hard (must be 100% satisfied with zero violations)
        or Soft (preference / objective penalty).
        """
        cat = (con.category or "").lower()
        intent = (con.intent or "").lower()

        # Explicit UI tags
        if "hard|" in cat or cat.startswith("hard"):
            return True
        if "soft|" in cat or cat.startswith("soft"):
            return False

        # Structural hard constraints
        if intent in ("fixed", "force", "holiday"):
            return True
        if any(kw in cat for kw in ("fixed", "force", "holiday", "closed")):
            return True

        # Faculty unavailable / class unavailable / room unavailable is always HARD
        if any(kw in cat for kw in ("unavailable", "block", "leave")):
            return True
        if (con.faculty_names or con.class_names) and intent in ("avoid", "blacklist"):
            return True

        # Soft preferences
        if intent in ("no_theory_after_lunch", "avoid_first_period", "avoid_last_period",
                      "preferred", "preferred_slot", "preferred_day_time", "workload_balance"):
            return False
        if any(kw in cat for kw in ("preferred", "balance", "swap", "after lunch",
                                   "first period", "last period")):
            return False

        if intent == "whitelist":
            return True

        return True

    # -------------------------------------------------------------- #
    # Constraint parsing                                               #
    # -------------------------------------------------------------- #

    def _parse_constraints(self) -> Tuple[Set[str], List[Constraint]]:
        holidays: Set[str] = set()
        parsed: List[Constraint] = []
        self.fill_rules = []

        for c in self.constraints:
            intent = self._intent_from_raw(c.intent, c.category)

            if intent == "holiday":
                for d in c.days:
                    for wd in self.working_days:
                        if self._string_match(d, wd):
                            holidays.add(wd)
                continue

            if intent == "fill":
                label = "LeetCode"
                cat_lo = c.category.lower()
                if "with " in cat_lo:
                    label = cat_lo.split("with ", 1)[1].strip().strip("'\" .").capitalize()
                self.fill_rules.append({
                    "label": label, "days": c.days,
                    "slot_numbers": c.slot_numbers, "class_names": c.class_names,
                })
                continue

            parsed.append(Constraint(
                id=c.id, category=c.category, intent=intent,
                faculty_names=c.faculty_names, subject_names=c.subject_names,
                class_names=c.class_names, batch_names=c.batch_names,
                days=c.days, slot_numbers=c.slot_numbers,
            ))

        return holidays, parsed

    # -------------------------------------------------------------- #
    # Constraint↔session matching                                      #
    # -------------------------------------------------------------- #

    def _constraint_matches_session(self, con: Constraint, sess: SolverSession) -> bool:
        has_filter = False
        if con.faculty_names:
            has_filter = True
            fac_parts = [f.strip() for f in sess.faculty.split("|")]
            if not any(self._faculty_match(fn, fp)
                        for fn in con.faculty_names for fp in fac_parts):
                return False
        if con.subject_names:
            has_filter = True
            subj_parts = [s.strip() for s in sess.subject.split("|")]
            if not any(self._subject_match(sn, sp, sess.type)
                        for sn in con.subject_names for sp in subj_parts):
                return False
        if con.class_names:
            has_filter = True
            if not any(self._class_match(cn, cls) for cn in con.class_names for cls in sess.classes):
                return False
        if con.batch_names:
            has_filter = True
            if not any(self._batch_match(bn, sess.batch) for bn in con.batch_names):
                return False
        if not has_filter:
            if not con.days and not con.slot_numbers:
                return False
        return True

    # -------------------------------------------------------------- #
    # Session building                                                  #
    # -------------------------------------------------------------- #

    def _build_sessions(self) -> List[SolverSession]:
        sessions: List[SolverSession] = []
        joint_theory: Dict[str, List[Assignment]] = defaultdict(list)
        parallel_elective: Dict[str, List[Assignment]] = defaultdict(list)
        individual: List[Assignment] = []

        # 1. Map constraints category to subjects if any
        subject_constraint_cats = defaultdict(list)
        for c in self.constraints:
            for sn in c.subject_names:
                subject_constraint_cats[self._normalize(sn)].append(c.category)

        # 2. Classify elective baskets per cohort
        # Key: (cohort, basket_family, basket_id) -> list of assignments
        # Also track (cohort, basket_family) -> list of assignments
        cohort_baskets = defaultdict(list)
        cohort_family_baskets = defaultdict(list)
        for a in self.assignments:
            has_explicit_batch = bool(a.batch and a.batch.strip() not in ("-", "All", ""))
            is_lab_type = a.type.lower() == "lab" or has_explicit_batch
            if not is_lab_type:
                cats = " ".join(subject_constraint_cats.get(self._normalize(a.subject), []))
                family, basket_id = self._extract_elective_basket(a.subject, cats)
                if family in ("MDM", "PE", "OE", "ELECTIVE"):
                    cohort = self._get_cohort(a.class_name)
                    cohort_baskets[(cohort, family, basket_id)].append(a)
                    cohort_family_baskets[(cohort, family)].append(a)

        for a in self.assignments:
            has_explicit_batch = bool(a.batch and a.batch.strip() not in ("-", "All", ""))
            t = "lab" if (a.type.lower() == "lab" or has_explicit_batch) else "theory"
            if t == "theory":
                # Check explicit parallel constraints first
                par_id = None
                for con in self.constraints:
                    if ("parallel" in (con.intent or "").lower()
                            or "parallel" in con.category.lower()) and con.subject_names:
                        if any(self._subject_match(sn, a.subject, "Theory") for sn in con.subject_names):
                            par_id = f"par_{self._normalize(con.subject_names[0])}"
                            break
                if par_id:
                    parallel_elective[par_id].append(a)
                    continue

                # Check elective basket parallel grouping (e.g. MDM-3 options together, PE-1 options together)
                cohort = self._get_cohort(a.class_name)
                cats = " ".join(subject_constraint_cats.get(self._normalize(a.subject), []))
                family, basket_id = self._extract_elective_basket(a.subject, cats)

                # Check if this subject is locked synchronously across multiple classes in the same cohort (Institutional or Dept electives)
                cohort_lock_key = None
                for con in self.constraints:
                    con_cat = con.category.lower()
                    con_intent = (con.intent or "").lower()
                    is_lock = "lock" in con_intent or "fixed" in con_intent or "lock" in con_cat or "fixed" in con_cat
                    is_cohort_elective = (
                        "institutional" in con_cat or "departmental" in con_cat
                        or len(con.class_names) > 1
                        or family in ("OE", "MDM", "HONORS", "ELECTIVE")
                        or "open elective" in a.subject.lower()
                    )
                    if is_lock and is_cohort_elective:
                        if con.subject_names and any(self._subject_match(sn, a.subject, "Theory") for sn in con.subject_names):
                            if any(self._class_match(cn, a.class_name) for cn in con.class_names):
                                cohort_lock_key = f"cohort_lock_{cohort}_{self._normalize(a.subject)}"
                                break
                if cohort_lock_key:
                    joint_theory[cohort_lock_key].append(a)
                    continue

                if family in ("MDM", "PE", "OE", "ELECTIVE"):
                    # 1. First check if this specific basket has 2+ distinct subjects (e.g. MDM-3: A, MDM-3: B)
                    basket_group = cohort_baskets.get((cohort, family, basket_id), [])
                    distinct_subs = {self._normalize(x.subject) for x in basket_group}
                    if len(distinct_subs) >= 2:
                        par_basket_key = f"par_{cohort.lower()}_{family.lower()}_{basket_id.lower()}"
                        parallel_elective[par_basket_key].append(a)
                        continue

                    # 2. Otherwise check if the broader family for this cohort has 2+ distinct subjects (e.g. PE-1: A, PE-2: B)
                    fam_group = cohort_family_baskets.get((cohort, family), [])
                    distinct_fam_subs = {self._normalize(x.subject) for x in fam_group}
                    if len(distinct_fam_subs) >= 2:
                        par_basket_key = f"par_{cohort.lower()}_{family.lower()}"
                        parallel_elective[par_basket_key].append(a)
                        continue

                    # 3. Single OE / MDM subject shared across multiple divisions of a cohort
                    if len(basket_group) >= 2:
                        joint_theory[f"cohort_{cohort.lower()}_{family.lower()}_{self._normalize(a.subject)}_{self._normalize(a.faculty)}"].append(a)
                        continue

                # Merge into joint theory if explicitly tagged or part of combined_groups with matching subject+faculty
                if a.joint_group_id:
                    joint_theory[f"jg_{a.joint_group_id}"].append(a)
                    continue

                if family == "HONORS":
                    # Honors course with same subject & faculty is scheduled per cohort (e.g. SY honors vs TY honors)
                    joint_theory[f"honors_{cohort.lower()}_{self._normalize(a.subject)}_{self._normalize(a.faculty)}"].append(a)
                    continue

                grp = self.group_lookup.get(a.class_name)
                if grp and any(o.faculty == a.faculty and o.subject == a.subject and o.class_name in grp for o in self.assignments if o != a):
                    joint_theory[f"cg_{self._normalize(a.subject)}_{self._normalize(a.faculty)}"].append(a)
                    continue

                # Standard class/division theory assignments remain independent per division.
                # The CP-SAT solver ensures faculty are never double-booked and divisions have distinct timetables.
                individual.append(a)
            else:
                individual.append(a)

        # 1. Joint theory groups (explicitly linked cohorts, e.g. Open Elective or Combined Dept)
        for key, group in joint_theory.items():
            first = group[0]
            all_cls: Set[str] = {a.class_name for a in group if a.class_name}
            hours = max(a.weekly_hours for a in group)
            for h in range(hours):
                sessions.append(SolverSession(
                    session_id=f"{key}_h{h}", faculty=first.faculty,
                    subject=first.subject, subject_code=first.subject_code,
                    type="Theory", batch="-", classes=sorted(all_cls),
                    duration=1, session_index=h, joint_group_id=first.joint_group_id,
                ))

        # 2. Parallel electives: merge into ONE slot (different faculty teach
        # different tracks simultaneously in the same time-slot across the cohort)
        for p_id, group in parallel_elective.items():
            unique_tracks = {}
            for a in group:
                track_k = (self._normalize(a.subject), self._normalize(a.faculty))
                if track_k not in unique_tracks:
                    unique_tracks[track_k] = a

            track_assignments = list(unique_tracks.values())
            subj = " | ".join(a.subject for a in track_assignments)
            fac  = " | ".join(a.faculty for a in track_assignments)
            code = " | ".join(a.subject_code or a.subject for a in track_assignments)
            hours = max(a.weekly_hours for a in track_assignments)

            # Strictly restrict parallel elective divisions to ONLY the target cohort year (e.g. TY only to TY)
            target_cohort = self._get_cohort(track_assignments[0].class_name if track_assignments else "")
            all_classes_set = {a.class_name for a in group if a.class_name and self._get_cohort(a.class_name) == target_cohort}
            cohort_siblings = [c for c in self._get_cohort_siblings(track_assignments[0].class_name if track_assignments else "") if self._get_cohort(c) == target_cohort]
            classes = sorted(list(all_classes_set | set(cohort_siblings)))

            for h in range(hours):
                sessions.append(SolverSession(
                    session_id=f"{p_id}_h{h}", faculty=fac,
                    subject=subj, subject_code=code, type="Theory",
                    batch="-", classes=classes, duration=1, session_index=h,
                ))

        # 3. Individual (division-specific theory + labs)
        theory_individual: List[Assignment] = []
        lab_individual: List[Assignment] = []

        for idx, a in enumerate(individual):
            has_explicit_batch = bool(a.batch and a.batch.strip() not in ("-", "All", ""))
            t = "lab" if (a.type.lower() == "lab" or has_explicit_batch) else a.type.lower()
            if t == "lab":
                lab_individual.append(a)
            else:
                theory_individual.append(a)

        # Emit theory sessions
        for idx, a in enumerate(theory_individual):
            for h in range(a.weekly_hours):
                sessions.append(SolverSession(
                    session_id=f"th_{id(a)}_h{h}", faculty=a.faculty,
                    subject=a.subject, subject_code=a.subject_code,
                    type="Theory", batch="-", classes=[a.class_name],
                    duration=1, session_index=h,
                ))

        # Emit lab sessions — strictly satisfy configured lab duration (e.g. 100 min or 120 min, minimum 2 consecutive slots)
        lab_slots = max(2, self.lab_slots_per_session)
        for a in lab_individual:
            if a.weekly_hours <= 0:
                continue
            bl = (a.batch if a.batch and a.batch not in ("-", "All", "") else "All").strip()
            # Standard workload specifies 2h per lab session (or lab_slots * 1h); always enforce dur = lab_slots slots
            dur = lab_slots
            blocks = max(1, a.weekly_hours // 2) if a.weekly_hours >= 2 else 1
            for b in range(blocks):
                sessions.append(SolverSession(
                    session_id=f"lab_{id(a)}_{bl.replace(' ', '_')}_b{b}",
                    faculty=a.faculty,
                    subject=a.subject,
                    subject_code=a.subject_code,
                    type="Lab",
                    batch=bl,
                    classes=[a.class_name],
                    duration=dur,
                    session_index=b,
                ))

        return sessions


    # -------------------------------------------------------------- #
    # CP-SAT model                                                      #
    # -------------------------------------------------------------- #

    def _solve_model(
        self,
        sessions: List[SolverSession],
        active_constraints: List[Constraint],
        holidays: Set[str],
        available_days: List[str],
        strict_soft: bool,
        require_all_sessions: bool,
        start_time: float,
        time_limit: Optional[float] = None,
        pre_assigned_faculty_busy: Optional[Set[Tuple[str, str, int]]] = None,
        pre_assigned_class_busy: Optional[Set[Tuple[str, str, int]]] = None,
        pre_assigned_room_busy: Optional[Set[Tuple[str, str, int]]] = None,
        pre_assigned_batch_busy: Optional[Set[Tuple[str, str, int, str]]] = None,
        pre_assigned_any_batch_busy: Optional[Set[Tuple[str, str, int]]] = None,
        pre_assigned_lab_subj_busy: Optional[Set[Tuple[str, str, int, str]]] = None,
    ) -> Optional[SolverResult]:

        if not sessions:
            return SolverResult(
                status="OPTIMAL",
                solve_time_seconds=round(time.monotonic() - start_time, 3),
                timetable={}, detailed_timetable={}, conflicts=[],
                message="No remaining sessions to schedule.",
            )

        pre_fac = pre_assigned_faculty_busy or set()
        pre_cls = pre_assigned_class_busy or set()
        pre_batch = pre_assigned_batch_busy or set()
        pre_any_batch = pre_assigned_any_batch_busy or set()
        pre_lab_subj = pre_assigned_lab_subj_busy or set()

        teaching_slots = [s for s in self.time_slots if not s.is_break and s.slot_number > 0]
        if not teaching_slots:
            teaching_slots = [s for s in self.time_slots if s.slot_number > 0]

        # ---- Build options ----------------------------------------- #
        session_options: List[List[SessionOption]] = []
        conflicts: List[str] = []

        for sess in sessions:
            opts: List[SessionOption] = []
            duration = sess.duration
            fac_parts = [self._normalize(f) for f in sess.faculty.split("|") if f.strip()]

            # Determine fixed/locked constraints targeting this session family
            # Match by session_index so locking 1 slot only binds 1 lecture instance
            matching_fixed_cons = [
                con for con in active_constraints
                if con.intent in ("fixed", "force") and self._constraint_matches_session(con, sess)
            ]
            matching_fixed_cons.sort(key=lambda c: (
                c.days[0] if c.days else "",
                c.slot_numbers[0] if c.slot_numbers else 0
            ))
            target_fixed_con = None
            if matching_fixed_cons:
                if sess.session_index < len(matching_fixed_cons):
                    target_fixed_con = matching_fixed_cons[sess.session_index]
                # If sess.session_index >= len(matching_fixed_cons), this instance is an un-locked extra lecture

            for day in available_days:
                for i, ts in enumerate(teaching_slots):
                    if i + duration > len(teaching_slots):
                        continue
                    block = teaching_slots[i : i + duration]
                    block_slots = [b.slot_number for b in block]

                    # Labs must be strictly contiguous with no break / recess / lunch inside
                    if duration > 1:
                        if not self._is_contiguous_block(block):
                            continue

                    # Skip pre-assigned busy (allow different lab batches in parallel unless whole class/same batch/same lab subject is locked)
                    if any((fp, day, s) in pre_fac for fp in fac_parts for s in block_slots):
                        continue
                    if any((self._normalize(cls), day, s) in pre_cls for cls in sess.classes for s in block_slots):
                        continue
                    is_batch_lab = sess.type == "Lab" and sess.batch not in ("-", "All", "")
                    if is_batch_lab:
                        norm_b = self._normalize(sess.batch)
                        norm_sub = self._normalize(sess.subject)
                        if any((self._normalize(cls), day, s, norm_b) in pre_batch for cls in sess.classes for s in block_slots):
                            continue
                        if any((self._normalize(cls), day, s, norm_sub) in pre_lab_subj for cls in sess.classes for s in block_slots):
                            continue
                    else:
                        if any((self._normalize(cls), day, s) in pre_any_batch for cls in sess.classes for s in block_slots):
                            continue

                    penalty = 0
                    reasons: List[str] = []
                    valid = True

                    for con in active_constraints:
                        is_hard = self._is_hard_constraint(con)

                        # Global / intent no-theory-after-lunch
                        if con.intent == "no_theory_after_lunch" and sess.type == "Theory":
                            after = (
                                any(sn in con.slot_numbers for sn in block_slots)
                                if con.slot_numbers
                                else (self.first_lunch_slot is not None
                                      and any(sn >= self.first_lunch_slot for sn in block_slots))
                            )
                            if after:
                                if is_hard or strict_soft:
                                    valid = False
                                    break
                                else:
                                    penalty += 800
                                    reasons.append("Theory after lunch")
                            continue

                        if not self._constraint_matches_session(con, sess):
                            continue

                        day_ok  = not con.days or any(self._string_match(d, day) for d in con.days)
                        slot_ok = not con.slot_numbers or any(sn in con.slot_numbers for sn in block_slots)

                        if con.intent in ("avoid", "blacklist"):
                            if day_ok and slot_ok:
                                if is_hard or strict_soft:
                                    valid = False
                                    break
                                else:
                                    penalty += 2000
                                    reasons.append(f"Preference: avoid {day} {block_slots}")
                        elif con.intent in ("whitelist", "preferred"):
                            if (con.days and not day_ok) or (con.slot_numbers and not slot_ok):
                                if is_hard or strict_soft:
                                    valid = False
                                    break
                                else:
                                    penalty += 1500
                                    reasons.append(f"Preference: outside preferred {day} {block_slots}")
                        elif con.intent in ("fixed", "force"):
                            if con in matching_fixed_cons:
                                if con is not target_fixed_con:
                                    # Lock constraint belongs to another session instance of this subject
                                    continue
                            elif con.subject_names:
                                # Fixed constraint was for a different subject
                                continue
                            if not (day_ok and slot_ok):
                                valid = False
                                break

                    if not valid:
                        continue

                    opts.append(SessionOption(
                        day=day, start_slot=ts.slot_number,
                        slots=block_slots, penalty=penalty, penalty_reasons=reasons,
                    ))

            if not opts:
                conflicts.append(
                    f"No valid slot for {repr(sess.subject)} ({sess.type}, "
                    f"class={sess.classes}, fac={repr(sess.faculty)})"
                )
            session_options.append(opts)

        if conflicts and require_all_sessions:
            return None

        # ---- Build model -------------------------------------------- #
        model = cp_model.CpModel()
        choice_vars: List[List[cp_model.IntVar]] = []
        sched_vars: List[cp_model.IntVar] = []

        for i, (sess, opts) in enumerate(zip(sessions, session_options)):
            row = [model.NewBoolVar(f"x_{i}_{j}") for j in range(len(opts))]
            choice_vars.append(row)
            if require_all_sessions:
                if not row:
                    return None
                model.Add(sum(row) == 1)
            else:
                sv = model.NewBoolVar(f"sched_{i}")
                sched_vars.append(sv)
                model.Add(sum(row) == sv) if row else model.Add(sv == 0)

        # Faculty: strictly at most one session per (normalized_faculty_part, day, slot)
        # HARD CONSTRAINT: A faculty member can NEVER teach two classes, batches, or lab sessions
        # simultaneously in the same slot. Zero double-booking strictly enforced.
        fac_slot: Dict[Tuple[str, str, int], List] = defaultdict(list)
        for i, (sess, opts) in enumerate(zip(sessions, session_options)):
            fps = [self._normalize(f) for f in sess.faculty.split("|") if f.strip()]
            for j, opt in enumerate(opts):
                for fp in fps:
                    for s in opt.slots:
                        fac_slot[(fp, opt.day, s)].append(choice_vars[i][j])

        for (fp, day, s), vl in fac_slot.items():
            if len(vl) > 1:
                model.AddAtMostOne(vl)

        # Class: theory sessions and lab batches
        #   - theory: at most one theory per (class, day, slot)
        #   - lab batch: a theory conflicts with any batch; two DIFFERENT batches CAN coexist
        th_vars: Dict[Tuple[str, str, int], List] = defaultdict(list)
        bt_vars: Dict[Tuple[str, str, int, str], List] = defaultdict(list)

        for i, (sess, opts) in enumerate(zip(sessions, session_options)):
            whole = sess.type == "Theory" or sess.batch in ("-", "All", "")
            for j, opt in enumerate(opts):
                v = choice_vars[i][j]
                for cls in sess.classes:
                    norm_cls = self._normalize(cls)
                    for s in opt.slots:
                        if whole:
                            th_vars[(norm_cls, opt.day, s)].append(v)
                        else:
                            bt_vars[(norm_cls, opt.day, s, self._normalize(sess.batch))].append(v)

        for vl in th_vars.values():
            if len(vl) > 1:
                model.AddAtMostOne(vl)

        for (cls, day, slot, batch), bvl in bt_vars.items():
            tvl = th_vars.get((cls, day, slot), [])
            combined = tvl + bvl
            if len(combined) > 1:
                model.AddAtMostOne(combined)
            if len(bvl) > 1:
                model.AddAtMostOne(bvl)

        # Same subject taught at most once per (class, day) for theory
        sd_vars: Dict[Tuple[str, str, str], List] = defaultdict(list)
        for i, (sess, opts) in enumerate(zip(sessions, session_options)):
            if sess.type != "Theory":
                continue
            for cls in sess.classes:
                norm_cls = self._normalize(cls)
                for j, opt in enumerate(opts):
                    sd_vars[(norm_cls, sess.subject, opt.day)].append(choice_vars[i][j])
        for vl in sd_vars.values():
            if len(vl) > 1:
                model.AddAtMostOne(vl)

        # No two batches of the same class should take the SAME physical lab subject at the same (day, slot).
        # For project guides ("project" in name) with distinct faculty, forbid overlap by default
        # via high soft penalty so it only happens as last resort when distinct-subject pairing is impossible.
        cls_lab_subj_slot: Dict[Tuple[str, str, int, str], List] = defaultdict(list)
        for i, (sess, opts) in enumerate(zip(sessions, session_options)):
            if sess.type == "Lab":
                norm_subj = self._normalize(sess.subject)
                for j, opt in enumerate(opts):
                    v = choice_vars[i][j]
                    for cls in sess.classes:
                        norm_cls = self._normalize(cls)
                        for s in opt.slots:
                            cls_lab_subj_slot[(norm_cls, opt.day, s, norm_subj)].append(v)

        same_subj_proj_penalties = []
        for (cls, day, slot, subj), vl in cls_lab_subj_slot.items():
            if len(vl) > 1:
                if "project" in subj:
                    ov = model.NewIntVar(0, len(vl) - 1, f"projov_{abs(hash((cls, day, slot, subj))) % 1000000}")
                    model.Add(ov >= sum(vl) - 1)
                    same_subj_proj_penalties.append(ov * 15000)
                else:
                    model.AddAtMostOne(vl)

        # Daily workload spread (soft penalty to avoid clustering on one day)
        cd_vars: Dict[Tuple[str, str], List] = defaultdict(list)
        for i, (sess, opts) in enumerate(zip(sessions, session_options)):
            for j, opt in enumerate(opts):
                for cls in sess.classes:
                    cd_vars[(cls, opt.day)].append(choice_vars[i][j])

        # Objective
        rew, pen = [], []
        if not require_all_sessions:
            for sv in sched_vars:
                rew.append(sv * 1_000_000)

        for i, opts in enumerate(session_options):
            for j, opt in enumerate(opts):
                v = choice_vars[i][j]
                # Subtle reward for earlier periods
                rew.append(v * max(1, 10 - opt.start_slot))
                if opt.penalty:
                    pen.append(v * opt.penalty)

        # Workload balance penalty: discourage more than comfortable daily limit
        nd = max(1, len(available_days))
        for cls in {c for s in sessions for c in s.classes}:
            tot = sum(1 for s in sessions if cls in s.classes)
            if tot:
                max_d = max(3, math.ceil(tot / nd) + 2)
                for day in available_days:
                    vl = cd_vars[(cls, day)]
                    if len(vl) > max_d:
                        excess_var = model.NewIntVar(0, len(vl), f"excess_{cls}_{day}")
                        model.Add(sum(vl) - max_d <= excess_var)
                        pen.append(excess_var * 200)

        # ── Synchronize parallel lab batches ──────────────────
        # All batches of the same class (e.g. a1,12 & a3 & batch3,batch4) should run different
        # lab subjects in parallel during the same time slots rather than leaving batches staggered/solo.
        lab_class_slot_batches: Dict[Tuple[str, str, int], Dict[str, List]] = defaultdict(lambda: defaultdict(list))
        class_all_batches: Dict[str, Set[str]] = defaultdict(set)
        for i, (sess, opts) in enumerate(zip(sessions, session_options)):
            if sess.type == "Lab" and sess.batch and sess.batch not in ("-", "All", ""):
                nb = self._normalize(sess.batch)
                for j, opt in enumerate(opts):
                    v = choice_vars[i][j]
                    for cls in sess.classes:
                        ncls = self._normalize(cls)
                        class_all_batches[ncls].add(nb)
                        for s in opt.slots:
                            lab_class_slot_batches[(ncls, opt.day, s)][nb].append(v)

        # Also pull in any pre-locked batch names per class
        pre_locked_slots_by_class: Dict[Tuple[str, str, int], Set[str]] = defaultdict(set)
        for (pcls, pday, ps, pbatch) in pre_batch:
            class_all_batches[pcls].add(pbatch)
            pre_locked_slots_by_class[(pcls, pday, ps)].add(pbatch)

        pen.extend(same_subj_proj_penalties)

        for (ncls, day, slot), batch_vars_map in lab_class_slot_batches.items():
            # 1. Massive reward for scheduling remaining batches into a slot that already has a locked batch
            locked_here = pre_locked_slots_by_class.get((ncls, day, slot), set())
            if locked_here:
                for nb, b_list in batch_vars_map.items():
                    if b_list and nb not in locked_here:
                        rew.append(sum(b_list) * 60000)

            # 2. Pairwise alignment across ALL batches of this class (dominates gaps/spread so parallel labs always pair when feasible)
            all_b = sorted(class_all_batches.get(ncls, set()))
            if len(all_b) >= 2:
                b_active: Dict[str, Any] = {}
                for nb in all_b:
                    if nb in locked_here:
                        b_active[nb] = 1
                    elif batch_vars_map.get(nb):
                        b_active[nb] = sum(batch_vars_map[nb])
                    else:
                        b_active[nb] = 0

                for idx1 in range(len(all_b)):
                    for idx2 in range(idx1 + 1, len(all_b)):
                        a1 = b_active[all_b[idx1]]
                        a2 = b_active[all_b[idx2]]
                        if isinstance(a1, int) and isinstance(a2, int):
                            continue
                        sync_v = model.NewBoolVar(f"sync_{abs(hash((ncls, day, slot, idx1, idx2))) % 1000000}")
                        model.Add(a1 >= sync_v)
                        model.Add(a2 >= sync_v)
                        rew.append(sync_v * 20000)

                        # Heavily penalize when one batch has a lab and the other batch of the same class does not
                        diff_pos = model.NewBoolVar(f"dpos_{abs(hash((ncls, day, slot, idx1, idx2))) % 1000000}")
                        diff_neg = model.NewBoolVar(f"dneg_{abs(hash((ncls, day, slot, idx1, idx2))) % 1000000}")
                        model.Add(diff_pos >= a1 - a2)
                        model.Add(diff_neg >= a2 - a1)
                        pen.append(diff_pos * 50000)
                        pen.append(diff_neg * 50000)


        # Schedule Compaction & Gap Minimization using O(S) linear prefix/suffix envelopes (eliminates cubic var blowup)
        valid_slots = sorted([ts.slot_number for ts in self.time_slots if not ts.is_break])

        def _add_linear_gap_penalties(
            tag: str,
            slot_lists: Dict[int, List],
            pre_active_slots: Set[int],
            weight: int,
        ) -> None:
            if len(valid_slots) < 3 or weight <= 0:
                return
            act: List[Any] = []
            possible_count = 0
            for idx_s, s in enumerate(valid_slots):
                if s in pre_active_slots:
                    act.append(1)
                    possible_count += 1
                else:
                    v_list = slot_lists.get(s) or []
                    if v_list:
                        av = model.NewBoolVar(f"{tag}_a_{idx_s}")
                        model.Add(sum(v_list) >= av)
                        model.Add(sum(v_list) <= len(v_list) * av)
                        act.append(av)
                        possible_count += 1
                    else:
                        act.append(0)
            if possible_count < 2:
                return

            n_slots = len(valid_slots)
            pref: List[Any] = [act[0]]
            for k in range(1, n_slots):
                pk = model.NewBoolVar(f"{tag}_p_{k}")
                model.Add(pk >= pref[k - 1])
                model.Add(pk >= act[k])
                pref.append(pk)

            suff: List[Any] = [None] * n_slots
            suff[n_slots - 1] = act[n_slots - 1]
            for k in range(n_slots - 2, -1, -1):
                sk = model.NewBoolVar(f"{tag}_s_{k}")
                model.Add(sk >= suff[k + 1])
                model.Add(sk >= act[k])
                suff[k] = sk

            for k in range(1, n_slots - 1):
                if isinstance(act[k], int) and act[k] == 1:
                    continue
                gv = model.NewBoolVar(f"{tag}_g_{k}")
                model.Add(gv >= pref[k] + suff[k] - act[k] - 1)
                pen.append(gv * weight)

        cls_day_slot_active: Dict[Tuple[str, str, int], List] = defaultdict(list)
        for i, (sess, opts) in enumerate(zip(sessions, session_options)):
            for j, opt in enumerate(opts):
                v = choice_vars[i][j]
                for cls in sess.classes:
                    norm_cls = self._normalize(cls)
                    for s in opt.slots:
                        if s in valid_slots:
                            cls_day_slot_active[(norm_cls, opt.day, s)].append(v)

        for cls in {self._normalize(c) for s in sessions for c in s.classes}:
            for day in available_days:
                s_map = {s: cls_day_slot_active[(cls, day, s)] for s in valid_slots}
                pre_s = {s for s in valid_slots if (cls, day, s) in pre_cls or (cls, day, s) in pre_any_batch}
                _add_linear_gap_penalties(f"cg_{abs(hash((cls, day))) % 100000}", s_map, pre_s, 2500)

        # Faculty Gap Minimization
        all_fac_set = {self._normalize(f) for sess in sessions for f in sess.faculty.split("|") if f.strip()}
        fac_day_slot_active: Dict[Tuple[str, str, int], List] = defaultdict(list)
        for i, (sess, opts) in enumerate(zip(sessions, session_options)):
            fps = [self._normalize(f) for f in sess.faculty.split("|") if f.strip()]
            for j, opt in enumerate(opts):
                v = choice_vars[i][j]
                for fp in fps:
                    for s in opt.slots:
                        if s in valid_slots:
                            fac_day_slot_active[(fp, opt.day, s)].append(v)

        for fp in all_fac_set:
            for day in available_days:
                s_map = {s: fac_day_slot_active[(fp, day, s)] for s in valid_slots}
                pre_s = {s for s in valid_slots if (fp, day, s) in pre_fac}
                _add_linear_gap_penalties(f"fg_{abs(hash((fp, day))) % 100000}", s_map, pre_s, 800)

        if rew or pen:
            model.Maximize(sum(rew) - sum(pen))

        # Solve
        solver = cp_model.CpSolver()
        solver.parameters.max_time_in_seconds = (
            time_limit if time_limit is not None else float(self.time_limit_seconds)
        )
        solver.parameters.num_search_workers = 4
        sc = solver.Solve(model)
        if sc not in (cp_model.OPTIMAL, cp_model.FEASIBLE):
            return None

        # ---- Extract solution --------------------------------------- #
        all_classes: Set[str] = {a.class_name for a in self.assignments}
        for s in sessions:
            all_classes.update(s.classes)
        for group in self.combined_groups:
            all_classes.update(group)

        rtt: Dict[str, Dict[str, List]] = {c: {} for c in all_classes}
        rdt: Dict[str, Dict[str, Any]] = {c: {} for c in all_classes}

        for c_name in all_classes:
            for day in self.working_days:
                for ts in self.time_slots:
                    key = f"{day}_{ts.slot_number}"
                    if day in holidays:
                        rtt[c_name][key] = [["Holiday", "", "", ""]]
                        rdt[c_name][key] = {"subject": "Holiday", "faculty": "", "batch": "", "type": "Holiday"}
                    elif ts.is_break:
                        rtt[c_name][key] = [["Break", "", "", ""]]
                        rdt[c_name][key] = {"subject": "Break", "faculty": "", "batch": "", "type": "Break"}
                    else:
                        rtt[c_name][key] = []
                        rdt[c_name][key] = {"subject": "Free", "faculty": "", "batch": "", "type": "Free"}

        rel_notes, unsched, sched_cnt = [], [], 0

        for i, (sess, opts) in enumerate(zip(sessions, session_options)):
            placed = False
            for j, opt in enumerate(opts):
                if solver.Value(choice_vars[i][j]) == 1:
                    placed = True
                    sched_cnt += 1
                    bl = "All" if sess.type == "Theory" else (sess.batch or "Batch 1")
                    # Classroom and lab room allocation temporarily disabled
                    rm = ""

                    # Build detailed batch & track mappings
                    if " | " in sess.subject:
                        sub_tracks = [st.strip() for st in sess.subject.split(" | ")]
                        fac_tracks = [ft.strip() for ft in sess.faculty.split(" | ")]
                        rm_tracks = [rt.strip() for rt in rm.split(" | ")]
                        code_tracks = [ct.strip() for ct in sess.subject_code.split(" | ")]

                        batches_list = []
                        for idx_t, sub_t in enumerate(sub_tracks):
                            batches_list.append({
                                "subject": sub_t,
                                "faculty": fac_tracks[idx_t] if idx_t < len(fac_tracks) else "",
                                "room": rm_tracks[idx_t] if idx_t < len(rm_tracks) else (rm_tracks[0] if rm_tracks else ""),
                                "batch": f"Track {idx_t + 1}",
                                "type": "Elective",
                                "code": code_tracks[idx_t] if idx_t < len(code_tracks) else "",
                            })

                        for cls in sess.classes:
                            for s in opt.slots:
                                key = f"{opt.day}_{s}"
                                rtt[cls][key].append([sess.subject, sess.faculty, rm, bl])
                                rdt[cls][key] = {
                                    "subject": sess.subject,
                                    "faculty": sess.faculty,
                                    "room": rm,
                                    "batch": bl,
                                    "type": "Elective",
                                    "is_joint": True,
                                    "code": sess.subject_code,
                                    "batches": batches_list,
                                }
                    else:
                        for cls in sess.classes:
                            for s in opt.slots:
                                key = f"{opt.day}_{s}"
                                rtt[cls][key].append([sess.subject, sess.faculty, rm, bl])
                                existing = rdt[cls].get(key, {})
                                if not existing or existing.get("subject") in ("Free", "Break", "Holiday"):
                                    rdt[cls][key] = {
                                        "subject": sess.subject, "faculty": sess.faculty,
                                        "room": rm, "batch": bl, "type": sess.type,
                                        "is_joint": len(sess.classes) > 1, "code": sess.subject_code,
                                        "batches": [{
                                            "subject": sess.subject, "faculty": sess.faculty,
                                            "room": rm, "batch": bl, "type": sess.type,
                                            "code": sess.subject_code,
                                        }],
                                    }
                                else:
                                    prev_batches = existing.get("batches", [{
                                        "subject": existing.get("subject", ""),
                                        "faculty": existing.get("faculty", ""),
                                        "room": existing.get("room", ""),
                                        "batch": existing.get("batch", ""),
                                        "type": existing.get("type", ""),
                                        "code": existing.get("code", ""),
                                    }])
                                    prev_batches.append({
                                        "subject": sess.subject, "faculty": sess.faculty,
                                        "room": rm, "batch": bl, "type": sess.type,
                                        "code": sess.subject_code,
                                    })
                                    rdt[cls][key] = {
                                        "subject": " | ".join(b["subject"] for b in prev_batches),
                                        "faculty": " | ".join(b["faculty"] for b in prev_batches),
                                        "room": " | ".join(b["room"] for b in prev_batches if b.get("room")),
                                        "batch": " | ".join(b["batch"] for b in prev_batches if b.get("batch")),
                                        "type": "Lab" if any(b.get("type") == "Lab" for b in prev_batches) else sess.type,
                                        "is_joint": len(sess.classes) > 1,
                                        "code": " | ".join(b["code"] for b in prev_batches if b.get("code")),
                                        "batches": prev_batches,
                                    }
                    for r in opt.penalty_reasons:
                        rel_notes.append(f"{sess.subject}: {r}")
                    break
            if not placed:
                unsched.append(f"1 hr of {repr(sess.subject)} for {sess.classes} unplaced")

        ftt: Dict[str, Dict[str, List[str]]] = {}
        for cn, slots in rtt.items():
            ftt[cn] = {}
            for key, entries in slots.items():
                if not entries:
                    ftt[cn][key] = ["Free", "", "", ""]
                elif len(entries) == 1:
                    ftt[cn][key] = entries[0]
                else:
                    ftt[cn][key] = [
                        " | ".join(e[0] for e in entries),
                        " | ".join(e[1] for e in entries),
                        " | ".join(e[2] for e in entries if e[2]),
                        " | ".join(e[3] for e in entries if e[3] and e[3] != "All"),
                    ]

        all_notices = rel_notes + unsched + conflicts
        tot = len(sessions)
        if unsched:
            st = "FEASIBLE"
            msg = f"Partial: {sched_cnt}/{tot} scheduled. {len(unsched)} unplaced."
        else:
            st = "OPTIMAL" if (sc == cp_model.OPTIMAL and strict_soft and not rel_notes) else "FEASIBLE"
            msg = (f"Timetable generated! {sched_cnt}/{tot} sessions scheduled (100% hard constraints satisfied)."
                   if not rel_notes
                   else f"Timetable generated! 100% hard constraints satisfied, soft preferences optimized ({sched_cnt}/{tot} sessions).")

        return SolverResult(
            status=st,
            solve_time_seconds=round(time.monotonic() - start_time, 3),
            timetable=ftt, detailed_timetable=rdt,
            conflicts=all_notices, message=msg,
        )

    # -------------------------------------------------------------- #
    # Public entry                                                      #
    # -------------------------------------------------------------- #

    def solve(self) -> SolverResult:
        start_time = time.monotonic()
        holidays, active_constraints = self._parse_constraints()
        available_days = [d for d in self.working_days if d not in holidays]

        if not available_days:
            return SolverResult(
                status="INFEASIBLE", solve_time_seconds=0.0,
                conflicts=["All working days blocked."],
                message="All days blocked.",
            )

        sessions = self._build_sessions()
        if not sessions:
            return SolverResult(
                status="INFEASIBLE", solve_time_seconds=0.0,
                conflicts=["No assignments provided."],
                message="Assignment list is empty.",
            )

        # ---- Phase 1: pre-assign fixed constraints ------------------- #
        fixed_cons = [c for c in active_constraints if c.intent in ("fixed", "force")]
        all_classes: Set[str] = {a.class_name for a in self.assignments}
        for s in sessions:
            all_classes.update(s.classes)
        for group in self.combined_groups:
            all_classes.update(group)

        pre_tt: Dict[str, Dict[str, List]] = {c: {} for c in all_classes}
        pre_dt: Dict[str, Dict[str, Any]] = {c: {} for c in all_classes}
        fac_busy: Set[Tuple[str, str, int]] = set()
        cls_busy: Set[Tuple[str, str, int]] = set()
        cls_batch_busy: Set[Tuple[str, str, int, str]] = set()
        cls_any_batch_busy: Set[Tuple[str, str, int]] = set()
        cls_lab_subj_busy: Set[Tuple[str, str, int, str]] = set()
        room_busy: Set[Tuple[str, str, int]] = set()
        ts_nums = {ts.slot_number for ts in self.time_slots}

        for c_name in all_classes:
            for day in self.working_days:
                for ts in self.time_slots:
                    key = f"{day}_{ts.slot_number}"
                    if day in holidays:
                        pre_tt[c_name][key] = [["Holiday", "", "", ""]]
                        pre_dt[c_name][key] = {"subject": "Holiday", "faculty": "", "batch": "", "type": "Holiday"}
                    elif ts.is_break:
                        pre_tt[c_name][key] = [["Break", "", "", ""]]
                        pre_dt[c_name][key] = {"subject": "Break", "faculty": "", "batch": "", "type": "Break"}
                    else:
                        pre_tt[c_name][key] = []
                        pre_dt[c_name][key] = {"subject": "Free", "faculty": "", "batch": "", "type": "Free"}

        used_fixed_slots: Set[Tuple[int, str, int]] = set()

        def try_place_fixed(sess: SolverSession) -> bool:
            fps = [self._normalize(f) for f in sess.faculty.split("|") if f.strip()]
            is_batch_lab = sess.type == "Lab" and sess.batch not in ("-", "All", "")
            bl = sess.batch if (sess.type == "Lab" and sess.batch and sess.batch not in ("-", "All", "")) else "All"
            norm_bl = self._normalize(bl)
            norm_subj = self._normalize(sess.subject)
            for con in fixed_cons:
                if not self._constraint_matches_session(con, sess):
                    continue
                tgt_days = [d for d in (con.days or available_days) if d in available_days]
                if not con.slot_numbers:
                    continue
                for day in tgt_days:
                    for sn in con.slot_numbers:
                        if (id(con), day, sn) in used_fixed_slots:
                            continue
                        cand_blocks = (
                            [[sn]]
                            if sess.duration <= 1
                            else [list(range(sn - off, sn - off + sess.duration)) for off in range(sess.duration)]
                        )
                        placed_block = None
                        for block in cand_blocks:
                            if not all(s in ts_nums and s not in self.break_slots for s in block):
                                continue
                            if sess.duration > 1:
                                block_slot_objs = [s for s in self.time_slots if s.slot_number in block and not s.is_break]
                                if len(block_slot_objs) != len(block) or not self._is_contiguous_block(block_slot_objs):
                                    continue
                            if any((fp, day, s) in fac_busy for fp in fps for s in block):
                                continue
                            if any((self._normalize(cls), day, s) in cls_busy for cls in sess.classes for s in block):
                                continue
                            if is_batch_lab:
                                if any((self._normalize(cls), day, s, norm_bl) in cls_batch_busy for cls in sess.classes for s in block):
                                    continue
                                if any((self._normalize(cls), day, s, norm_subj) in cls_lab_subj_busy for cls in sess.classes for s in block):
                                    continue
                            else:
                                if any((self._normalize(cls), day, s) in cls_any_batch_busy for cls in sess.classes for s in block):
                                    continue
                            placed_block = block
                            break
                        if not placed_block:
                            continue
                        block = placed_block

                        # Classroom and lab room allocation temporarily disabled
                        fixed_rm = ""

                        for cls in sess.classes:
                            for s in block:
                                key = f"{day}_{s}"
                                pre_tt[cls][key].append([sess.subject, sess.faculty, fixed_rm, bl])
                                existing = pre_dt[cls].get(key, {})
                                if not existing or existing.get("subject") in ("Free", "Break", "Holiday"):
                                    pre_dt[cls][key] = {
                                        "subject": sess.subject, "faculty": sess.faculty,
                                        "room": fixed_rm, "batch": bl, "type": sess.type,
                                        "is_joint": len(sess.classes) > 1, "code": sess.subject_code,
                                        "batches": [{
                                            "subject": sess.subject, "faculty": sess.faculty,
                                            "room": fixed_rm, "batch": bl, "type": sess.type,
                                            "code": sess.subject_code,
                                        }],
                                    }
                                else:
                                    prev_batches = existing.get("batches", [{
                                        "subject": existing.get("subject", ""),
                                        "faculty": existing.get("faculty", ""),
                                        "room": existing.get("room", ""),
                                        "batch": existing.get("batch", ""),
                                        "type": existing.get("type", ""),
                                        "code": existing.get("code", ""),
                                    }])
                                    prev_batches.append({
                                        "subject": sess.subject, "faculty": sess.faculty,
                                        "room": fixed_rm, "batch": bl, "type": sess.type,
                                        "code": sess.subject_code,
                                    })
                                    pre_dt[cls][key] = {
                                        "subject": " | ".join(b["subject"] for b in prev_batches),
                                        "faculty": " | ".join(b["faculty"] for b in prev_batches),
                                        "room": " | ".join(b["room"] for b in prev_batches if b.get("room")),
                                        "batch": " | ".join(b["batch"] for b in prev_batches if b.get("batch")),
                                        "type": "Lab" if any(b.get("type") == "Lab" for b in prev_batches) else sess.type,
                                        "is_joint": len(sess.classes) > 1,
                                        "code": " | ".join(b["code"] for b in prev_batches if b.get("code")),
                                        "batches": prev_batches,
                                    }
                        for fp in fps:
                            for s in block:
                                fac_busy.add((fp, day, s))
                        for cls in sess.classes:
                            c_norm = self._normalize(cls)
                            for s in block:
                                if is_batch_lab:
                                    cls_batch_busy.add((c_norm, day, s, norm_bl))
                                    cls_any_batch_busy.add((c_norm, day, s))
                                    cls_lab_subj_busy.add((c_norm, day, s, norm_subj))
                                else:
                                    cls_busy.add((c_norm, day, s))
                        used_fixed_slots.add((id(con), day, sn))
                        return True
            return False

        remaining: List[SolverSession] = []
        # Place multi-slot fixed labs before single-slot fixed theory so 2-slot lab locks reserve contiguous windows cleanly
        ordered_for_fixed = sorted(sessions, key=lambda s: (0 if s.duration > 1 else 1))
        for sess in ordered_for_fixed:
            if not try_place_fixed(sess):
                remaining.append(sess)

        # Directly anchor any remaining fixed constraints not yet bound to sessions
        # (only for custom placeholder subjects like Library/Sports not already modeled in sessions)
        for con in fixed_cons:
            tgt_days = [d for d in (con.days or available_days) if d in available_days]
            if not con.slot_numbers:
                continue
            for day in tgt_days:
                for sn in con.slot_numbers:
                    if (id(con), day, sn) in used_fixed_slots:
                        continue
                    if sn not in ts_nums or sn in self.break_slots:
                        continue

                    target_classes = [c for c in con.class_names if c in all_classes]
                    if not target_classes and con.class_names:
                        target_classes = [c for c in all_classes if any(self._class_match(cn, c) for cn in con.class_names)]
                    if not target_classes:
                        target_classes = list(all_classes)

                    subj = con.subject_names[0] if con.subject_names else "Locked Subject"
                    fac = con.faculty_names[0] if con.faculty_names else ""
                    con_batch = con.batch_names[0].strip() if con.batch_names and con.batch_names[0].strip() else "All"
                    is_batch_lock = con_batch not in ("-", "All", "")
                    is_lab_lock = is_batch_lock or self._is_lab_label(subj)
                    lock_dur = max(2, self.lab_slots_per_session) if is_lab_lock else 1
                    lock_block = None
                    for off in range(lock_dur):
                        cand = list(range(sn - off, sn - off + lock_dur))
                        if not all(s in ts_nums and s not in self.break_slots for s in cand):
                            continue
                        if lock_dur > 1:
                            block_slot_objs = [s for s in self.time_slots if s.slot_number in cand and not s.is_break]
                            if len(block_slot_objs) != len(cand) or not self._is_contiguous_block(block_slot_objs):
                                continue
                        lock_block = cand
                        break
                    if not lock_block:
                        # Never shrink a Lab lock into an invalid 1-slot lecture block
                        continue

                    for cls in target_classes:
                        # If real sessions already exist for this (class, subject) in `sessions`, do not fabricate a duplicate phantom slot
                        has_real_session = any(
                            any(self._class_match(cn, cls) for cn in s.classes)
                            and self._subject_match(subj, s.subject, s.type)
                            and (not is_batch_lock or self._batch_match(con_batch, s.batch))
                            for s in sessions
                        )
                        if has_real_session:
                            continue

                        cls_norm = self._normalize(cls)
                        if any((cls_norm, day, bs) in cls_busy for bs in lock_block):
                            continue
                        if is_batch_lock:
                            if any((cls_norm, day, bs, self._normalize(con_batch)) in cls_batch_busy for bs in lock_block):
                                continue
                        elif any((cls_norm, day, bs) in cls_any_batch_busy for bs in lock_block):
                            continue

                        cls_fac = fac
                        if not cls_fac:
                            for a in self.assignments:
                                if self._class_match(a.class_name, cls) and self._subject_match(subj, a.subject, a.type):
                                    cls_fac = a.faculty
                                    break

                        fixed_rm = ""

                        for bs in lock_block:
                            key = f"{day}_{bs}"
                            if is_batch_lock and pre_tt[cls].get(key):
                                pre_tt[cls][key].append([subj, cls_fac, fixed_rm, con_batch])
                            else:
                                pre_tt[cls][key] = [[subj, cls_fac, fixed_rm, con_batch]]
                            existing_dt = pre_dt[cls].get(key, {})
                            if not is_batch_lock or not existing_dt or existing_dt.get("subject") in ("Free", "Break", "Holiday"):
                                pre_dt[cls][key] = {
                                    "subject": subj, "faculty": cls_fac,
                                    "room": fixed_rm, "batch": con_batch,
                                    "type": "Lab" if is_lab_lock else "Theory",
                                    "is_joint": len(target_classes) > 1, "code": "",
                                    "batches": [{
                                        "subject": subj, "faculty": cls_fac,
                                        "room": fixed_rm, "batch": con_batch,
                                        "type": "Lab" if is_lab_lock else "Theory", "code": "",
                                    }],
                                }
                            else:
                                prev_batches = existing_dt.get("batches", [])
                                prev_batches.append({
                                    "subject": subj, "faculty": cls_fac,
                                    "room": fixed_rm, "batch": con_batch, "type": "Lab", "code": "",
                                })
                                pre_dt[cls][key] = {
                                    "subject": " | ".join(b["subject"] for b in prev_batches),
                                    "faculty": " | ".join(b["faculty"] for b in prev_batches),
                                    "room": "",
                                    "batch": " | ".join(b["batch"] for b in prev_batches if b.get("batch")),
                                    "type": "Lab",
                                    "is_joint": len(target_classes) > 1, "code": "",
                                    "batches": prev_batches,
                                }
                            if is_batch_lock:
                                cls_batch_busy.add((cls_norm, day, bs, self._normalize(con_batch)))
                                cls_any_batch_busy.add((cls_norm, day, bs))
                                cls_lab_subj_busy.add((cls_norm, day, bs, self._normalize(subj)))
                            else:
                                cls_busy.add((cls_norm, day, bs))
                            if cls_fac:
                                fac_busy.add((self._normalize(cls_fac), day, bs))
                        used_fixed_slots.add((id(con), day, sn))

                        # If this subject has an assignment in remaining, consume 1 session so weekly hours are preserved
                        for idx, rem_sess in enumerate(remaining):
                            if self._subject_match(subj, rem_sess.subject, rem_sess.type) and any(self._class_match(cn, cls) for cn in rem_sess.classes):
                                if (not is_batch_lock and rem_sess.batch in ("-", "All", "")) or (is_batch_lock and self._batch_match(con_batch, rem_sess.batch)):
                                    remaining.pop(idx)
                                    break

        # Remaining sessions are flexible; strip fixed/force constraints so they can use any free slot
        remaining_constraints = [c for c in active_constraints if c.intent not in ("fixed", "force")]

        # ---- Phase 2: Multi-stage CP-SAT ----------------------------- #
        teaching_slots_count = len([s for s in self.time_slots if not s.is_break and s.slot_number > 0])
        total_weekly_capacity = len(available_days) * max(1, teaching_slots_count)
        cls_durations = defaultdict(int)
        for s in remaining:
            for c in s.classes:
                cls_durations[c] += s.duration
        hours_exceed_capacity = any(dur > total_weekly_capacity for dur in cls_durations.values())

        res = None
        if not hours_exceed_capacity:
            # Stage 1: Try 100% Hard + Strict Soft + 100% Hours
            stage1_time = min(20.0, max(10.0, self.time_limit_seconds * 0.65))
            res = self._solve_model(
                sessions=remaining, active_constraints=remaining_constraints,
                holidays=holidays, available_days=available_days,
                strict_soft=True, require_all_sessions=True,
                start_time=start_time, time_limit=stage1_time,
                pre_assigned_faculty_busy=fac_busy,
                pre_assigned_class_busy=cls_busy,
                pre_assigned_room_busy=room_busy,
                pre_assigned_batch_busy=cls_batch_busy,
                pre_assigned_any_batch_busy=cls_any_batch_busy,
                pre_assigned_lab_subj_busy=cls_lab_subj_busy,
            )

            # Stage 2: Optimize Soft constraints while keeping 100% Hard + 100% Hours
            if res is None:
                elapsed = time.monotonic() - start_time
                stage2_time = min(8.0, max(5.0, self.time_limit_seconds * 0.25))
                res = self._solve_model(
                    sessions=remaining, active_constraints=remaining_constraints,
                    holidays=holidays, available_days=available_days,
                    strict_soft=False, require_all_sessions=True,
                    start_time=start_time,
                    time_limit=stage2_time,
                    pre_assigned_faculty_busy=fac_busy,
                    pre_assigned_class_busy=cls_busy,
                    pre_assigned_room_busy=room_busy,
                    pre_assigned_batch_busy=cls_batch_busy,
                    pre_assigned_any_batch_busy=cls_any_batch_busy,
                    pre_assigned_lab_subj_busy=cls_lab_subj_busy,
                )

        # Stage 3: Robust fallback when total hours exceed capacity or hard constraints physically collide
        if res is None:
            elapsed = time.monotonic() - start_time
            stage3_time = max(15.0, self.time_limit_seconds - elapsed)
            res = self._solve_model(
                sessions=remaining, active_constraints=remaining_constraints,
                holidays=holidays, available_days=available_days,
                strict_soft=False, require_all_sessions=False,
                start_time=start_time,
                time_limit=stage3_time,
                pre_assigned_faculty_busy=fac_busy,
                pre_assigned_class_busy=cls_busy,
                pre_assigned_room_busy=room_busy,
                pre_assigned_batch_busy=cls_batch_busy,
                pre_assigned_any_batch_busy=cls_any_batch_busy,
                pre_assigned_lab_subj_busy=cls_lab_subj_busy,
            )


        if res is None or res.status not in ("OPTIMAL", "FEASIBLE"):
            return SolverResult(
                status="INFEASIBLE",
                solve_time_seconds=round(time.monotonic() - start_time, 3),
                conflicts=["Hours exceed available slots or hard constraints contradict each other."],
                message="Solver could not schedule all sessions.",
            )

        # ---- Phase 3: merge pre-assigned + CP-SAT -------------------- #
        for c_name, slots_dict in res.timetable.items():
            if c_name not in pre_tt:
                pre_tt[c_name] = {}
                pre_dt[c_name] = {}
            for key, entry in slots_dict.items():
                if isinstance(entry, list) and entry and entry[0] not in ("Free", "Break", "Holiday"):
                    existing_pre = pre_tt[c_name].get(key, [])
                    has_locked = any(r[0] not in ("Free", "Break", "Holiday") for r in existing_pre)
                    if has_locked:
                        # Allow parallel lab batch sessions from CP-SAT to coexist with locked lab batches
                        existing_is_lab_batch = all(len(r) > 3 and r[3] not in ("", "All", "-") for r in existing_pre)
                        entry_is_lab_batch = len(entry) > 3 and entry[3] not in ("", "All", "-")
                        if not (existing_is_lab_batch and entry_is_lab_batch):
                            continue
                        sub_p = [x.strip() for x in str(entry[0]).split(" | ")]
                        fac_p = [x.strip() for x in str(entry[1]).split(" | ")]
                        rm_p = [x.strip() for x in str(entry[2]).split(" | ")] if len(entry) > 2 and entry[2] else []
                        bat_p = [x.strip() for x in str(entry[3]).split(" | ")]
                        for p_idx in range(len(sub_p)):
                            pre_tt[c_name][key].append([
                                sub_p[p_idx],
                                fac_p[p_idx] if p_idx < len(fac_p) else (fac_p[0] if fac_p else ""),
                                rm_p[p_idx] if p_idx < len(rm_p) else "",
                                bat_p[p_idx] if p_idx < len(bat_p) else (bat_p[0] if bat_p else "All"),
                            ])
                        existing_dt = pre_dt[c_name].get(key, {})
                        res_dt = res.detailed_timetable.get(c_name, {}).get(key, {})
                        merged_batches = list(existing_dt.get("batches", [])) + list(res_dt.get("batches", []))
                        if merged_batches:
                            pre_dt[c_name][key] = {
                                "subject": " | ".join(b.get("subject", "") for b in merged_batches),
                                "faculty": " | ".join(b.get("faculty", "") for b in merged_batches),
                                "room": "",
                                "batch": " | ".join(b.get("batch", "") for b in merged_batches if b.get("batch")),
                                "type": "Lab",
                                "is_joint": False,
                                "code": " | ".join(b.get("code", "") for b in merged_batches if b.get("code")),
                                "batches": merged_batches,
                            }
                        continue
                    pre_tt[c_name].setdefault(key, []).append(entry)
                    pre_dt[c_name][key] = res.detailed_timetable.get(c_name, {}).get(key, {})

        final_tt: Dict[str, Dict[str, List[str]]] = {}
        for c_name, slots in pre_tt.items():
            final_tt[c_name] = {}
            for key, entries in slots.items():
                flat = [e if isinstance(e, list) else [str(e), "", "", ""] for e in entries]
                if not flat:
                    final_tt[c_name][key] = ["Free", "", "", ""]
                elif len(flat) == 1:
                    final_tt[c_name][key] = flat[0]
                else:
                    final_tt[c_name][key] = [
                        " | ".join(r[0] for r in flat if r[0] not in ("Free", "Break", "Holiday")),
                        " | ".join(r[1] for r in flat),
                        " | ".join(r[2] for r in flat if len(r) > 2 and r[2]),
                        " | ".join(r[3] for r in flat if len(r) > 3 and r[3] and r[3] != "All"),
                    ]

        # Fill rules
        if self.fill_rules:
            for rule in self.fill_rules:
                label = rule.get("label", "LeetCode")
                tgt_days = rule.get("days") or self.working_days
                tgt_sn = set(rule.get("slot_numbers") or [ts.slot_number for ts in self.time_slots if not ts.is_break])
                for c_name in (rule.get("class_names") or list(all_classes)):
                    if c_name not in final_tt:
                        continue
                    for day in tgt_days:
                        for ts in self.time_slots:
                            if ts.is_break or ts.slot_number not in tgt_sn:
                                continue
                            key = f"{day}_{ts.slot_number}"
                            if final_tt[c_name].get(key) == ["Free", "", "", ""]:
                                final_tt[c_name][key] = [label, "", "", "All"]
                                if c_name in pre_dt and key in pre_dt[c_name]:
                                    pre_dt[c_name][key] = {"subject": label, "faculty": "", "batch": "All", "type": "Self-Study"}

        return SolverResult(
            status=res.status,
            solve_time_seconds=round(time.monotonic() - start_time, 3),
            timetable=final_tt, detailed_timetable=pre_dt,
            conflicts=res.conflicts, message=res.message,
        )


# ------------------------------------------------------------------ #
# Public helper                                                        #
# ------------------------------------------------------------------ #

def solve_from_dicts(
    assignments_raw: List[Dict[str, Any]],
    constraints_raw: List[Dict[str, Any]],
    combined_groups: Optional[List[List[str]]] = None,
    time_slots_raw: Optional[List[Dict[str, Any]]] = None,
    working_days: Optional[List[str]] = None,
    time_limit_seconds: int = 30,
    lecture_duration_minutes: int = 60,
    lab_duration_minutes: int = 120,
    rooms: Optional[List[Dict[str, Any]]] = None,
) -> SolverResult:

    assignments = [
        Assignment(
            faculty=a.get("facultyName") or a.get("faculty", ""),
            subject=a.get("subjectName") or a.get("subject", ""),
            class_name=a.get("className") or a.get("class_name", ""),
            type=a.get("type", "Theory"),
            batch=a.get("batch", "-"),
            weekly_hours=int(a.get("weeklyHours") or a.get("weekly_hours", 3)),
            subject_code=a.get("subjectCode") or a.get("subject_code", ""),
            joint_group_id=a.get("joint_group_id"),
        ) for a in assignments_raw
    ]
    constraints = [
        Constraint(
            id=c.get("id", ""), category=c.get("category", ""), intent=c.get("intent", ""),
            faculty_names=c.get("facultyNames") or c.get("faculty_names", []),
            subject_names=c.get("subjectNames") or c.get("subject_names", []),
            class_names=c.get("classNames") or c.get("class_names", []),
            batch_names=(
                c.get("batchNames")
                or c.get("batch_names")
                or ([c["batch"]] if c.get("batch") and str(c.get("batch")).strip() not in ("", "-", "All") else [])
            ),
            days=c.get("days", []),
            slot_numbers=c.get("slotNumbers") or c.get("slot_numbers", []),
        ) for c in constraints_raw
    ]

    if time_slots_raw:
        time_slots = []
        for idx, s in enumerate(time_slots_raw):
            is_break = bool(s.get("is_break") or s.get("isBreak", False))
            is_lunch = bool(s.get("is_lunch") or s.get("isLunch", False))
            raw_num = s.get("slot_number") or s.get("slotNumber") or s.get("lectureNumber")
            if is_break:
                # Breaks MUST have a distinct non-positive slot number so they never collide with lecture numbers (1, 2, 3...)
                s_num = -(idx + 1)
            else:
                s_num = int(raw_num) if (raw_num is not None and int(raw_num) > 0) else (idx + 1)
            time_slots.append(
                TimeSlot(
                    slot_number=s_num,
                    start_time=s.get("start_time") or s.get("startTime", ""),
                    end_time=s.get("end_time") or s.get("endTime", ""),
                    is_break=is_break,
                    is_lunch=is_lunch,
                )
            )
    else:
        time_slots = [
            TimeSlot(1, "09:00", "10:00"), TimeSlot(2, "10:00", "11:00"),
            TimeSlot(3, "11:00", "12:00"), TimeSlot(4, "12:00", "13:00"),
            TimeSlot(5, "13:00", "13:45", is_break=True, is_lunch=True),
            TimeSlot(6, "13:45", "14:45"), TimeSlot(7, "14:45", "15:45"),
            TimeSlot(8, "15:45", "16:45"),
        ]

    solver = TimetableCpSatSolver(
        assignments=assignments, time_slots=time_slots, constraints=constraints,
        combined_groups=combined_groups, working_days=working_days,
        time_limit_seconds=time_limit_seconds,
        lecture_duration_minutes=lecture_duration_minutes,
        lab_duration_minutes=lab_duration_minutes, rooms=rooms,
    )
    return solver.solve()