"""
ENOSIS Timetable Engine — conflict-free by construction.

Replaces the solve core of ``TimetableCpSatSolver`` (session building, constraint
parsing and the public API stay in ``timetable_cpsat_solver.py``).

What is different from the previous core
----------------------------------------
1. ROOMS ARE INSIDE THE MODEL.  Every session picks real rooms through optional
   intervals + ``AddNoOverlap`` per room.  Rooms used to be assigned greedily *after*
   solving, with invented fallbacks ("Lab 1", "Shared Hall 1"), which could double-book
   or reference rooms that do not exist.
2. NO SILENT PARTIAL RESULTS.  If every session cannot be placed the engine returns
   INFEASIBLE with named root causes — it never reports a partial timetable as success.
3. LOCKS ARE PART OF THE MODEL.  A locked slot is a domain restriction on a session, not
   a greedy pre-placement, so two clashing locks are reported, never silently dropped.
4. FACULTY IDENTITY is canonical ('Dr. A. Kumar' == 'A Kumar'); 'TBA'/'Staff' never clash.
5. INDEPENDENT AUDIT.  The finished grid is re-checked by ``timetable_audit`` (shares no
   code with the model).  A timetable that fails the audit is never returned as success.

Model (all HARD unless noted)
-----------------------------
  x[s,o]      session s starts at option o = (day, first slot)     exactly one per session
  y[s,u,r]    unit u of session s uses room r                      exactly one room per unit
  faculty     at most one session per (teacher, day, slot)
  class       whole-class sessions are exclusive; a lab batch may only overlap other batches
  room        AddNoOverlap over the optional intervals of each room
  labs        contiguous block, no break inside, lab rooms only
  soft        gaps, morning bias, balanced days, home room, parallel lab batches, preferences
"""
from __future__ import annotations

import math
import os
import time
from collections import defaultdict
from typing import Any, Dict, List, Optional, Set, Tuple

from ortools.sat.python import cp_model

from app.services.timetable_audit import audit_timetable, canon_person, is_unassigned

W_GAP_CLASS = 4000
W_GAP_BATCH = 1500
W_LATE_START = 700
W_GAP_FAC = 800
W_SYNC_LAB = 6000
W_HOME_ROOM = 40
W_LAB_PREF = 15
W_SAME_LAB_SUBJECT = 300


def _tracks(subject: str) -> List[str]:
    return [p.strip() for p in subject.split("|") if p.strip()] or [subject]


class _Placement:
    __slots__ = ("sess", "day", "slots", "rooms", "penalty_reasons")

    def __init__(self, sess, day, slots, rooms, reasons):
        self.sess, self.day, self.slots, self.rooms, self.penalty_reasons = sess, day, slots, rooms, reasons


class TimetableEngine:
    def __init__(self, solver):
        self.S = solver
        self.virtual_class_names: List[str] = []
        self.virtual_lab_names: List[str] = []

    # ------------------------------------------------------------------ #
    # public                                                               #
    # ------------------------------------------------------------------ #
    def run(self):
        from app.services.timetable_cpsat_solver import SolverResult, SolverSession

        S = self.S
        t0 = time.monotonic()
        holidays, active = S._parse_constraints()
        days = [d for d in S.working_days if d not in holidays]
        if not days:
            return SolverResult("INFEASIBLE", 0.0, conflicts=["All working days blocked."], message="All days blocked.")

        sessions = S._build_sessions()
        self._all_sessions = list(sessions)
        if not sessions:
            return SolverResult("INFEASIBLE", 0.0, conflicts=["No assignments provided."], message="Assignment list is empty.")

        # ---- locks: bind atomic (day, slot) locks to sessions, leftovers become fixed sessions ----
        fixed_map, extra, lock_problems = self._bind_locks(sessions, active, days)
        sessions = sessions + extra
        lock_problems += self._lock_collisions(sessions, fixed_map)
        soft_cons = [c for c in active if c.intent not in ("fixed", "force")]

        self.tslots = [s for s in S.time_slots if not s.is_break and s.slot_number > 0]
        if not self.tslots:
            self.tslots = [s for s in S.time_slots if s.slot_number > 0]
        self.all_classes = sorted({c for s in sessions for c in s.classes} | {a.class_name for a in S.assignments if a.class_name})
        self._prepare_rooms(sessions)

        options, zero_opt = self._build_options(sessions, soft_cons, fixed_map, days)
        causes = lock_problems + zero_opt + self._capacity_diagnostics(sessions, options, days)

        total = float(S.time_limit_seconds)
        res = None
        if not zero_opt and not lock_problems:
            # Phase 1: pure feasibility — finds a conflict-free timetable fast, or proves none exists.
            p1 = max(10.0, total * 0.6)
            res = self._solve(sessions, options, days, require_all=True, strict_soft=False,
                              time_limit=p1, optimize=False)
            # Phase 2: improve quality (gaps, preferences, spread) starting from that solution.
            if res["status"] in ("OPTIMAL", "FEASIBLE"):
                left = total - (time.monotonic() - t0)
                if left >= 3:
                    hint = {i: (p.day, p.slots[0]) for i, p in res["by_index"].items()}
                    # 2a: find a layout with NO idle period in any class's day (pure feasibility: fast)
                    # the user's own soft rules (e.g. "no theory after lunch") come before compaction:
                    # try gap-free + all of them honoured first, then gap-free alone
                    hard = {"status": "UNKNOWN"}
                    chosen = (False, False)
                    for strict, hg in ((True, True), (True, False), (False, True)):
                        left_a = total - (time.monotonic() - t0)
                        if left_a < 3:
                            break
                        hard = self._solve(sessions, options, days, require_all=True, strict_soft=strict,
                                           time_limit=min(left_a, max(8.0, 0.25 * total)), optimize=False,
                                           hard_gaps=hg, hint=hint)
                        if hard["status"] in ("OPTIMAL", "FEASIBLE"):
                            chosen = (strict, hg)
                            break
                    if hard["status"] in ("OPTIMAL", "FEASIBLE"):
                        res = hard
                        hint = {i: (p.day, p.slots[0]) for i, p in hard["by_index"].items()}
                    left = total - (time.monotonic() - t0)
                    # 2b: polish (preferences, teacher gaps, spread) keeping the gap rule when it was achieved
                    if left >= 3:
                        better = self._solve(sessions, options, days, require_all=True, strict_soft=chosen[0],
                                             time_limit=min(left, min(30.0, max(10.0, 0.25 * total))), optimize=True, hint=hint,
                                             hard_gaps=chosen[1])
                        if better["status"] in ("OPTIMAL", "FEASIBLE"):
                            res = better

        if res is None or res["status"] not in ("OPTIMAL", "FEASIBLE"):
            proven = res is not None and res["status"] == "INFEASIBLE"
            unplaced: List[str] = []
            if not zero_opt and not lock_problems:
                left = max(5.0, min(12.0, total - (time.monotonic() - t0)))
                rel = self._solve(sessions, options, days, require_all=False, strict_soft=False, time_limit=left)
                if rel["status"] in ("OPTIMAL", "FEASIBLE"):
                    unplaced = rel["unplaced"]
            grouped: Dict[str, int] = defaultdict(int)
            for u in unplaced:
                grouped[u.split(" (faculty")[0].split("h of ", 1)[-1]] += int(u.split("h of")[0] or 1)
            notes = list(causes)
            if not causes and unplaced:
                notes.append("Most constrained sessions the solver could not fit (a hint, not an exhaustive list):")
                notes += [f"  {k}: {v}h unplaced" for k, v in sorted(grouped.items(), key=lambda kv: -kv[1])[:12]]
            if not notes:
                notes = ["The solver could not find a schedule satisfying all hard rules."]
            status = "INFEASIBLE" if (proven or causes) else "TIMEOUT"
            if status == "INFEASIBLE":
                msg = "No conflict-free timetable exists for this input. "
            else:
                msg = ("Time limit reached before a complete conflict-free timetable was found. The input is "
                       "very tight: raise the time limit or relax rules. ")
            msg += "See conflicts for the exact cause."
            return SolverResult(status, round(time.monotonic() - t0, 3), conflicts=notes, message=msg)

        # ---- build outputs + independent audit ----
        placements: List[_Placement] = res["placements"]
        self._assign_virtual_rooms(placements)
        tt, dt, rel_notes = self._render(placements, holidays)
        self._apply_fill_rules(tt, dt)

        rooms_for_audit = [{"name": r["name"], "type": r["type"]} for r in S.rooms]
        rooms_for_audit += [{"name": n, "type": "lecture"} for n in self.virtual_class_names]
        rooms_for_audit += [{"name": n, "type": "lab"} for n in self.virtual_lab_names]
        ok, violations = audit_timetable(
            dt,
            break_slots={s.slot_number for s in S.time_slots if s.is_break},
            holidays=holidays,
            rooms=rooms_for_audit,
            assignments=self._expected_assignments(),
            check_hours=True,
        )
        if not ok:
            return SolverResult(
                "ERROR", round(time.monotonic() - t0, 3), conflicts=violations[:50],
                message="Internal consistency check failed; timetable withheld. Please report this.",
            )

        n = len(sessions)
        msg = (f"Timetable generated! {n}/{n} sessions scheduled; verified conflict-free "
               f"(faculty, rooms, classes, breaks).")
        return SolverResult(
            status=res["status"], solve_time_seconds=round(time.monotonic() - t0, 3),
            timetable=tt, detailed_timetable=dt, conflicts=rel_notes, message=msg,
        )

    # ------------------------------------------------------------------ #
    # locks                                                                #
    # ------------------------------------------------------------------ #
    def _strict_match(self, pattern: str, target: str) -> bool:
        p, t = canon_person(pattern) or pattern.lower().strip(), canon_person(target) or target.lower().strip()
        return bool(p and t and (p == t or p in t or t in p))

    def _norm_day(self, d, days):
        """Normalise a day value to the canonical string used in ``days``.

        Lock / availability constraints sometimes arrive with integer days
        (a 0-based or 1-based index into ``working_days``) while the engine works
        with the day *strings* from ``working_days``.  A bare ``d in days`` then
        fails for every integer day and the whole lock is silently dropped, and
        ``atoms.sort`` over mixed int/str days raises ``TypeError``.  This maps
        any of {the string itself, an int index (interpreted per
        ``solver.day_index_base``), a prefix/abbreviation} to the
        matching canonical day string, or ``None`` when nothing matches.
        """
        if d in days:
            return d
        wd = self.S.working_days
        if isinstance(d, bool):  # bool is a subclass of int — never a real day
            return None
        if isinstance(d, int):
            # Integer days are ambiguous (0-based vs 1-based) and guessing wrong
            # silently places a lock on the WRONG day.  Resolve the convention
            # explicitly via ``solver.day_index_base``: 0 = Monday is
            # working_days[0] (the Python/natural default); 1 = Monday is
            # working_days[1] (ISO-style, Monday=1).  If locks land on the wrong
            # day, set day_index_base = 1 on the solver (or, better, normalise
            # days to strings in the solver's _parse_constraints).
            base = int(getattr(self.S, "day_index_base", 0) or 0)
            idx = d - base
            if 0 <= idx < len(wd) and wd[idx] in days:
                return wd[idx]
        ds = str(d).strip().lower()
        for w in wd:
            if w in days:
                wl = str(w).strip().lower()
                if wl and (wl == ds or wl.startswith(ds) or ds.startswith(wl)):
                    return w
        return None

    def _bind_locks(self, sessions, active, days):
        from app.services.timetable_cpsat_solver import Constraint, SolverSession

        S = self.S
        atoms: List[Constraint] = []
        for c in active:
            if c.intent not in ("fixed", "force"):
                continue
            c_days = [nd for nd in (self._norm_day(d, days) for d in (c.days or days)) if nd is not None]
            c_slots = c.slot_numbers
            if not c_slots:
                continue
            for d in c_days:
                for sn in c_slots:
                    atoms.append(Constraint(id=c.id, category=c.category, intent="fixed",
                                            faculty_names=c.faculty_names, subject_names=c.subject_names,
                                            class_names=c.class_names, days=[d], slot_numbers=[sn]))
        atoms.sort(key=lambda a: (a.days[0], a.slot_numbers[0]))

        fixed_map: Dict[str, Tuple[str, int]] = {}
        extra: List[Any] = []
        problems: List[str] = []
        bound: Set[str] = set()
        n_extra = 0

        def sess_matches(a: Constraint, s) -> bool:
            if a.subject_names and not any(self._strict_match(sn, p) for sn in a.subject_names for p in _tracks(s.subject)):
                return False
            if a.class_names and not any(S._class_match(cn, cl) for cn in a.class_names for cl in s.classes):
                return False
            if a.faculty_names and not any(self._strict_match(fn, fp) for fn in a.faculty_names for fp in s.faculty.split("|")):
                return False
            return bool(a.subject_names)

        for a in atoms:
            # one session per distinct class-tuple that this lock names
            groups: Dict[Tuple[str, ...], Any] = {}
            for s in sessions:
                if s.session_id in bound or not sess_matches(a, s):
                    continue
                groups.setdefault(tuple(sorted(s.classes)), s)
            for s in groups.values():
                fixed_map[s.session_id] = (a.days[0], a.slot_numbers[0])
                bound.add(s.session_id)
            if groups:
                continue
            # anchor a stand-alone fixed activity (Library, Sports ...) on each named class
            targets = [c for c in self.all_classes_pre(sessions) if not a.class_names or any(S._class_match(cn, c) for cn in a.class_names)]
            for cls in targets:
                n_extra += 1
                sid = f"lock_{n_extra}"
                fac = a.faculty_names[0] if a.faculty_names else ""
                subj = a.subject_names[0] if a.subject_names else "Locked Subject"
                ex = SolverSession(session_id=sid, faculty=fac, subject=subj, subject_code="", type="Theory",
                                   batch="-", classes=[cls], duration=1, session_index=0)
                extra.append(ex)
                fixed_map[sid] = (a.days[0], a.slot_numbers[0])
        return fixed_map, extra, problems

    def _lock_collisions(self, sessions, fixed_map) -> List[str]:
        by_id = {s.session_id: s for s in sessions}
        fac_at: Dict[Tuple[str, str, int], List[Any]] = defaultdict(list)
        cls_at: Dict[Tuple[str, str, int], List[Any]] = defaultdict(list)
        for sid, (day, sl) in fixed_map.items():
            s = by_id.get(sid)
            if not s:
                continue
            for f in {canon_person(p) for p in s.faculty.split("|") if p.strip() and not is_unassigned(p)}:
                fac_at[(f, day, sl)].append(s)
            if s.type != "Lab" or s.batch in ("-", "All", ""):
                for c in s.classes:
                    cls_at[(c, day, sl)].append(s)
        out: List[str] = []
        for (f, day, sl), ss in fac_at.items():
            if len(ss) > 1:
                what = "; ".join(f"'{x.subject}' ({', '.join(x.classes)})" for x in ss)
                out.append(f"Locked-slot conflict: teacher '{ss[0].faculty}' is locked into {len(ss)} sessions at {day} slot {sl}: {what}. Move one lock.")
        for (c, day, sl), ss in cls_at.items():
            if len(ss) > 1:
                what = "; ".join(f"'{x.subject}'" for x in ss)
                out.append(f"Locked-slot conflict: class {c} is locked into {len(ss)} subjects at {day} slot {sl}: {what}. Move one lock.")
        return out

    def all_classes_pre(self, sessions):
        return sorted({c for s in sessions for c in s.classes} | {a.class_name for a in self.S.assignments if a.class_name})

    # ------------------------------------------------------------------ #
    # rooms                                                                #
    # ------------------------------------------------------------------ #
    def _prepare_rooms(self, sessions):
        S = self.S
        self.real_class = [r for r in S.classrooms if r.get("name")]
        self.real_lab = [r for r in S.labs_pool if r.get("name")]
        strengths = getattr(S, "class_strengths", {}) or {}
        self.strength = {c: int(strengths.get(c, 0) or 0) for c in self.all_classes}
        # Home classroom: every class gets ONE dedicated real classroom where its
        # own lectures are held. An explicit map (home_rooms) wins; the rest are
        # matched by capacity (largest class -> largest room) so nobody is squeezed
        # into a room that is too small. Classes beyond the number of rooms have
        # no home and use any free room.
        names = {r["name"]: r for r in self.real_class}
        self.home: Dict[str, str] = {}
        taken: Set[str] = set()
        for c, rn in (getattr(S, "home_rooms_hint", {}) or {}).items():
            cls = next((x for x in self.all_classes if canon_person(x) == canon_person(c)), None)
            if cls and rn in names and rn not in taken:
                self.home[cls] = rn
                taken.add(rn)
        # best fit: the smallest classroom that still holds the class, so the big
        # halls stay free for combined (cohort / institute level) lectures
        rest_cls = sorted((c for c in self.all_classes if c not in self.home),
                          key=lambda c: (-self.strength.get(c, 0), c))
        pool = sorted((r for r in self.real_class if r["name"] not in taken),
                      key=lambda r: (int(r.get("capacity", 0) or 0), r["name"]))
        for c in rest_cls:
            need = self.strength.get(c, 0)
            fit = next((r for r in pool if int(r.get("capacity", 0) or 0) >= need), pool[-1] if pool else None)
            if fit is None:
                break
            self.home[c] = fit["name"]
            pool.remove(fit)

    def _eligible_rooms(self, sess) -> Tuple[int, str, List[dict]]:
        """(units, kind, rooms) — rooms is [] when the type is virtual (unbounded)."""
        if sess.type == "Lab":
            kind, pool = "lab", self.real_lab
            units = 1
        else:
            kind, pool = "class", self.real_class
            units = len(_tracks(sess.subject)) if " | " in sess.subject else 1
        if not pool:
            return units, kind, []
        need = 0 if kind == "lab" else sum(self.strength.get(c, 0) for c in sess.classes)  # lab batches are smaller than the class
        if units > 1:
            need = math.ceil(need / units)
        elig = [r for r in pool if int(r.get("capacity", 0) or 0) >= need] if need else list(pool)
        # single-class theory is held in the class's own home room (hard). Joint,
        # elective and lab sessions are the only ones that move.
        if kind == "class" and units == 1 and len(sess.classes) == 1:
            hr = self.home.get(sess.classes[0])
            if hr and any(r["name"] == hr for r in pool):
                elig = [r for r in pool if r["name"] == hr]
        return units, kind, elig

    def _assign_virtual_rooms(self, placements: List[_Placement]):
        """Virtual rooms (a type with no configured rooms) -> first-fit by start time; fresh names => never clash."""
        busy: Dict[Tuple[str, str, int], bool] = {}
        vc: List[str] = []
        vl: List[str] = []
        home_virtual: Dict[str, str] = {}
        for i, c in enumerate(self.all_classes):
            if not self.real_class:
                home_virtual[c] = f"Room {101 + i}"

        def pick(pool: List[str], prefix: str, base: int, day, slots, preferred=None, taken=()):
            cands = ([preferred] if preferred else []) + pool
            for n in cands:
                if n and n not in taken and all((n, day, s) not in busy for s in slots):
                    return n
            k = len(pool)
            while True:
                n = f"{prefix} {base + k}" if prefix == "Room" else f"{prefix} {k + 1}"
                k += 1
                if n not in pool:
                    pool.append(n)
                if n not in taken and all((n, day, s) not in busy for s in slots):
                    return n

        for p in sorted(placements, key=lambda p: (p.day, p.slots[0])):
            for u, r in enumerate(p.rooms):
                if r is not None:
                    continue
                if p.sess.type == "Lab":
                    n = pick(vl, "Lab", 0, p.day, p.slots)
                    self.virtual_lab_names = vl
                else:
                    pref = home_virtual.get(p.sess.classes[0]) if len(p.sess.classes) == 1 and u == 0 and not (" | " in p.sess.subject) else None
                    n = pick(vc, "Room", 101 + len(self.all_classes), p.day, p.slots, preferred=pref, taken=[x for x in p.rooms if x])
                    self.virtual_class_names = vc
                p.rooms[u] = n
                for s in p.slots:
                    busy[(n, p.day, s)] = True
            for n in p.rooms:
                for s in p.slots:
                    busy[(n, p.day, s)] = True
        for n in home_virtual.values():
            if n not in self.virtual_class_names:
                self.virtual_class_names.append(n)

    # ------------------------------------------------------------------ #
    # options                                                              #
    # ------------------------------------------------------------------ #
    def _build_options(self, sessions, soft_cons, fixed_map, days):
        from app.services.timetable_cpsat_solver import SessionOption

        S = self.S
        pos = {s.slot_number: i for i, s in enumerate(S.time_slots)}
        self.pos = pos
        options: List[list] = []
        problems: List[str] = []
        self.strict_cache: Dict[bool, list] = {}

        for sess in sessions:
            d = sess.duration
            opts = []
            lock = fixed_map.get(sess.session_id)
            for day in days:
                if lock and lock[0] != day:
                    continue
                for i in range(len(self.tslots) - d + 1):
                    block = self.tslots[i:i + d]
                    slots = [b.slot_number for b in block]
                    if d > 1:
                        if any(pos[slots[k + 1]] != pos[slots[k]] + 1 for k in range(d - 1)):
                            continue
                        if not S._is_contiguous_block(block):
                            continue
                    if lock and lock[1] not in slots:
                        continue
                    pen, reasons, hard_block, strict_block = self._eval(sess, soft_cons, day, slots)
                    if hard_block:
                        continue
                    opts.append((SessionOption(day=day, start_slot=slots[0], slots=slots,
                                               penalty=pen, penalty_reasons=reasons), strict_block))
            if not opts:
                why = f"locked to {lock[0]} slot {lock[1]}" if lock else "its hard constraints/availability"
                problems.append(
                    f"No valid time exists for '{sess.subject}' ({sess.type}, classes={sess.classes}, "
                    f"faculty='{sess.faculty}'): {why} leave no usable slot.")
            options.append(opts)
        return options, problems

    def _eval(self, sess, cons, day, slots):
        """Return (penalty, reasons, hard_block, strict_block).  strict_block = soft rule that
        stage-1 (strict) treats as hard."""
        S = self.S
        pen, reasons, hard_block, strict_block = 0, [], False, False
        for con in cons:
            is_hard = S._is_hard_constraint(con)
            if con.intent == "no_theory_after_lunch" and sess.type == "Theory":
                after = (any(sn in con.slot_numbers for sn in slots) if con.slot_numbers
                         else (S.first_lunch_slot is not None and any(sn >= S.first_lunch_slot for sn in slots)))
                if after:
                    if is_hard:
                        return 0, [], True, False
                    pen += 800
                    reasons.append("Theory after lunch")
                    strict_block = True
                continue
            if con.intent == "avoid_first_period":
                # Global soft rule (like no_theory_after_lunch): checked BEFORE
                # _con_matches so an entity-less "avoid first period" still applies
                # to every session.  Without this the engine silently dropped the
                # intent (it matched neither the 'avoid'/'blacklist' nor the
                # 'whitelist'/'preferred' branch).  (#3 engine side.)
                if self.tslots and slots and slots[0] == self.tslots[0].slot_number:
                    if is_hard:
                        return 0, [], True, False
                    pen += 1500
                    reasons.append("First period")
                    strict_block = True
                continue
            if con.intent == "avoid_last_period":
                if self.tslots and slots and slots[-1] == self.tslots[-1].slot_number:
                    if is_hard:
                        return 0, [], True, False
                    pen += 1500
                    reasons.append("Last period")
                    strict_block = True
                continue
            if not self._con_matches(con, sess):
                continue
            day_ok = not con.days or any(S._string_match(dd, day) for dd in con.days)
            slot_ok = not con.slot_numbers or any(sn in con.slot_numbers for sn in slots)
            if con.intent in ("avoid", "blacklist"):
                if day_ok and slot_ok:
                    if is_hard:
                        return 0, [], True, False
                    pen += 2000
                    reasons.append(f"Preference: avoid {day} {slots}")
                    strict_block = True
            elif con.intent in ("whitelist", "preferred"):
                if (con.days and not day_ok) or (con.slot_numbers and not slot_ok):
                    if is_hard:
                        return 0, [], True, False
                    pen += 1500
                    reasons.append(f"Preference: outside preferred {day} {slots}")
                    strict_block = True
        return pen, reasons, hard_block, strict_block

    def _con_matches(self, con, sess) -> bool:
        S = self.S
        has = False
        if con.faculty_names:
            has = True
            if not any(self._strict_match(fn, fp) for fn in con.faculty_names for fp in sess.faculty.split("|")):
                return False
        if con.subject_names:
            has = True
            if not any(self._strict_match(sn, p) for sn in con.subject_names for p in _tracks(sess.subject)):
                return False
        if con.class_names:
            has = True
            if not any(S._class_match(cn, cl) for cn in con.class_names for cl in sess.classes):
                return False
        if not has and not con.days and not con.slot_numbers:
            return False
        return True

    # ------------------------------------------------------------------ #
    # diagnostics                                                          #
    # ------------------------------------------------------------------ #
    def _capacity_diagnostics(self, sessions, options, days) -> List[str]:
        S = self.S
        out: List[str] = []
        cap = len(days) * len(self.tslots)
        cls_whole: Dict[str, int] = defaultdict(int)
        cls_batch: Dict[str, Dict[str, int]] = defaultdict(lambda: defaultdict(int))
        fac_load: Dict[str, int] = defaultdict(int)
        fac_name: Dict[str, str] = {}
        for s in sessions:
            whole = s.type != "Lab" or s.batch in ("-", "All", "")
            for c in s.classes:
                if whole:
                    cls_whole[c] += s.duration
                else:
                    cls_batch[c][s.batch] += s.duration
            for f in {canon_person(p): p.strip() for p in s.faculty.split("|")}.items():
                if not is_unassigned(f[1]):
                    fac_load[f[0]] += s.duration
                    fac_name[f[0]] = f[1]
        for c in self.all_classes:
            need = cls_whole.get(c, 0) + (max(cls_batch[c].values()) if cls_batch.get(c) else 0)
            if need > cap:
                out.append(f"Class {c} needs at least {need} periods/week but only {cap} exist "
                           f"({len(days)} days x {len(self.tslots)} teaching periods). Reduce weekly hours or add periods/days.")
        for f, load in fac_load.items():
            blocked = self._faculty_blocked(f, days)
            if load > cap - blocked:
                out.append(f"Faculty '{fac_name[f]}' is assigned {load} periods/week but only {cap - blocked} are available"
                           + (f" ({blocked} blocked by unavailability)" if blocked else "") + ". Reassign some of their load.")
        for kind, pool, label in (("lab", self.real_lab, "lab"), ("class", self.real_class, "classroom")):
            if not pool:
                continue
            demand = 0
            for s, opts in zip(sessions, options):
                units, k, _ = self._eligible_rooms(s)
                if k == kind:
                    demand += s.duration * units
            if demand > len(pool) * cap:
                out.append(f"Room shortage: {demand} {label}-periods/week are needed but {len(pool)} {label}(s) provide only {len(pool) * cap}. Add {label}s.")
        for s, opts in zip(sessions, options):
            _, kind, elig = self._eligible_rooms(s)
            pool = self.real_lab if kind == "lab" else self.real_class
            if pool and not elig:
                out.append(f"No {kind} room is large enough for '{s.subject}' ({s.classes}).")
        return out

    def _faculty_blocked(self, fkey: str, days) -> int:
        S = self.S
        blocked: Set[Tuple[str, int]] = set()
        for con in S.constraints:
            if S._intent_from_raw(con.intent, con.category) != "avoid" or not S._is_hard_constraint(con):
                continue
            if con.subject_names or con.class_names or not con.faculty_names:
                continue
            if not any(self._strict_match(fn, fkey) for fn in con.faculty_names):
                continue
            for d in (con.days or days):
                nd = self._norm_day(d, days)
                if nd is None:
                    continue
                for ts in self.tslots:
                    if not con.slot_numbers or ts.slot_number in con.slot_numbers:
                        blocked.add((nd, ts.slot_number))
        return len(blocked)

    # ------------------------------------------------------------------ #
    # CP-SAT                                                               #
    # ------------------------------------------------------------------ #
    def _solve(self, sessions, options_all, days, *, require_all, strict_soft, time_limit, optimize=True, hint=None, hard_gaps=False):
        S = self.S
        P = len(S.time_slots)
        day_idx = {d: i for i, d in enumerate(days)}
        model = cp_model.CpModel()

        # strict stage treats soft preferences as hard
        options = []
        for opts in options_all:
            options.append([o for (o, sb) in opts if not (strict_soft and sb)])

        X: List[List[Any]] = []
        sched: List[Any] = []
        for i, (s, opts) in enumerate(zip(sessions, options)):
            row = [model.NewBoolVar(f"x{i}_{j}") for j in range(len(opts))]
            X.append(row)
            if require_all:
                if not row:
                    return {"status": "INFEASIBLE", "placements": [], "unplaced": []}
                model.Add(sum(row) == 1)
                sched.append(None)
            else:
                sv = model.NewBoolVar(f"sched{i}")
                sched.append(sv)
                if row:
                    model.Add(sum(row) == sv)
                else:
                    model.Add(sv == 0)

        # ---- faculty ----
        fac_at: Dict[Tuple[str, str, int], List] = defaultdict(list)
        sess_fac: List[List[str]] = []
        for i, (s, opts) in enumerate(zip(sessions, options)):
            fk = sorted({canon_person(p) for p in s.faculty.split("|") if p.strip() and not is_unassigned(p)})
            sess_fac.append(fk)
            for j, o in enumerate(opts):
                for f in fk:
                    for sl in o.slots:
                        fac_at[(f, o.day, sl)].append(X[i][j])
        for vl in fac_at.values():
            if len(vl) > 1:
                model.AddAtMostOne(vl)

        # ---- classes / batches ----
        whole_at: Dict[Tuple[str, str, int], List] = defaultdict(list)
        batch_at: Dict[Tuple[str, str, int, str], List] = defaultdict(list)
        any_at: Dict[Tuple[str, str, int], List] = defaultdict(list)
        for i, (s, opts) in enumerate(zip(sessions, options)):
            whole = s.type == "Theory" or s.batch in ("-", "All", "")
            for j, o in enumerate(opts):
                for c in s.classes:
                    for sl in o.slots:
                        any_at[(c, o.day, sl)].append(X[i][j])
                        if whole:
                            whole_at[(c, o.day, sl)].append(X[i][j])
                        else:
                            batch_at[(c, o.day, sl, s.batch)].append(X[i][j])
        for vl in whole_at.values():
            if len(vl) > 1:
                model.AddAtMostOne(vl)
        for (c, d, sl, b), bl in batch_at.items():
            comb = whole_at.get((c, d, sl), []) + bl
            if len(comb) > 1:
                model.AddAtMostOne(comb)

        # ---- same theory subject: at most ceil(n/days) per class-day ----
        grp: Dict[Tuple[str, str], List[int]] = defaultdict(list)
        for i, s in enumerate(sessions):
            if s.type == "Theory":
                for c in s.classes:
                    grp[(c, s.subject)].append(i)
        for (c, subj), idxs in grp.items():
            cap = max(1, math.ceil(len(idxs) / max(1, len(days))))
            for d in days:
                vl = [X[i][j] for i in idxs for j, o in enumerate(options[i]) if o.day == d]
                if len(vl) > cap:
                    model.Add(sum(vl) <= cap)

        pen: List[Any] = []
        rew: List[Any] = []

        # ---- rooms (real) ----
        start_var: Dict[int, Any] = {}
        room_iv: Dict[str, List[Any]] = defaultdict(list)
        room_prefs: List[Any] = []
        lab_pref = self._lab_prefs(sessions)
        Y: Dict[Tuple[int, int, str], Any] = {}
        for i, (s, opts) in enumerate(zip(sessions, options)):
            units, kind, elig = self._eligible_rooms(s)
            if not elig or not opts:
                continue
            tvals = {day_idx[o.day] * P + self.pos[o.slots[0]] for o in opts}
            dom_vals = sorted(tvals | ({0} if not require_all else set()))
            st = model.NewIntVarFromDomain(cp_model.Domain.FromValues(dom_vals), f"st{i}")
            model.Add(st == sum(X[i][j] * (day_idx[o.day] * P + self.pos[o.slots[0]]) for j, o in enumerate(opts)))
            start_var[i] = st
            for u in range(units):
                ys = []
                for r in elig:
                    rn = r["name"]
                    y = model.NewBoolVar(f"y{i}_{u}_{rn}")
                    Y[(i, u, rn)] = y
                    ys.append(y)
                    room_iv[rn].append(model.NewOptionalFixedSizeIntervalVar(st, s.duration, y, f"iv{i}_{u}_{rn}"))
                    if kind == "class" and len(s.classes) == 1 and units == 1 and self.home.get(s.classes[0]) == rn:
                        room_prefs.append(y * W_HOME_ROOM)
                    if kind == "lab" and rn in lab_pref.get(s.subject, ()):
                        room_prefs.append(y * W_LAB_PREF)
                if require_all:
                    model.Add(sum(ys) == 1)
                else:
                    model.Add(sum(ys) == sched[i])
        for rn, ivs in room_iv.items():
            if len(ivs) > 1:
                model.AddNoOverlap(ivs)
        if optimize:
            rew += room_prefs

        if optimize or hard_gaps:
            # ---- objective: preferences, morning bias, spread ----
            for i, opts in enumerate(options):
                for j, o in enumerate(opts):
                    rew.append(X[i][j] * max(1, 10 - o.start_slot))
                    if o.penalty:
                        pen.append(X[i][j] * o.penalty)
            if not require_all:
                for sv in sched:
                    rew.append(sv * 1_000_000)

            nd = max(1, len(days))
            per_class_total: Dict[str, int] = defaultdict(int)
            for s in sessions:
                for c in s.classes:
                    per_class_total[c] += 1
            cd: Dict[Tuple[str, str], List] = defaultdict(list)
            for i, (s, opts) in enumerate(zip(sessions, options)):
                for j, o in enumerate(opts):
                    for c in s.classes:
                        cd[(c, o.day)].append(X[i][j])
            for c, tot in per_class_total.items():
                max_d = max(3, math.ceil(tot / nd) + 2)
                for d in days:
                    vl = cd.get((c, d), [])
                    if len(vl) > max_d:
                        ex = model.NewIntVar(0, len(vl), f"ex_{c}_{d}")
                        model.Add(sum(vl) - max_d <= ex)
                        pen.append(ex * 200)

            # ---- parallel lab batches reward / same-lab-subject discouragement ----
            lab_slot_b: Dict[Tuple[str, str, int], Dict[str, List]] = defaultdict(lambda: defaultdict(list))
            same_subj: Dict[Tuple[str, str, int, str], List] = defaultdict(list)
            for i, (s, opts) in enumerate(zip(sessions, options)):
                if s.type == "Lab" and s.batch not in ("-", "All", ""):
                    for j, o in enumerate(opts):
                        for c in s.classes:
                            for sl in o.slots:
                                lab_slot_b[(c, o.day, sl)][s.batch].append(X[i][j])
                                same_subj[(c, o.day, sl, s.subject)].append(X[i][j])
            k = 0
            for key, bm in lab_slot_b.items():
                if len(bm) > 1:
                    names = sorted(bm)
                    for a, b in zip(names, names[1:]):
                        sv = model.NewBoolVar(f"sync{k}")
                        k += 1
                        model.Add(sum(bm[a]) >= sv)
                        model.Add(sum(bm[b]) >= sv)
                        rew.append(sv * W_SYNC_LAB)
            for vl in same_subj.values():
                if len(vl) > 1:
                    ex = model.NewBoolVar(f"samelab{k}")
                    k += 1
                    model.Add(sum(vl) - 1 <= ex * len(vl))
                    pen.append(ex * W_SAME_LAB_SUBJECT)

            # ---- gap minimisation (prefix/suffix OR: linear in slots) ----
            order = [t.slot_number for t in self.tslots]

            hard = hard_gaps

            def gaps(users: Dict[Any, Dict[Tuple[str, int], List]], weight: int, tag: str):
                for u, by in users.items():
                    for d in days:
                        act = []
                        for sl in order:
                            vl = by.get((d, sl))
                            if vl:
                                a = model.NewBoolVar(f"{tag}_{abs(hash(u)) % 10**7}_{d}_{sl}")
                                model.AddMaxEquality(a, vl)
                                act.append((sl, a))
                            else:
                                act.append((sl, None))
                        n = len(act)
                        pre = [None] * n
                        post = [None] * n
                        for ii in range(1, n):
                            if act[ii - 1][1] is not None or pre[ii - 1] is not None:
                                p = model.NewBoolVar("")
                                if act[ii - 1][1] is not None:
                                    model.Add(p >= act[ii - 1][1])
                                if pre[ii - 1] is not None:
                                    model.Add(p >= pre[ii - 1])
                                pre[ii] = p
                        for ii in range(n - 2, -1, -1):
                            if act[ii + 1][1] is not None or post[ii + 1] is not None:
                                q = model.NewBoolVar("")
                                if act[ii + 1][1] is not None:
                                    model.Add(q >= act[ii + 1][1])
                                if post[ii + 1] is not None:
                                    model.Add(q >= post[ii + 1])
                                post[ii] = q
                        if tag == "ca" and n > 1 and post[0] is not None:
                            # a class day should start with the first period, not leave students waiting
                            late = model.NewBoolVar("")
                            if act[0][1] is not None:
                                model.Add(late >= post[0] - act[0][1])
                            else:
                                model.Add(late >= post[0])
                            pen.append(late * W_LATE_START)
                        for ii in range(1, n - 1):
                            if pre[ii] is None or post[ii] is None:
                                continue
                            g = model.NewBoolVar("")
                            a = act[ii][1]
                            if a is not None:
                                model.Add(g >= pre[ii] + post[ii] - a - 1)
                            else:
                                model.Add(g >= pre[ii] + post[ii] - 1)
                            if hard and weight >= W_GAP_CLASS:
                                model.Add(g == 0)       # no idle period inside a class's day
                            else:
                                pen.append(g * weight)

            cls_users: Dict[str, Dict[Tuple[str, int], List]] = defaultdict(lambda: defaultdict(list))
            for (c, d, sl), vl in any_at.items():
                cls_users[c][(d, sl)] = vl
            gaps(cls_users, W_GAP_CLASS, "ca")
            # a batch of a class should not sit idle between two of its own sessions either
            bat_users: Dict[Tuple[str, str], Dict[Tuple[str, int], List]] = defaultdict(lambda: defaultdict(list))
            for (c, d, sl, b), bl in batch_at.items():
                bat_users[(c, b)][(d, sl)] = list(bl) + list(whole_at.get((c, d, sl), []))
            # whole-class sessions also occupy every batch: add them on slots where this batch has none
            for (c, b), by in bat_users.items():
                for (cc, d, sl), wl in whole_at.items():
                    if cc == c and (d, sl) not in by:
                        by[(d, sl)] = list(wl)
            gaps(bat_users, W_GAP_BATCH, "ba")
            fac_users: Dict[str, Dict[Tuple[str, int], List]] = defaultdict(lambda: defaultdict(list))
            for (f, d, sl), vl in fac_at.items():
                fac_users[f][(d, sl)] = vl
            gaps(fac_users, W_GAP_FAC, "fa")

        if optimize:
            model.Maximize(sum(rew) - sum(pen))
        if hint:
            for i, row in enumerate(X):
                key = hint.get(i)
                for j, o in enumerate(options[i]):
                    model.AddHint(row[j], 1 if (key and (o.day, o.slots[0]) == key) else 0)

        solver = cp_model.CpSolver()
        solver.parameters.max_time_in_seconds = float(time_limit)
        solver.parameters.num_search_workers = max(1, min(8, os.cpu_count() or 4))
        solver.parameters.random_seed = 42
        # model is large but structurally simple: skip the expensive probing/symmetry presolve
        solver.parameters.cp_model_probing_level = 0
        solver.parameters.symmetry_level = 0
        solver.parameters.log_search_progress = bool(os.environ.get("ENOSIS_TT_LOG"))
        sc = solver.Solve(model)
        name = {cp_model.OPTIMAL: "OPTIMAL", cp_model.FEASIBLE: "FEASIBLE", cp_model.INFEASIBLE: "INFEASIBLE"}.get(sc, "UNKNOWN")
        if name not in ("OPTIMAL", "FEASIBLE"):
            return {"status": name, "placements": [], "unplaced": []}

        placements: List[_Placement] = []
        by_index: Dict[int, _Placement] = {}
        unplaced: List[str] = []
        for i, (s, opts) in enumerate(zip(sessions, options)):
            chosen = None
            for j, o in enumerate(opts):
                if solver.Value(X[i][j]):
                    chosen = o
                    break
            if chosen is None:
                unplaced.append(f"{s.duration}h of '{s.subject}' for {s.classes} (faculty {s.faculty})")
                continue
            units, kind, elig = self._eligible_rooms(s)
            rooms: List[Optional[str]] = []
            for u in range(units):
                rn = None
                if elig:
                    for r in elig:
                        if solver.Value(Y[(i, u, r["name"])]):
                            rn = r["name"]
                            break
                rooms.append(rn)
            pl = _Placement(s, chosen.day, chosen.slots, rooms, chosen.penalty_reasons)
            placements.append(pl)
            by_index[i] = pl
        # status OPTIMAL only if proven and strict (no preference violated)
        if name == "OPTIMAL" and any(p.penalty_reasons for p in placements):
            name = "FEASIBLE"
        return {"status": name, "placements": placements, "unplaced": unplaced, "by_index": by_index}

    def _expected_assignments(self) -> List[dict]:
        """What the timetable must contain, derived from the sessions the (regrouped) data
        produced - lab blocks per batch-group, per-track elective hours - for the auditor's
        HOURS check. Theory/elective sessions count per class, labs per (class, batch)."""
        want: Dict[tuple, int] = defaultdict(int)
        for s in self._all_sessions:
            if s.type == "Lab":
                for c in s.classes:
                    want[(c, s.subject, "Lab", s.batch)] += s.duration
            elif " | " in s.subject:
                for c in s.classes:
                    for t in _tracks(s.subject):
                        want[(c, t, "Theory", "-")] += s.duration
            else:
                for c in s.classes:
                    want[(c, s.subject, "Theory", "-")] += s.duration
        return [{"className": c, "subject": sub, "type": ty, "batch": b, "weeklyHours": h}
                for (c, sub, ty, b), h in want.items()]

    def _lab_prefs(self, sessions) -> Dict[str, Tuple[str, ...]]:
        """Soft: each lab subject prefers up to 2 dedicated labs (keeps a subject in 'its' lab)."""
        prefs: Dict[str, Tuple[str, ...]] = {}
        subs = sorted({s.subject for s in sessions if s.type == "Lab"})
        n = len(self.real_lab)
        for idx, sub in enumerate(subs):
            if n:
                a = self.real_lab[(idx * 2) % n]["name"]
                b = self.real_lab[(idx * 2 + 1) % n]["name"]
                prefs[sub] = (a, b)
        return prefs

    # ------------------------------------------------------------------ #
    # rendering (same shapes the Flutter UI / publish() already consume)   #
    # ------------------------------------------------------------------ #
    def _render(self, placements: List[_Placement], holidays: Set[str]):
        S = self.S
        classes = set(self.all_classes)
        for g in S.combined_groups:
            classes.update(g)
        rtt: Dict[str, Dict[str, list]] = {c: {} for c in classes}
        rdt: Dict[str, Dict[str, Any]] = {c: {} for c in classes}
        for c in classes:
            for day in S.working_days:
                for ts in S.time_slots:
                    key = f"{day}_{ts.slot_number}"
                    if day in holidays:
                        rtt[c][key] = [["Holiday", "", "", ""]]
                        rdt[c][key] = {"subject": "Holiday", "faculty": "", "batch": "", "type": "Holiday"}
                    elif ts.is_break:
                        rtt[c][key] = [["Break", "", "", ""]]
                        rdt[c][key] = {"subject": "Break", "faculty": "", "batch": "", "type": "Break"}
                    else:
                        rtt[c][key] = []
                        rdt[c][key] = {"subject": "Free", "faculty": "", "batch": "", "type": "Free"}

        notes: List[str] = []
        for p in placements:
            s = p.sess
            bl = "All" if s.type == "Theory" else (s.batch or "Batch 1")
            multi = " | " in s.subject
            rm = " | ".join(r or "" for r in p.rooms)
            fac_disp = s.faculty if multi else s.faculty.replace(" | ", " & ")   # co-teachers of one lab: "A & B"
            if multi:
                subs = _tracks(s.subject)
                facs = [f.strip() for f in s.faculty.split(" | ")]
                codes = [c.strip() for c in s.subject_code.split(" | ")]
                tracks = [{
                    "subject": t, "faculty": facs[k] if k < len(facs) else "",
                    "room": p.rooms[k] if k < len(p.rooms) else p.rooms[0], "batch": f"Track {k + 1}",
                    "type": "Elective", "code": codes[k] if k < len(codes) else "",
                } for k, t in enumerate(subs)]
            for c in s.classes:
                for sl in p.slots:
                    key = f"{p.day}_{sl}"
                    rtt[c][key].append([s.subject, fac_disp, rm, bl])
                    if multi:
                        rdt[c][key] = {"subject": s.subject, "faculty": s.faculty, "room": rm, "batch": bl,
                                       "type": "Elective", "is_joint": True, "code": s.subject_code, "batches": tracks}
                        continue
                    entry = {"subject": s.subject, "faculty": fac_disp, "room": rm, "batch": bl,
                             "type": s.type, "code": s.subject_code}
                    cur = rdt[c].get(key, {})
                    if not cur or cur.get("subject") in ("Free", "Break", "Holiday"):
                        rdt[c][key] = {**entry, "is_joint": len(s.classes) > 1, "batches": [entry]}
                    else:
                        bs = cur.get("batches", [])
                        bs.append(entry)
                        rdt[c][key] = {
                            "subject": " | ".join(b["subject"] for b in bs),
                            "faculty": " | ".join(b["faculty"] for b in bs),
                            "room": " | ".join(b["room"] for b in bs if b.get("room")),
                            "batch": " | ".join(b["batch"] for b in bs if b.get("batch")),
                            "type": "Lab" if any(b.get("type") == "Lab" for b in bs) else s.type,
                            "is_joint": len(s.classes) > 1,
                            "code": " | ".join(b["code"] for b in bs if b.get("code")),
                            "batches": bs,
                        }
            for r in p.penalty_reasons:
                notes.append(f"{s.subject}: {r}")

        ftt: Dict[str, Dict[str, list]] = {}
        for c, slots in rtt.items():
            ftt[c] = {}
            for key, es in slots.items():
                if not es:
                    ftt[c][key] = ["Free", "", "", ""]
                elif len(es) == 1:
                    ftt[c][key] = es[0]
                else:
                    ftt[c][key] = [" | ".join(e[0] for e in es), " | ".join(e[1] for e in es),
                                   " | ".join(e[2] for e in es if e[2]),
                                   " | ".join(e[3] for e in es if e[3] and e[3] != "All")]
        return ftt, rdt, notes

    def _apply_fill_rules(self, tt, dt):
        S = self.S
        for rule in S.fill_rules:
            label = rule.get("label", "LeetCode")
            tgt_days = rule.get("days") or S.working_days
            tgt_sn = set(rule.get("slot_numbers") or [t.slot_number for t in S.time_slots if not t.is_break])
            for c in (rule.get("class_names") or list(tt)):
                if c not in tt:
                    continue
                for d in tgt_days:
                    for t in S.time_slots:
                        if t.is_break or t.slot_number not in tgt_sn:
                            continue
                        key = f"{d}_{t.slot_number}"
                        if tt[c].get(key) == ["Free", "", "", ""]:
                            tt[c][key] = [label, "", "", "All"]
                            if key in dt.get(c, {}):
                                dt[c][key] = {"subject": label, "faculty": "", "batch": "All", "type": "Self-Study"}


def engine_solve(solver):
    return TimetableEngine(solver).run()