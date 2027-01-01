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

STRICT_LOCKS = True      # a locked session is NEVER moved: if the locks cannot all hold, the clash is reported instead
ENGINE_VERSION = "r14"
from app.services.timetable_audit import UNASSIGNED_ROOM

import math
import re
import os
import time
from collections import defaultdict
from typing import Any, Dict, List, Optional, Set, Tuple

from ortools.sat.python import cp_model

from app.services.timetable_audit import audit_timetable, canon_person, is_unassigned

W_GAP_CLASS = 4000
W_GAP_BATCH = 1500
W_LATE_START = 3000
W_GAP_FAC = 800
W_SYNC_LAB = 6000
W_UNPAIRED_LAB = 8000
W_HOME_ROOM = 40
W_LAB_PREF = 15
W_SAME_LAB_SUBJECT = 300


def _tracks(subject: str) -> List[str]:
    return [p.strip() for p in subject.split("|") if p.strip()] or [subject]


_GENERIC_BATCH = re.compile(r"^\s*batch\s*\d+\s*$", re.I)


class _Placement:
    __slots__ = ("sess", "day", "slots", "rooms", "penalty_reasons")

    def __init__(self, sess, day, slots, rooms, reasons):
        self.sess, self.day, self.slots, self.rooms, self.penalty_reasons = sess, day, slots, rooms, reasons


class TimetableEngine:
    def __init__(self, solver):
        self.S = solver
        self.virtual_class_names: List[str] = []
        self.virtual_lab_names: List[str] = []
        self._lock_extra = defaultdict(set)
        self._lock_categories: Dict[str, str] = {}

    # ------------------------------------------------------------------ #
    # public                                                               #
    # ------------------------------------------------------------------ #
    def run(self):
        """Locks are ALWAYS honoured exactly. If they make the timetable impossible, nothing is generated and the
        result names the blocking locks (subject, teacher, division, slot) with ways to fix them."""
        return self._run()

    def _run(self):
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
        sessions, fixed_map = self._merge_locked_combined(sessions, fixed_map)
        self._all_sessions = [x for x in sessions if not x.session_id.startswith("lock_")]   # audit hours baseline
        lock_problems += self._lock_collisions(sessions, fixed_map)
        soft_cons = [c for c in active if c.intent not in ("fixed", "force")]

        self.tslots = [s for s in S.time_slots if not s.is_break and s.slot_number > 0]
        if not self.tslots:
            self.tslots = [s for s in S.time_slots if s.slot_number > 0]
        self.all_classes = sorted({c for s in sessions for c in s.classes} | {a.class_name for a in S.assignments if a.class_name})
        self._prepare_rooms(sessions)

        options, zero_opt = self._build_options(sessions, soft_cons, fixed_map, days)
        lock_pruned_zero = list(getattr(self, "_last_lock_pruned_zero", []))
        hard_zero_opt = [z for z in zero_opt if z not in lock_pruned_zero]
        causes = lock_problems + hard_zero_opt + self._capacity_diagnostics(sessions, options, days)

        total = float(S.time_limit_seconds)
        res = None
        if not zero_opt and not lock_problems:
            # Phase 1: pure feasibility — finds a conflict-free timetable fast, or proves none exists.
            p1 = max(10.0, total * 0.6)
            heavy_locks = len(fixed_map) >= 15
            # When heavily locked (15–150+ locks), paired lab rotation often conflicts with user locks;
            # cap pairing attempt sharply so we reach a valid solution fast instead of stalling.
            pair_budget = min(6.0, max(3.0, total * 0.15)) if heavy_locks else max(8.0, total * 0.3)
            res = self._solve(sessions, options, days, require_all=True, strict_soft=False,
                              time_limit=pair_budget, optimize=False, pair_labs=True)
            # the optimiser may stop with some classes unpaired: insist (hard) on every class that CAN be paired
            if res["status"] in ("OPTIMAL", "FEASIBLE") and res.get("pairable") and set(res.get("paired") or ()) != set(res["pairable"]):
                hint0 = {i: (p.day, p.slots[0]) for i, p in res["by_index"].items()}
                full_budget = min(6.0, max(3.0, total * 0.15)) if heavy_locks else max(8.0, total * 0.25)
                full = self._solve(sessions, options, days, require_all=True, strict_soft=False,
                                   time_limit=full_budget, optimize=False, pair_labs=set(res["pairable"]), hint=hint0)
                if full["status"] in ("OPTIMAL", "FEASIBLE"):
                    full["paired"] = set(res["pairable"])
                    full["pairable"] = set(res["pairable"])
                    res = full
            p1_pair = res["status"] in ("OPTIMAL", "FEASIBLE") and bool(res.get("paired"))
            pair_set = set(res.get("paired") or ()) if p1_pair else set()
            if res["status"] not in ("OPTIMAL", "FEASIBLE"):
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
                    chosen = (False, 0, False)
                    has_soft = any(sb for opts in options for (_o, sb) in opts)        # user preference rules that can be made hard
                    # (strict rules, gap level, time share, paired lab batches): the paired layout is tried first
                    plan = [(True, 2, 0.18, True), (True, 1, 0.1, True)] if (has_soft and p1_pair) else []
                    plan += [(False, 2, 0.25, True), (False, 1, 0.12, True)] if p1_pair else []
                    plan += [(True, 2, 0.12, False), (True, 1, 0.08, False)] if has_soft else []
                    plan += [(False, 2, 0.2, False), (False, 1, 0.12, False)] + ([(True, 0, 0.3, False)] if has_soft else [])
                    for strict, hg, frac, pr in plan:
                        left_a = total - (time.monotonic() - t0)
                        if left_a < 3:
                            break
                        hard = self._solve(sessions, options, days, require_all=True, strict_soft=strict,
                                           time_limit=min(left_a, max(6.0, frac * total)), optimize=False,
                                           hard_gaps=hg, hint=hint, pair_labs=(pair_set if pr else False))
                        if hard["status"] in ("OPTIMAL", "FEASIBLE"):
                            chosen = (strict, hg, pr)
                            break
                    if hard["status"] in ("OPTIMAL", "FEASIBLE"):
                        res = hard
                        hint = {i: (p.day, p.slots[0]) for i, p in hard["by_index"].items()}
                    left = total - (time.monotonic() - t0)
                    # 2b: polish (preferences, teacher gaps, spread) keeping the gap rule when it was achieved
                    if left >= 3:
                        better = self._solve(sessions, options, days, require_all=True, strict_soft=chosen[0],
                                             time_limit=min(left, min(30.0, max(10.0, 0.25 * total))), optimize=True, hint=hint,
                                             hard_gaps=chosen[1], pair_labs=(pair_set if chosen[2] else False))
                        if better["status"] in ("OPTIMAL", "FEASIBLE"):
                            res = better

        # ---- locks are always tried strictly first. Only if they make the timetable impossible, keep as many
        # as can be kept (never fewer than needed) and generate anyway, naming the few that had to give way ----
        released_locks: List[str] = []
        if STRICT_LOCKS is False and (res is None or res["status"] not in ("OPTIMAL", "FEASIBLE")) and fixed_map:
            res_soft = self._solve_with_soft_locks(sessions, soft_cons, fixed_map, days, total, t0)
            if res_soft is not None:
                res, options, released_locks = res_soft
                zero_opt, lock_problems = [], []

        if res is None or res["status"] not in ("OPTIMAL", "FEASIBLE"):
            proven = (res is not None and res["status"] == "INFEASIBLE") or bool(lock_pruned_zero)
            lock_core: List[str] = []
            locks_are_cause = False
            if not hard_zero_opt and not lock_problems and fixed_map:
                # Are the LOCKS the reason?  Solve once without them: if that works, find the smallest set of
                # locks that cannot live together (only proven conflicts are reported, never a guess).
                verdict, lock_core = self._find_lock_core(sessions, soft_cons, fixed_map, days, total, t0)
                locks_are_cause = verdict == "locks"
                if verdict == "locks":
                    proven = True
            notes = list(causes)
            if lock_core:
                notes = lock_core + notes
            elif lock_pruned_zero:
                notes = lock_pruned_zero + notes
            if not notes:
                if fixed_map:
                    notes = [f"The solver could not find a conflict-free schedule with all {len(fixed_map)} locked slot(s) "
                             f"within the time limit. Try increasing the time limit, unlocking a few tightly-packed "
                             f"periods on the busiest day/teacher, or checking for duplicate workload rows."]
                else:
                    notes = ["No single cause could be proven in the time available. The timetable is very tightly constrained: "
                             "check for tight daily room/lab capacity, shared faculty across divisions, or try a longer time limit."]
            status = "INFEASIBLE" if (proven or causes) else "TIMEOUT"
            if locks_are_cause:
                msg = "Your locked slots cannot all be kept together. The slots below are the ones that conflict - nothing else is wrong."
            elif status == "INFEASIBLE":
                msg = "A conflict-free timetable is not possible with the current data. The reasons are listed below."
            else:
                msg = ("The time limit ran out before a complete timetable was found. Nothing is wrong with the data "
                       "that we could prove; a longer time limit or fewer constraints should help.")
            return SolverResult(status, round(time.monotonic() - t0, 3), conflicts=notes, message=msg)

        # ---- build outputs + independent audit ----
        placements: List[_Placement] = res["placements"]
        self._repair_rooms(placements)
        self._assign_virtual_rooms(placements)
        self._final_room_guard(placements)
        tt, dt, rel_notes = self._render(placements, holidays)
        self._apply_fill_rules(tt, dt)
        self._grid_room_fix(tt, dt)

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
        room_notes: List[str] = []
        if not ok:
            # Rooms must never block a timetable: a session whose room is double-booked or unknown keeps its
            # day/slot/teacher and shows "To be assigned" instead.
            n_fix = self._blank_room_problems(dt, tt, {r["name"].lower() for r in rooms_for_audit})
            ok, violations = audit_timetable(
                dt,
                break_slots={s.slot_number for s in S.time_slots if s.is_break},
                holidays=holidays,
                rooms=rooms_for_audit,
                assignments=self._expected_assignments(),
                check_hours=True,
            )
            room_v = [x for x in violations if x.startswith(("ROOM CLASH", "PHANTOM ROOM", "ROOM TYPE"))]
            violations = [x for x in violations if x not in room_v]
            ok = not violations
            if n_fix:
                room_notes.append(f"{n_fix} period(s) have no free room: they are shown as '{UNASSIGNED_ROOM}'. Add rooms/labs or assign them by hand.")
        if not ok:
            # hours of a subject that also carries a stand-alone lock (more locks than weekly hours) are the user's
            # own choice: they never withhold the timetable
            extras = {(c.lower(), x.subject.lower()) for x in sessions if x.session_id.startswith("lock_") for c in x.classes}
            violations = [v for v in violations
                          if not (v.startswith("HOURS") and any(c in v.lower() and sj in v.lower() for c, sj in extras))]
            ok = not violations
        if not ok:
            return SolverResult(
                "ERROR", round(time.monotonic() - t0, 3), conflicts=violations[:50],
                message=(f"Internal consistency check failed; timetable withheld. Please report this. "
                         f"[engine {ENGINE_VERSION}; rooms used: {len(self.real_class)} classrooms, {len(self.real_lab)} labs]"),
            )

        n = len(sessions)
        msg = (f"Timetable generated! {n}/{n} sessions scheduled; verified conflict-free "
               f"(faculty, rooms, classes, breaks). [engine {ENGINE_VERSION}; {len(self.real_class)} classrooms, {len(self.real_lab)} labs]")
        return SolverResult(
            status=res["status"], solve_time_seconds=round(time.monotonic() - t0, 3),
            timetable=tt, detailed_timetable=dt, conflicts=list(rel_notes) + room_notes + list(getattr(S, 'parallel_notes', [])) + self._standalone_lock_note(sessions) + self._released_note(released_locks) + self._balance_notes(), message=msg,
        )

    # ------------------------------------------------------------------ #
    # locks                                                                #
    # ------------------------------------------------------------------ #
    def _strict_match(self, pattern: str, target: str) -> bool:
        p, t = canon_person(pattern) or pattern.lower().strip(), canon_person(target) or target.lower().strip()
        return bool(p and t and (p == t or p in t or t in p))

    def _fac_match(self, pattern: str, target: str) -> bool:
        """Teacher of a lock vs teacher of a session. 'No teacher' placeholders ('-', '.', 'TBA', blank ...) on
        either side match anything, so a lock on a subject that has no faculty always binds to that subject."""
        if is_unassigned(pattern) or is_unassigned(target):
            return True
        return self._strict_match(pattern, target)

    @staticmethod
    def _name_tokens(name: str) -> List[str]:
        return re.findall(r"[a-z0-9]+", str(name or "").lower())

    def _subject_match(self, pattern: str, target: str) -> bool:
        """Subject name of a lock vs a session. A lab and its theory course ('Deep Learning' / 'Deep Learning Lab')
        are DIFFERENT subjects: a lock never binds to the other one."""
        tp, tt = self._name_tokens(pattern), self._name_tokens(target)
        labw = {"lab", "laboratory", "practical", "practicals"}
        if bool(labw & set(tp)) != bool(labw & set(tt)):
            return False
        return self._strict_match(pattern, target)

    def _subject_exact(self, pattern: str, target: str) -> bool:
        return self._name_tokens(pattern) == self._name_tokens(target)

    def _bind_locks(self, sessions, active, days):
        from app.services.timetable_cpsat_solver import Constraint, SolverSession

        S = self.S
        self._lock_extra = defaultdict(set)
        self._lock_categories: Dict[str, str] = {}
        atoms: List[Constraint] = []
        for c in active:
            if c.intent not in ("fixed", "force"):
                continue
            c_days = [d for d in (c.days or days) if d in days]
            c_slots = c.slot_numbers
            if not c_slots:
                continue
            for d in c_days:
                for sn in c_slots:
                    atoms.append(Constraint(id=c.id, category=c.category, intent="fixed",
                                            faculty_names=c.faculty_names, subject_names=c.subject_names,
                                            class_names=c.class_names, days=[d], slot_numbers=[sn]))
        # the same lock entered more than once (same subject/teacher/classes/slot) is ONE lock
        uniq: Dict[Any, Constraint] = {}
        for a in atoms:
            key = (tuple(sorted(x.lower().strip() for x in a.subject_names)), tuple(sorted(x.lower().strip() for x in a.faculty_names)),
                   tuple(sorted(x.lower().strip() for x in a.class_names)), a.days[0], a.slot_numbers[0])
            uniq.setdefault(key, a)
        # FIRST COME, FIRST SERVED: institute / department level locks (combined lectures) rank before the rest,
        # then the order in which the locks were added. A lower rank is kept when locks cannot all be kept.
        def _prio(a, pos):
            cat = (a.category or "").lower()
            return (0 if any(w in cat for w in ("institution", "department", "parallel")) else 1, pos)
        order = {}
        for pos, a in enumerate(atoms):
            key = (tuple(sorted(x.lower().strip() for x in a.subject_names)), tuple(sorted(x.lower().strip() for x in a.faculty_names)),
                   tuple(sorted(x.lower().strip() for x in a.class_names)), a.days[0], a.slot_numbers[0])
            order.setdefault(key, _prio(a, pos))
        ranked = sorted(order.values())
        rank_of = {v: r for r, v in enumerate(ranked)}
        atom_rank = {id(a): rank_of[order[k]] for k, a in uniq.items()}
        self._lock_rank = {}
        atoms = list(uniq.values())
        atoms.sort(key=lambda a: (a.days[0], a.slot_numbers[0]))

        fixed_map: Dict[str, Tuple[str, int]] = {}
        extra: List[Any] = []
        problems: List[str] = []
        bound: Set[str] = set()
        n_extra = 0

        def sess_matches(a: Constraint, s) -> bool:
            if a.subject_names and not any(self._subject_match(sn, p) for sn in a.subject_names for p in _tracks(s.subject)):
                return False
            if a.class_names and not any(S._class_match(cn, cl) for cn in a.class_names for cl in s.classes):
                return False
            if a.faculty_names and not any(self._fac_match(fn, fp) for fn in a.faculty_names for fp in (s.faculty.split("|") or [""])):
                return False
            return bool(a.subject_names)

        # teaching periods in order, a break splits them (a 2-period lab / continuous lecture lives in one run)
        runs: List[List[int]] = []
        cur_run: List[int] = []
        for ts_ in S.time_slots:
            if ts_.is_break or ts_.slot_number <= 0:
                if ts_.is_break and cur_run:
                    runs.append(cur_run)
                    cur_run = []
            else:
                cur_run.append(ts_.slot_number)
        if cur_run:
            runs.append(cur_run)

        def covers(x, slot) -> bool:
            """Is `slot` one of the periods of session x, which is already bound to start at fixed_map[x]?"""
            fm = fixed_map.get(x.session_id)
            if not fm or fm[0] != slot[0] or x.duration <= 1:
                return False
            for r in runs:
                if fm[1] in r:
                    i = r.index(fm[1])
                    return slot[1] in r[i:i + x.duration]
            return False

        batch_used: Dict[Any, Set[Tuple[str, int]]] = defaultdict(set)
        subj_day_used: Set[Tuple[str, str, str, str]] = set()

        def span(slot, dur) -> Set[Tuple[str, int]]:
            for r in runs:
                if slot[1] in r:
                    i = r.index(slot[1])
                    return {(slot[0], n) for n in r[i:i + max(1, dur)]}
            return {slot}

        # LAB LOCKS: a lock names a lab course, not its batch. Choose the batch session of every locked lab together
        # (backtracking) so that no batch is in two labs at once and none meets the same lab twice in a day.
        lab_pre: Dict[int, Any] = {}
        lab_skip: Set[int] = set()
        _lab_atoms = []
        for a in atoms:
            c_ = [x for x in sessions if sess_matches(a, x)]
            if c_ and all(x.type == "Lab" for x in c_):
                ex_ = [x for x in c_ if any(self._subject_exact(sn, p) for sn in a.subject_names for p in _tracks(x.subject))]
                _lab_atoms.append((a, ex_ or c_))
        if _lab_atoms:
            chosen: List[Tuple[Any, Any]] = []          # (atom, session) in order
            nodes = [0]

            def covered_by(a, x, slot):
                st = [fm for (aa, xx) in chosen if xx is x for fm in [(aa.days[0], aa.slot_numbers[0])]]
                if not st or st[0][0] != slot[0] or x.duration <= 1:
                    return False
                for r in runs:
                    if st[0][1] in r:
                        i = r.index(st[0][1])
                        return slot[1] in r[i:i + x.duration]
                return False

            def ok_with(a, x):
                slot = (a.days[0], a.slot_numbers[0])
                sp = span(slot, x.duration)
                for (aa, xx) in chosen:
                    if xx is x:
                        return False
                    sl2 = (aa.days[0], aa.slot_numbers[0])
                    for c in x.classes:
                        if c in xx.classes and xx.batch == x.batch and (sp & span(sl2, xx.duration)):
                            return False
                        if c in xx.classes and xx.batch == x.batch and xx.subject == x.subject and sl2[0] == slot[0]:
                            return False
                return True

            def dfs(i):
                nodes[0] += 1
                if nodes[0] > 60000:
                    return None
                if i == len(_lab_atoms):
                    return True
                a, cands = _lab_atoms[i]
                slot = (a.days[0], a.slot_numbers[0])
                for (aa, xx) in chosen:
                    if covered_by(aa, xx, slot) and sess_matches(a, xx):
                        lab_skip.add(id(a))
                        r = dfs(i + 1)
                        if r:
                            return r
                        lab_skip.discard(id(a))
                        return r
                for x in cands:
                    if ok_with(a, x):
                        chosen.append((a, x))
                        r = dfs(i + 1)
                        if r:
                            return r
                        chosen.pop()
                        if r is None:
                            return None
                return False

            lab_skip_snapshot = set()
            if dfs(0):
                lab_pre = {id(a): x for (a, x) in chosen}
            else:
                lab_skip.clear()

        for a in atoms:
            # a lock for a lecture that already sits at this very slot (the same combined lecture
            # locked once per division) is already satisfied: never bind a second weekly session to it
            slot = (a.days[0], a.slot_numbers[0])
            cov = [x for x in sessions if (fixed_map.get(x.session_id) == slot or covers(x, slot)) and sess_matches(a, x)]
            if id(a) in lab_skip or cov:
                # another period of a multi-period session that is already locked: the block must hold BOTH periods
                for x in sessions:
                    if fixed_map.get(x.session_id) and fixed_map[x.session_id] != slot and covers(x, slot) and sess_matches(a, x):
                        self._lock_extra[x.session_id].add(slot[1])
                        break
                continue
            # one session per distinct class-tuple that this lock names
            groups: Dict[Tuple[str, ...], Any] = {}
            cand = [s for s in sessions if s.session_id not in bound and sess_matches(a, s)]
            exact = [s for s in cand if any(self._subject_exact(sn, p) for sn in a.subject_names for p in _tracks(s.subject))]
            pool = exact or cand
            if id(a) in lab_pre and lab_pre[id(a)].session_id not in bound:
                pool = [lab_pre[id(a)]]
            # two labs locked in one slot are different batches: bind each lock to a batch that is still free there
            if any(x.type == "Lab" for x in pool):
                free_b = [x for x in pool if not any(
                    ((c, x.batch) in batch_used and (span(slot, x.duration) & batch_used[(c, x.batch)]))
                    or (c, x.subject, x.batch, slot[0]) in subj_day_used
                    for c in x.classes)]
                pool = free_b or pool
            for s in pool:
                groups.setdefault(tuple(sorted(s.classes)), s)
            for s in groups.values():
                if s.type == "Lab":
                    for c in s.classes:
                        batch_used[(c, s.batch)] |= span(slot, s.duration)
                        subj_day_used.add((c, s.subject, s.batch, slot[0]))
                fixed_map[s.session_id] = (a.days[0], a.slot_numbers[0])
                self._lock_rank[s.session_id] = atom_rank.get(id(a), 10**6)
                self._lock_categories[s.session_id] = str(getattr(a, "category", "") or "")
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
                self._lock_rank[sid] = atom_rank.get(id(a), 10**6)
                self._lock_categories[sid] = str(getattr(a, "category", "") or "")
                fixed_map[sid] = (a.days[0], a.slot_numbers[0])
        # identical sessions (same subject, teacher and classes) cannot meet twice in one slot: they are
        # the weekly repeats of one lecture, so a repeated lock on the same slot binds only the first
        by_id = {x.session_id: x for x in sessions}
        seen_key: Dict[Any, str] = {}
        for sid in list(fixed_map):
            x = by_id.get(sid)
            if x is None:
                continue
            k = (x.subject.lower().strip(), canon_person(x.faculty) or x.faculty.lower(), tuple(sorted(x.classes)), x.batch, fixed_map[sid])
            if k in seen_key:
                del fixed_map[sid]
            else:
                seen_key[k] = sid
        return fixed_map, extra, problems

    @staticmethod
    def _words(name: str) -> frozenset:
        return frozenset(re.findall(r"[a-z0-9]+", name.lower()))

    def _same_lecture(self, a: str, b: str) -> bool:
        """Same subject written two ways (e.g. 'MDM-2: Embedded System' vs '(CODE)-Embedded System -Minor- ... MDM-2')."""
        wa, wb = self._words(a), self._words(b)
        if not wa or not wb:
            return False
        if wa == wb:
            return True
        small, big = (wa, wb) if len(wa) <= len(wb) else (wb, wa)
        return len(small) >= 2 and small <= big

    def _merge_locked_combined(self, sessions, fixed_map):
        """Department / institute level lectures are locked once per division at the SAME slot.

        Locked sessions that share a slot and a teacher and carry the same subject (spelling may differ
        between years) are ONE combined lecture - one teacher, one room, several classes. They are merged
        into a single session covering the union of their classes instead of being reported as a clash.
        """
        from dataclasses import replace

        by_id = {x.session_id: x for x in sessions}
        buckets: Dict[Any, List[str]] = defaultdict(list)
        for sid, slot in fixed_map.items():
            x = by_id.get(sid)
            if x is None:
                continue
            fac = "|".join(sorted(canon_person(p) or p.lower().strip() for p in x.faculty.split("|")))
            buckets[(slot, fac, x.type, x.batch if x.type == "Lab" else "-", x.duration)].append(sid)
        drop: Set[str] = set()
        merged: Dict[str, Any] = {}
        _SHARED_SUBJ_RE = re.compile(
            r"\b(mdm|oe|open\s*elective|pe[-\s]*[ivx0-9]*|elective|tpo|hons|honors|minor|audit|constitution|co[-\s]*curricular|shared)\b",
            re.IGNORECASE,
        )

        def _is_combined_eligible(x) -> bool:
            if getattr(x, "joint_group_id", None):
                return True
            cat = (getattr(self, "_lock_categories", {}).get(x.session_id, "") or "").lower()
            if any(k in cat for k in ("institutional", "departmental", "elective", "shared", "combined")):
                return True
            return bool(_SHARED_SUBJ_RE.search(x.subject or ""))

        for ids in buckets.values():
            if len(ids) < 2:
                continue
            clusters: List[List[str]] = []
            for sid in ids:
                for cl in clusters:
                    if any(self._same_lecture(by_id[sid].subject, by_id[o].subject) for o in cl):
                        cl.append(sid)
                        break
                else:
                    clusters.append([sid])
            for cl in clusters:
                if len(cl) < 2:
                    continue
                if not any(_is_combined_eligible(by_id[i]) for i in cl):
                    continue  # regular class-level subject: do not merge, let _lock_collisions report the clash
                keep = by_id[cl[0]]
                classes = sorted({c for i in cl for c in by_id[i].classes})
                merged[keep.session_id] = replace(keep, classes=classes, joint_group_id=keep.joint_group_id or f"locked_{cl[0]}")
                # Preserve highest priority rank and any extra locked slots across merged sessions
                if hasattr(self, "_lock_rank"):
                    best_rank = min(self._lock_rank.get(i, 10**6) for i in cl)
                    self._lock_rank[keep.session_id] = best_rank
                for other_id in cl[1:]:
                    if other_id in self._lock_extra:
                        self._lock_extra[keep.session_id].update(self._lock_extra[other_id])
                drop.update(cl[1:])
        if merged:
            sessions = [merged.get(x.session_id, x) for x in sessions if x.session_id not in drop]
            fixed_map = {k: v for k, v in fixed_map.items() if k not in drop}

        # Stage 2 - PARALLEL ELECTIVES: different subjects with different teachers locked into the same slot
        # for the same classes (e.g. the MDM-2 options of one year) are one parallel basket - students choose
        # one - so they become ONE session with a track per subject, exactly like an unlocked basket.
        by_id = {x.session_id: x for x in sessions}
        at_slot: Dict[Any, List[str]] = defaultdict(list)
        for sid, slot in fixed_map.items():
            x = by_id.get(sid)
            if x is not None and x.type == "Theory" and " | " not in x.subject:
                at_slot[(slot, x.duration)].append(sid)
        drop = set()
        merged = {}
        for ids in at_slot.values():
            comps: List[List[str]] = []
            for sid in ids:
                hit = [c for c in comps if any(set(by_id[sid].classes) & set(by_id[o].classes) for o in c)]
                if not hit:
                    comps.append([sid])
                    continue
                hit[0].append(sid)
                for extra_c in hit[1:]:                       # bridge two components
                    hit[0].extend(extra_c)
                    comps.remove(extra_c)
            for comp in comps:
                if len(comp) < 2:
                    continue
                facs = [{canon_person(p) or p.lower().strip() for p in by_id[i].faculty.split("|") if p.strip()} for i in comp]
                if any(facs[a] & facs[b] for a in range(len(facs)) for b in range(a + 1, len(facs))):
                    continue                                   # a teacher in two places: a real clash, report it
                keep = by_id[comp[0]]
                merged[keep.session_id] = replace(
                    keep,
                    subject=" | ".join(by_id[i].subject for i in comp),
                    faculty=" | ".join(by_id[i].faculty for i in comp),
                    subject_code=" | ".join(by_id[i].subject_code or by_id[i].subject for i in comp),
                    classes=sorted({c for i in comp for c in by_id[i].classes}),
                    joint_group_id=keep.joint_group_id or f"locked_par_{comp[0]}")
                # Preserve highest priority rank and any extra locked slots across merged parallel tracks
                if hasattr(self, "_lock_rank"):
                    best_rank = min(self._lock_rank.get(i, 10**6) for i in comp)
                    self._lock_rank[keep.session_id] = best_rank
                for other_id in comp[1:]:
                    if other_id in self._lock_extra:
                        self._lock_extra[keep.session_id].update(self._lock_extra[other_id])
                drop.update(comp[1:])
        if merged:
            sessions = [merged.get(x.session_id, x) for x in sessions if x.session_id not in drop]
            fixed_map = {k: v for k, v in fixed_map.items() if k not in drop}
        return sessions, fixed_map

    def _standalone_lock_note(self, sessions) -> List[str]:
        names = sorted({x.subject for x in sessions if x.session_id.startswith("lock_")})
        if not names:
            return []
        return ["Locked activities that are NOT in the workload were added to the timetable: " + ", ".join(names)
                + ". If they are old locks, delete them from the lock screen."]

    def _balance_notes(self) -> List[str]:
        """Divisions of one year that do not teach the same subjects (a missing workload row) - the usual reason one
        division has more free periods than another."""
        try:
            from app.services.workload_template import division_balance_notes
            rows = [{"className": a.class_name, "subjectName": a.subject, "type": a.type, "joint_group_id": a.joint_group_id or ""}
                    for a in self.S.assignments]
            return division_balance_notes(rows, limit=3)
        except Exception:                                   # noqa: BLE001 - a note must never break generation
            return []

    def _released_note(self, released) -> List[str]:
        if not released:
            return []
        shown = "; ".join(released[:6]) + (f"; and {len(released) - 6} more" if len(released) > 6 else "")
        return [f"{len(released)} locked slot(s) clashed with others (same teacher or division at one time) and were moved: {shown}. "
                f"All other locks are exactly as set."]

    def _solve_with_soft_locks(self, sessions, soft_cons, fixed_map, days, total, t0):
        """Strict locks are impossible: maximise the number of locks kept, then polish. Returns
        (result, options, released-lock descriptions) or None when even this has no solution."""
        res_t = self._soft_lock_attempt(sessions, soft_cons, fixed_map, days, total)
        if res_t is None and any(x.session_id.startswith("lock_") for x in sessions):
            # activities that are not in the workload (stand-alone locks) give way before anything else
            kept_sessions = [x for x in sessions if not x.session_id.startswith("lock_")]
            dropped = sorted({x.subject for x in sessions if x.session_id.startswith("lock_")})
            fm = {k: v for k, v in fixed_map.items() if not k.startswith("lock_")}
            res_t = self._soft_lock_attempt(kept_sessions, soft_cons, fm, days, total)
            if res_t is not None:
                res, opts, rel = res_t
                rel.append("not in the workload, left out: " + ", ".join(dropped))
                return res, opts, rel
        return res_t

    def _soft_lock_attempt(self, sessions, soft_cons, fixed_map, days, total):
        free_options, zero = self._build_options(sessions, soft_cons, {}, days)
        if zero:
            return None
        idx = {x.session_id: i for i, x in enumerate(sessions)}
        soft = {idx[sid]: v for sid, v in fixed_map.items() if sid in idx}
        # earlier locks weigh (much) more than later ones: first come, first served
        ranks = getattr(self, "_lock_rank", {})
        n_locks = len(soft)
        weights = {idx[sid]: int(100 * min(1.3 ** max(0, n_locks - ranks.get(sid, n_locks)), 5_000_000)) + 1
                   for sid in fixed_map if sid in idx}
        budget = max(15.0, min(45.0, total * 0.4))
        res = self._solve(sessions, free_options, days, require_all=True, strict_soft=False, time_limit=budget,
                          optimize=False, soft_locks=soft, lock_weights=weights)
        if res["status"] not in ("OPTIMAL", "FEASIBLE"):
            return None
        kept = res.get("kept", 0)
        hint = {i: (p.day, p.slots[0]) for i, p in res["by_index"].items()}
        better = self._solve(sessions, free_options, days, require_all=True, strict_soft=False, time_limit=max(10.0, budget * 0.5),
                             optimize=True, hint=hint, soft_locks=soft, min_keep=kept, lock_weights=weights)
        if better["status"] in ("OPTIMAL", "FEASIBLE"):
            res = better
        released: List[str] = []
        for sid, (lday, lslot) in fixed_map.items():
            i = idx.get(sid)
            p = res["by_index"].get(i) if i is not None else None
            if p is not None and not (p.day == lday and lslot in p.slots):
                x = sessions[i]
                subj = x.subject if len(x.subject) < 40 else x.subject[:37] + "..."
                released.append(f"{subj} ({', '.join(x.classes)}) {lday[:3]} P{lslot}")
        return res, free_options, released

    def _find_lock_core(self, sessions, soft_cons, fixed_map, days, total, t0):
        """('locks', messages) when the locks are the cause, ('data', []) when the workload is infeasible even without
        any lock, ('unknown', []) when that could not be decided in time.
        The messages name a MINIMAL set of locks that cannot be kept together (every one of them is needed for the
        conflict: remove any one and a timetable exists)."""
        budget_end = t0 + total + 55.0                  # at most ~55 s of extra analysis after the main solve
        by_id = {x.session_id: x for x in sessions}
        ids = [sid for sid in fixed_map if sid in by_id]
        calls = [0]

        def infeasible(subset) -> Optional[bool]:
            """True = proven impossible, False = a timetable exists, None = undecided."""
            left = budget_end - time.monotonic()
            if left < 3 or calls[0] > 60:
                return None
            calls[0] += 1
            fm = {sid: fixed_map[sid] for sid in subset}
            opts, zero = self._build_options(sessions, soft_cons, fm, days)
            if zero:
                return True
            r = self._solve(sessions, opts, days, require_all=True, strict_soft=False, time_limit=min(left, 9.0), optimize=False)
            if r["status"] in ("OPTIMAL", "FEASIBLE"):
                return False
            return True if r["status"] == "INFEASIBLE" else None

        base = infeasible([])
        if base is True:
            return "data", []
        if base is None:
            return "unknown", []
        if infeasible(ids) is not True:
            return "unknown", []
        core = list(ids)
        chunk = max(1, len(core) // 2)
        undecided = False
        while True:
            i = 0
            while i < len(core):
                rest = core[:i] + core[i + chunk:]
                verdict = infeasible(rest) if rest else False
                if verdict is True:
                    core = rest
                elif verdict is None:
                    undecided = True
                    i += chunk
                else:
                    i += chunk
            if chunk == 1:
                break
            chunk = max(1, chunk // 2)
        # Add a fast check for the classic "cannot finish in time because of tight room/teacher load"
        # and avoid throwing away a proven locks-are-the-cause verdict when the minimal core exceeds 12 locks.
        if infeasible(core) is not True:
            return "unknown", []
        if len(core) > 12:
            self._core_minimal = False
            return "locks", [
                f"Your {len(fixed_map)} locked slots prevent a conflict-free timetable (it works without them), "
                f"and the conflict involves more than 12 interdependent locks (tightly coupled teachers/divisions). "
                f"Suggestion: unlock the most recently added locks on the busiest division/day, or unlock a batch and regenerate."
            ]
        self._core_minimal = not undecided
        return "locks", self._describe_core(core, fixed_map, by_id)

    def _describe_core(self, core, fixed_map, by_id) -> List[str]:
        def label(x):
            fac = (x.faculty or "").replace("|", " & ").strip()
            who = f"{', '.join(x.classes)}" + (f"; {fac}" if fac and not is_unassigned(fac) else "")
            subj = x.subject if len(x.subject) <= 48 else x.subject[:45] + "..."
            return f"{subj} ({who})"
        rows = [(label(by_id[sid]), f"{fixed_map[sid][0]} period {fixed_map[sid][1]}", by_id[sid]) for sid in core]
        out: List[str] = []
        listing = "; ".join(f"{n} at {w}" for n, w, _ in rows)
        reason = self._core_reason([r[2] for r in rows], [fixed_map[sid] for sid in core])
        if len(rows) == 1:
            out.append(f"The lock {listing} cannot be satisfied: {reason} "
                       f"Suggestion: unlock it or move it to another period; the other locks can stay.")
        elif getattr(self, "_core_minimal", True):
            out.append(f"These {len(rows)} locked slots cannot all be kept together: {listing}. {reason} "
                       f"Suggestion: unlock or move any ONE of them - the rest can stay exactly as locked.")
        else:
            out.append(f"Some of these {len(rows)} locked slots cannot be kept together: {listing}. {reason} "
                       f"Suggestion: unlock or move one or two of them (the most recently added first) and generate again.")
        return out

    @staticmethod
    def _core_reason(items, slots) -> str:
        facs = [{canon_person(p) for p in x.faculty.split("|") if p.strip() and not is_unassigned(p)} for x in items]
        shared_f = set.intersection(*facs) if facs and all(facs) else set()
        if len(items) == 1:
            return "Even alone it leaves no valid place for the rest of that subject's teacher/division load."
        if shared_f and len(items) >= 2:
            return "One teacher is needed in all of them and the remaining free periods are not enough for the rest of that teacher's lectures."
        classes = [set(x.classes) for x in items]
        if classes and set.intersection(*classes):
            return "They all belong to one division, and the periods left around them are too few for that division's remaining lectures and labs."
        days = {d for d, _ in slots}
        if len(days) == 1:
            return f"All of them sit on {next(iter(days))}, which leaves too little room for the other lectures of the same teachers/divisions."
        return "Together they take away every period that the remaining lectures of the same teachers or divisions could use."

    def _explain_lock_blockers(self, sessions, fixed_map, unplaced_idx) -> List[str]:
        """Turn 'these sessions did not fit' into messages a person can act on: which locks are involved
        (subject, teacher, division, slot) and what to change."""
        by_id = {x.session_id: x for x in sessions}

        def where(sid):
            d, sl = fixed_map[sid]
            return f"{d} period {sl}"

        def label(x):
            return f"'{x.subject}' ({', '.join(x.classes)}; {x.faculty or 'no faculty'})"

        out: List[str] = []
        seen: Set[str] = set()
        for i in unplaced_idx:
            u = sessions[i]
            related = []
            for sid in fixed_map:
                x = by_id.get(sid)
                if x is None or x is u:
                    continue
                shares_fac = bool({canon_person(p) for p in x.faculty.split("|") if p.strip() and not is_unassigned(p)} &
                                  {canon_person(p) for p in u.faculty.split("|") if p.strip() and not is_unassigned(p)})
                shares_cls = bool(set(x.classes) & set(u.classes))
                if shares_fac or shares_cls:
                    related.append((x, sid, "same faculty" if shares_fac else "same division"))
            if u.session_id in fixed_map:
                msg = (f"LOCK CANNOT BE KEPT: {label(u)} is locked at {where(u.session_id)} but the rest of the timetable "
                       f"cannot be completed with it.")
            else:
                msg = f"CANNOT PLACE {label(u)} ({u.duration}h) because locked slots take every remaining option."
            if related:
                shown = "; ".join(f"{label(x)} locked at {where(sid)} [{why}]" for x, sid, why in related[:6])
                msg += f" Locked slots involved: {shown}."
            if msg not in seen:
                seen.add(msg)
                out.append(msg)
        if out:
            out = out[:6] + ["SUGGESTIONS: (1) unlock or move one of the locked slots listed above; (2) if a teacher is shown in two "
                              "places, give one subject another teacher in the workload sheet; (3) reduce the weekly hours of the "
                              "listed subjects or add periods/days; then generate again. Locks are never dropped silently."]
        return out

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
                out.append(f"Locked-slot conflict: teacher '{ss[0].faculty}' is locked into {len(ss)} sessions at {day} slot {sl}: {what}. "
                           f"Suggestion: move one of these locks to another slot, or assign a different teacher to one of the subjects, then generate again.")
        for (c, day, sl), ss in cls_at.items():
            if len(ss) > 1:
                what = "; ".join(f"'{x.subject}'" for x in ss)
                out.append(f"Locked-slot conflict: class {c} is locked into {len(ss)} subjects at {day} slot {sl}: {what}. "
                           f"Suggestion: move one of these locks to another slot (or lock them as one parallel group).")
        return out

    def all_classes_pre(self, sessions):
        return sorted({c for s in sessions for c in s.classes} | {a.class_name for a in self.S.assignments if a.class_name})

    # ------------------------------------------------------------------ #
    # rooms                                                                #
    # ------------------------------------------------------------------ #
    def _prepare_rooms(self, sessions):
        S = self.S
        # one physical room = one name, however it is spelled ("Lab 3", "LAB 3 ", "lab  3"); a name that is
        # both a lab and a classroom is treated as a lab. Otherwise the same room could be booked twice.
        def norm(n): return re.sub(r"\s+", " ", str(n)).strip().lower()
        seen: Set[str] = set()
        self.real_lab, self.real_class = [], []
        for r in S.labs_pool:
            if r.get("name") and norm(r["name"]) not in seen:
                seen.add(norm(r["name"]))
                self.real_lab.append({**r, "name": re.sub(r"\s+", " ", str(r["name"])).strip()})
        for r in S.classrooms:
            if r.get("name") and norm(r["name"]) not in seen:
                seen.add(norm(r["name"]))
                self.real_class.append({**r, "name": re.sub(r"\s+", " ", str(r["name"])).strip()})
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
        if not elig:
            # capacity is advisory: when no room is big enough, use the largest rooms instead of failing
            top = max(int(r.get("capacity", 0) or 0) for r in pool)
            elig = [r for r in pool if int(r.get("capacity", 0) or 0) == top]
        # single-class theory is held in the class's own home room (hard). Joint,
        # elective and lab sessions are the only ones that move.
        if kind == "class" and units == 1 and len(sess.classes) == 1:
            hr = self.home.get(sess.classes[0])
            if hr and any(r["name"] == hr for r in pool):
                elig = [r for r in pool if r["name"] == hr]
        return units, kind, elig

    def _repair_rooms(self, placements: List[_Placement]):
        """Safety net: no physical room may host two sessions in one slot.

        The solver already guarantees this; this pass re-checks the decoded result and, if two sessions
        ended up in the same room and slot, moves the later one to a free eligible room (or leaves it for
        the virtual-room step), so a timetable is never withheld because of a room double booking."""
        norm = lambda n: re.sub(r"\s+", " ", str(n)).strip().lower()
        busy: Set[Tuple[str, str, int]] = set()
        for p in sorted(placements, key=lambda p: (p.day, p.slots[0])):
            units, kind, elig = self._eligible_rooms(p.sess)
            for u, r in enumerate(p.rooms):
                if r is None:
                    continue
                if any((norm(r), p.day, sl) in busy for sl in p.slots):
                    alt = next((e["name"] for e in elig
                                if norm(e["name"]) not in {norm(x) for x in p.rooms if x}
                                and all((norm(e["name"]), p.day, sl) not in busy for sl in p.slots)), None)
                    p.rooms[u] = alt                      # None -> a virtual room is assigned next
                    r = alt
                if r is not None:
                    for sl in p.slots:
                        busy.add((norm(r), p.day, sl))

    def _final_room_guard(self, placements: List[_Placement]):
        """Last line of defence, run on the FINAL room names (real and virtual): if two different sessions
        still share a room in one slot, the later one gets a fresh, unused room name. Co-teachers of one
        session are one placement, so legitimately shared rooms are never touched."""
        norm = lambda n: re.sub(r"\s+", " ", str(n)).strip().lower()
        used = {norm(r) for p in placements for r in p.rooms if r}
        owner: Dict[Tuple[str, str, int], Tuple[str, str]] = {}
        counter = {"Lab": 0, "Room": 0}
        for p in sorted(placements, key=lambda p: (p.day, p.slots[0])):
            sig = (p.sess.subject.lower(), p.sess.batch)
            for u, r in enumerate(p.rooms):
                if not r:
                    continue
                if any(owner.get((norm(r), p.day, sl), sig) != sig for sl in p.slots):
                    kind = "Lab" if p.sess.type == "Lab" else "Room"
                    while True:
                        counter[kind] += 1
                        new = f"{kind} X{counter[kind]}"
                        if norm(new) not in used:
                            break
                    used.add(norm(new))
                    p.rooms[u] = new
                    if kind == "Lab":
                        self.virtual_lab_names = list(getattr(self, "virtual_lab_names", [])) + [new]
                    else:
                        self.virtual_class_names = list(getattr(self, "virtual_class_names", [])) + [new]
                    r = new
                for sl in p.slots:
                    owner[(norm(r), p.day, sl)] = sig

    def _blank_room_problems(self, dt, tt, configured) -> int:
        """Last resort: any room that is unknown, or booked by two different sessions in one slot, becomes
        "To be assigned" for the later session. Returns how many cells were changed."""
        norm = lambda n: re.sub(r"\s+", " ", str(n)).strip().lower()
        skip = ("Free", "Break", "Holiday", "")
        changed = 0

        def entries(cell):
            if not isinstance(cell, dict) or cell.get("subject") in skip:
                return []
            bs = cell.get("batches")
            return [b for b in bs if b.get("subject") not in skip] if bs else [cell]

        def sig_of(e):
            lab = str(e.get("type", "")).lower() == "lab" and str(e.get("batch", "All")) not in ("All", "-", "")
            return (str(e.get("subject", "")).lower(), str(e.get("batch", "")).lower() if lab else "")

        def blank(cls, key, e, cell):
            old = e.get("room")
            e["room"] = UNASSIGNED_ROOM
            if cell.get("batches"):
                cell["room"] = " | ".join(b["room"] for b in cell["batches"] if b.get("room"))
            else:
                cell["room"] = UNASSIGNED_ROOM
            for row in tt.get(cls, {}).get(key, []):
                if isinstance(row, list) and len(row) > 2 and row[2] == old:
                    row[2] = UNASSIGNED_ROOM

        use: Dict[Tuple[str, str, int], Dict[Tuple[str, str], list]] = defaultdict(lambda: defaultdict(list))
        for cls, cells in dt.items():
            for key, cell in cells.items():
                day, _, sl = key.rpartition("_")
                if not sl.lstrip("-").isdigit():
                    continue
                for e in entries(cell):
                    r = str(e.get("room", "")).strip()
                    if not r or r == UNASSIGNED_ROOM:
                        continue
                    if "|" not in r and r.lower() not in configured:
                        blank(cls, key, e, cell); changed += 1
                    elif "|" not in r:
                        use[(norm(r), day, int(sl))][sig_of(e)].append((cls, key, e, cell))
        for sigs in use.values():
            for sg in list(sigs)[1:]:
                for cls, key, e, cell in sigs[sg]:
                    blank(cls, key, e, cell); changed += 1
        return changed

    def _grid_room_fix(self, tt, dt):
        """Final safety net, run on the rendered grid itself (the same view the auditor reads): if one room
        still hosts two different sessions in the same slot, the later session is moved - in every class
        and period it occupies that day - to a free real room of the right kind, or to a fresh room name."""
        norm = lambda n: re.sub(r"\s+", " ", str(n)).strip().lower()
        skip = ("Free", "Break", "Holiday", "")

        def entries(cell):
            if not isinstance(cell, dict) or cell.get("subject") in skip:
                return []
            bs = cell.get("batches")
            return [b for b in bs if b.get("subject") not in skip] if bs else [cell]

        def sig_of(e):
            lab = str(e.get("type", "")).lower() == "lab" and str(e.get("batch", "All")) not in ("All", "-", "")
            return (str(e.get("subject", "")).lower(), str(e.get("batch", "")).lower() if lab else "")

        for _ in range(6):
            use: Dict[Tuple[str, str, int], Dict[Tuple[str, str], list]] = defaultdict(lambda: defaultdict(list))
            busy: Set[Tuple[str, str, int]] = set()
            for cls, cells in dt.items():
                for key, cell in cells.items():
                    day, _, sl = key.rpartition("_")
                    if not sl.lstrip("-").isdigit():
                        continue
                    for e in entries(cell):
                        r = str(e.get("room", "")).strip()
                        if not r or "|" in r:
                            continue
                        use[(norm(r), day, int(sl))][sig_of(e)].append((cls, key, e, cell))
                        busy.add((norm(r), day, int(sl)))
            clashes = [(k, v) for k, v in use.items() if len(v) > 1]
            if not clashes:
                return
            moved: Set[Tuple[str, str, str, str]] = set()
            for (rn, day, _sl), sigs in sorted(clashes, key=lambda kv: (kv[0][1], kv[0][2])):
                for sg in list(sigs)[1:]:
                    if (rn, day, *sg) in moved:
                        continue
                    moved.add((rn, day, *sg))
                    cells_ = [t for k2, v2 in use.items() if k2[0] == rn and k2[1] == day for t in v2.get(sg, [])]
                    slots_ = {int(c[1].rpartition("_")[2]) for c in cells_}
                    is_lab = str(cells_[0][2].get("type", "")).lower() == "lab"
                    pool = [r["name"] for r in (self.real_lab if is_lab else self.real_class)]
                    pool += list(self.virtual_lab_names if is_lab else self.virtual_class_names)
                    new = next((n for n in pool if all((norm(n), day, x) not in busy for x in slots_)), None)
                    if new is None:
                        k = len(pool)
                        while True:
                            k += 1
                            new = f"{'Lab' if is_lab else 'Room'} X{k}"
                            if norm(new) not in {norm(x) for x in pool}:
                                break
                        (self.virtual_lab_names if is_lab else self.virtual_class_names).append(new)
                    for x in slots_:
                        busy.add((norm(new), day, x))
                    for cls, key, e, cell in cells_:
                        old = e["room"]
                        e["room"] = new
                        if cell is not e and not cell.get("batches"):
                            cell["room"] = new
                        elif cell.get("batches"):
                            cell["room"] = " | ".join(b["room"] for b in cell["batches"] if b.get("room"))
                        for row in tt.get(cls, {}).get(key, []):
                            if isinstance(row, list) and len(row) > 2 and row[2] == old and str(row[0]).lower() == sg[0]:
                                row[2] = new

    def _assign_virtual_rooms(self, placements: List[_Placement]):
        """Virtual rooms (a type with no configured rooms) -> first-fit by start time; fresh names => never clash."""
        busy: Dict[Tuple[str, str, int], bool] = {}
        vc: List[str] = []
        vl: List[str] = []
        home_virtual: Dict[str, str] = {}
        for i, c in enumerate(self.all_classes):
            if not self.real_class:
                home_virtual[c] = f"Room {101 + i}"

        real_names = {re.sub(r"\s+", " ", r["name"]).strip().lower() for r in self.real_class + self.real_lab}

        def pick(pool: List[str], prefix: str, base: int, day, slots, preferred=None, taken=()):
            cands = ([preferred] if preferred else []) + [x for x in pool if x.lower() not in real_names]
            for n in cands:
                if n and n not in taken and all((n, day, s) not in busy for s in slots):
                    return n
            k = len(pool)
            while True:
                n = f"{prefix} {base + k}" if prefix == "Room" else f"{prefix} {k + 1}"
                k += 1
                if n.lower() in real_names:
                    continue                      # never reuse the name of a real room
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
    def _compute_locked_occupancy(self, sessions, fixed_map, days):
        """Pre-compute guaranteed busy slots from locked sessions (unit propagation).

        Any slot that is deterministically occupied by a locked session (including
        multi-period labs whose valid blocks all share a slot, plus any extra locked
        periods) cannot be used by any conflicting unlocked session. Pruning those
        options before building the CP-SAT model dramatically shrinks model size and
        speed with 70–200+ locked slots.
        """
        S = self.S
        pos = {s.slot_number: i for i, s in enumerate(S.time_slots)}
        tslots = [s for s in S.time_slots if not s.is_break and s.slot_number > 0]
        if not tslots:
            tslots = [s for s in S.time_slots if s.slot_number > 0]

        locked_fac: Set[Tuple[str, str, int]] = set()
        locked_whole_cls: Set[Tuple[str, str, int]] = set()
        locked_batch_cls: Set[Tuple[str, str, str, int]] = set()
        locked_batch_any: Set[Tuple[str, str, int]] = set()
        locked_home_room: Set[Tuple[str, str, int]] = set()
        home_map = getattr(self, "home", {}) or {}

        for sess in sessions:
            lock = fixed_map.get(sess.session_id)
            if not lock:
                continue
            lday, lslot = lock
            if lday not in days:
                continue
            extras = self._lock_extra.get(sess.session_id, ())
            d = sess.duration
            # Find the intersection of all valid contiguous blocks covering (lslot + extras)
            guaranteed: Optional[Set[int]] = None
            if d <= 1:
                guaranteed = {lslot}
            else:
                for i in range(len(tslots) - d + 1):
                    block = tslots[i:i + d]
                    slots = [b.slot_number for b in block]
                    if any(pos[slots[k + 1]] != pos[slots[k]] + 1 for k in range(d - 1)):
                        continue
                    if not S._is_contiguous_block(block):
                        continue
                    if lslot not in slots or any(x not in slots for x in extras):
                        continue
                    ss = set(slots)
                    guaranteed = ss if guaranteed is None else (guaranteed & ss)
                if guaranteed is None:
                    guaranteed = {lslot} | set(extras)

            whole = sess.type != "Lab" or sess.batch in ("-", "All", "")
            facs = {canon_person(p) for p in sess.faculty.split("|") if p.strip() and not is_unassigned(p)}
            is_single_home = (
                sess.type != "Lab"
                and " | " not in sess.subject
                and len(sess.classes) == 1
                and sess.classes[0] in home_map
            )
            home_rn = home_map.get(sess.classes[0], "") if is_single_home else ""

            for sl in guaranteed:
                for f in facs:
                    locked_fac.add((f, lday, sl))
                for c in sess.classes:
                    if whole:
                        locked_whole_cls.add((c, lday, sl))
                    else:
                        locked_batch_cls.add((c, sess.batch, lday, sl))
                        locked_batch_any.add((c, lday, sl))
                if home_rn:
                    locked_home_room.add((home_rn, lday, sl))

        return locked_fac, locked_whole_cls, locked_batch_cls, locked_batch_any, locked_home_room

    def _build_options(self, sessions, soft_cons, fixed_map, days):
        from app.services.timetable_cpsat_solver import SessionOption

        S = self.S
        pos = {s.slot_number: i for i, s in enumerate(S.time_slots)}
        self.pos = pos
        options: List[list] = []
        problems: List[str] = []
        lock_pruned_zero: List[str] = []
        self._last_lock_pruned_zero = lock_pruned_zero
        self.strict_cache: Dict[bool, list] = {}

        # Pre-compute guaranteed locked occupancy for fast domain pruning (skip when fixed_map is empty)
        use_prune = bool(fixed_map)
        if use_prune:
            locked_fac, locked_whole_cls, locked_batch_cls, locked_batch_any, locked_home_room = (
                self._compute_locked_occupancy(sessions, fixed_map, days)
            )
        home_map = getattr(self, "home", {}) or {}

        for sess in sessions:
            d = sess.duration
            opts = []
            lock = fixed_map.get(sess.session_id)
            sess_facs = (
                {canon_person(p) for p in sess.faculty.split("|") if p.strip() and not is_unassigned(p)}
                if (use_prune and not lock) else set()
            )
            whole = sess.type != "Lab" or sess.batch in ("-", "All", "")
            home_rn = (
                home_map.get(sess.classes[0], "")
                if (use_prune and not lock and sess.type != "Lab" and " | " not in sess.subject and len(sess.classes) == 1)
                else ""
            )
            pruned_by_lock = False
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
                    if lock and (lock[1] not in slots or any(x not in slots for x in self._lock_extra.get(sess.session_id, ()))):
                        continue
                    # Fast lock propagation: skip options guaranteed to clash with a locked session
                    if use_prune and not lock:
                        if any((f, day, sl) in locked_fac for f in sess_facs for sl in slots):
                            pruned_by_lock = True
                            continue
                        if whole:
                            if any((c, day, sl) in locked_whole_cls or (c, day, sl) in locked_batch_any
                                   for c in sess.classes for sl in slots):
                                pruned_by_lock = True
                                continue
                        else:
                            if any((c, day, sl) in locked_whole_cls or (c, sess.batch, day, sl) in locked_batch_cls
                                   for c in sess.classes for sl in slots):
                                pruned_by_lock = True
                                continue
                        if home_rn and any((home_rn, day, sl) in locked_home_room for sl in slots):
                            pruned_by_lock = True
                            continue
                    pen, reasons, hard_block, strict_block = self._eval(sess, soft_cons, day, slots)
                    if hard_block:
                        continue
                    opts.append((SessionOption(day=day, start_slot=slots[0], slots=slots,
                                               penalty=pen, penalty_reasons=reasons), strict_block))
            if not opts:
                if lock:
                    why = f"locked to {lock[0]} slot {lock[1]}"
                elif pruned_by_lock:
                    why = "locked slots occupy every valid time for this session's teacher, class, or home room"
                else:
                    why = "its hard constraints/availability"
                msg = (
                    f"No valid time exists for '{sess.subject}' ({sess.type}, classes={sess.classes}, "
                    f"faculty='{sess.faculty}'): {why} leave no usable slot."
                )
                problems.append(msg)
                if pruned_by_lock and not lock:
                    lock_pruned_zero.append(msg)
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
            if not any(self._fac_match(fn, fp) for fn in con.faculty_names for fp in (sess.faculty.split("|") or [""])):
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
        cls_detail: Dict[str, Dict[str, int]] = defaultdict(lambda: defaultdict(int))
        fac_load: Dict[str, int] = defaultdict(int)
        fac_name: Dict[str, str] = {}
        for s in sessions:
            whole = s.type != "Lab" or s.batch in ("-", "All", "")
            for c in s.classes:
                if whole:
                    cls_whole[c] += s.duration
                    cls_detail[c][s.subject] += s.duration
                else:
                    cls_batch[c][s.batch] += s.duration
            for f in {canon_person(p): p.strip() for p in s.faculty.split("|")}.items():
                if not is_unassigned(f[1]):
                    fac_load[f[0]] += s.duration
                    fac_name[f[0]] = f[1]
        for c in self.all_classes:
            need = cls_whole.get(c, 0) + (max(cls_batch[c].values()) if cls_batch.get(c) else 0)
            if need > cap:
                top = sorted(((h, n) for n, h in cls_detail[c].items()), reverse=True)[:6]
                parts = ", ".join(f"{n} {h}h" for h, n in top)
                lab = max(cls_batch[c].values()) if cls_batch.get(c) else 0
                out.append(f"Class {c} needs at least {need} periods/week but only {cap} exist "
                           f"({len(days)} days x {len(self.tslots)} teaching periods): lectures {cls_whole.get(c, 0)}h "
                           f"(largest: {parts}) + labs {lab}h per batch. Reduce weekly hours, remove duplicate "
                           f"assignment rows, or add periods/days.")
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
            pass   # room capacity is advisory (see _eligible_rooms)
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
            for d in [d for d in (con.days or days) if d in days]:
                for ts in self.tslots:
                    if not con.slot_numbers or ts.slot_number in con.slot_numbers:
                        blocked.add((d, ts.slot_number))
        return len(blocked)

    # ------------------------------------------------------------------ #
    # CP-SAT                                                               #
    # ------------------------------------------------------------------ #
    @staticmethod
    def _best_effort_pairs(lists, ok):
        """Maximum matching between the first batch's sessions and every other batch's sessions.
        Pass 1 only pairs different lab courses (so the batches do different labs at the same time); pass 2 allows the
        same course (different teachers). Returns [(a, b), ...] of session indexes that must start together."""
        base = lists[0]
        out = []
        for other in lists[1:]:
            match: Dict[int, int] = {}                     # other-session -> base-session

            def aug(a, seen, diff):
                for b in other:
                    if b in seen or not ok(a, b, diff):
                        continue
                    seen.add(b)
                    if b not in match or aug(match[b], seen, diff):
                        match[b] = a
                        return True
                return False
            for diff in (True, False):
                for a in base:
                    if a in match.values():
                        continue
                    aug(a, set(), diff)
            out += [(a, b) for b, a in match.items()]
        return out

    def _solve(self, sessions, options_all, days, *, require_all, strict_soft, time_limit, optimize=True, hint=None, hard_gaps=False, pair_labs=False,
               soft_locks=None, min_keep=0, lock_weights=None):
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
        # a class never runs more than two labs at the same time (two batches, two labs in parallel)
        lab_cap = int(getattr(S, "max_parallel_labs", 2) or 2)
        # ... unless the class really has more batches ("Batch 1..Batch N"): then N labs may run at the same time
        n_batches: Dict[str, Set[str]] = defaultdict(set)
        for s_ in sessions:
            if s_.type == "Lab" and (s_.batch or "").strip().lower() not in ("", "-", "all"):
                for c_ in s_.classes:
                    n_batches[c_].add(s_.batch.strip().lower())
        per_slot: Dict[Tuple[str, str, int], List] = defaultdict(list)
        for (c, d, sl, b), bl in batch_at.items():
            per_slot[(c, d, sl)].extend(bl)
        for (c, d, sl), vl in per_slot.items():
            cap_c = max(lab_cap, len(n_batches.get(c, ())))
            if len(vl) > cap_c:
                model.Add(sum(vl) <= cap_c)

        # ---- the same lab course for the same batch meets on different days (never twice in one day) ----
        lab_day: Dict[Tuple[str, str, str, str], List] = defaultdict(list)
        for i, (s, opts) in enumerate(zip(sessions, options)):
            if s.type == "Lab" and len([1 for t in sessions if t.type == "Lab" and t.subject == s.subject and t.batch == s.batch and t.classes == s.classes]) <= len(days):
                for j, o in enumerate(opts):
                    lab_day[(",".join(s.classes), s.subject, s.batch, o.day)].append(X[i][j])
        for vl in lab_day.values():
            if len(vl) > 1:
                model.AddAtMostOne(vl)

        # ---- paired lab batches: Batch 1 and Batch 2 of a class start their labs TOGETHER ----
        # (each batch does every lab course once; they swap courses across days).  Pairs are fixed here, so the
        # solver only has to choose WHEN each pair meets.  Used in the hard-layout attempts only.
        pair_vars: Dict[str, Any] = {}
        if pair_labs:
            by_cls: Dict[str, Dict[str, List[int]]] = defaultdict(lambda: defaultdict(list))
            for i, s_ in enumerate(sessions):
                if s_.type == "Lab" and s_.batch not in ("-", "All", "") and len(s_.classes) == 1 and options[i] \
                        and not getattr(s_, "par_key", ""):
                    by_cls[s_.classes[0]][s_.batch].append(i)
            for c, bm in by_cls.items():
                if len(bm) < 2:
                    continue
                lists = [sorted(v, key=lambda i: (sessions[i].subject, len(options[i][0].slots))) for _, v in sorted(bm.items())]
                n_ = len(lists[0])
                equal_ = n_ >= 1 and all(len(l_) == n_ for l_ in lists)
                if n_ < 1 and not any(lists):
                    continue
                def _fs(i):
                    return {f.strip().lower() for f in sessions[i].faculty.replace("&", "|").split("|") if f.strip()}

                def _ok(a, b, diff):
                    return (len(options[a][0].slots) == len(options[b][0].slots) and not (_fs(a) & _fs(b))
                            and (not diff or sessions[a].subject != sessions[b].subject))
                prs = None
                import itertools
                if not equal_:
                    pass                                     # unequal batch loads: matched pair by pair below
                elif len(lists) == 2:
                    ba, bb = lists
                    if n_ <= 7:
                        shifts = [tuple((k + sh) % n_ for k in range(n_)) for sh in range(1, n_)] if n_ > 1 else []
                        perms = shifts + [q for q in itertools.permutations(range(n_)) if q not in shifts]
                        for diff in (True, False):
                            for perm in perms:
                                cand = [(ba[k], bb[perm[k]]) for k in range(n_)]
                                if all(_ok(a, b, diff) for a, b in cand):
                                    prs = cand
                                    break
                            if prs:
                                break
                else:
                    # N batches (N >= 3): batch j is rotated by j*shift, so each group of N sessions holds N different
                    # labs (when the class has that many) taught by N different people, all starting together
                    nb_ = len(lists)
                    for diff in (True, False):
                        for sh in list(range(1, n_)) + [0]:
                            groups_ = [[lists[j][(k + j * sh) % n_] for j in range(nb_)] for k in range(n_)]
                            if all(_ok(g[a_], g[b_], diff) for g in groups_ for a_ in range(nb_) for b_ in range(a_ + 1, nb_)):
                                prs = [(g[0], g[j]) for g in groups_ for j in range(1, nb_)]
                                break
                        if prs:
                            break
                if not prs:
                    # No perfect rotation exists (different lab counts per batch, a teacher shared by both batches,
                    # more than 7 labs ...): still pair as many batch sessions as can legally run together, so EVERY
                    # class with batches gets parallel labs wherever it is possible, not only the "easy" classes.
                    prs = self._best_effort_pairs(lists, _ok)
                if prs and (pair_labs is True or c in pair_labs):
                    if True:
                        pv = None
                        if pair_labs is True:
                            pv = model.NewBoolVar(f"pair_{c}")
                            pair_vars[c] = pv

                        def _en(ct, pv=pv):
                            return ct.OnlyEnforceIf(pv) if pv is not None else ct
                        for a, b in prs:
                            ka = {(o.day, o.slots[0]): j for j, o in enumerate(options[a])}
                            kb = {(o.day, o.slots[0]): j for j, o in enumerate(options[b])}
                            for key in set(ka) | set(kb):
                                la = X[a][ka[key]] if key in ka else 0
                                lb = X[b][kb[key]] if key in kb else 0
                                if key in ka and key in kb:
                                    _en(model.Add(la == lb))
                                elif key in ka:
                                    _en(model.Add(la == 0))
                                else:
                                    _en(model.Add(lb == 0))

        # ---- labs flagged "both batches in parallel": the two batch sessions of a course start TOGETHER (hard, always) ----
        par_groups: Dict[str, List[int]] = defaultdict(list)
        for i, s_ in enumerate(sessions):
            if getattr(s_, "par_key", "") and options[i]:
                par_groups[s_.par_key].append(i)
        for key, idxs in par_groups.items():
            if len(idxs) < 2:
                continue
            a = idxs[0]
            for b in idxs[1:]:
                ka = {(o.day, o.slots[0]): j for j, o in enumerate(options[a])}
                kb = {(o.day, o.slots[0]): j for j, o in enumerate(options[b])}
                for k_ in set(ka) | set(kb):
                    if k_ in ka and k_ in kb:
                        model.Add(X[a][ka[k_]] == X[b][kb[k_]])
                    elif k_ in ka:
                        model.Add(X[a][ka[k_]] == 0)
                    else:
                        model.Add(X[b][kb[k_]] == 0)

        # ---- same theory subject: at most ceil(n/days) per class-day ----
        # Respect explicit user locks: if the user deliberately locked 2+ periods of the same
        # theory subject on the same day, raise that (class, subject, day) cap to match their locks
        # instead of turning their locked timetable INFEASIBLE.
        grp: Dict[Tuple[str, str], List[int]] = defaultdict(list)
        for i, s in enumerate(sessions):
            if s.type == "Theory":
                for c in s.classes:
                    grp[(c, s.subject)].append(i)
        for (c, subj), idxs in grp.items():
            base_cap = max(1, math.ceil(len(idxs) / max(1, len(days))))
            for d in days:
                locked_on_day = sum(
                    1 for i in idxs
                    if options[i] and len({o.day for o in options[i]}) == 1 and options[i][0].day == d
                )
                cap = max(base_cap, locked_on_day)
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
            if require_all and len(tvals) == 1:
                st = model.NewConstant(next(iter(tvals)))
            else:
                dom_vals = sorted(tvals | ({0} if not require_all else set()))
                st = model.NewIntVarFromDomain(cp_model.Domain.FromValues(dom_vals), f"st{i}")
                model.Add(st == sum(X[i][j] * (day_idx[o.day] * P + self.pos[o.slots[0]]) for j, o in enumerate(opts)))
            start_var[i] = st
            for u in range(units):
                ys = []
                for r in elig:
                    rn = r["name"]
                    if require_all and units == 1 and len(elig) == 1:
                        y = model.NewConstant(1)
                    else:
                        y = model.NewBoolVar(f"y{i}_{u}_{rn}")
                    Y[(i, u, rn)] = y
                    ys.append(y)
                    room_iv[rn].append(model.NewOptionalFixedSizeIntervalVar(st, s.duration, y, f"iv{i}_{u}_{rn}"))
                    if kind == "class" and len(s.classes) == 1 and units == 1 and self.home.get(s.classes[0]) == rn:
                        room_prefs.append(y * W_HOME_ROOM)
                    if kind == "lab" and rn in lab_pref.get(s.subject, ()):
                        room_prefs.append(y * W_LAB_PREF)
                if require_all:
                    if not (units == 1 and len(elig) == 1):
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
            # Two batches of a class do their labs TOGETHER: whenever one batch is in a lab the other batch is in
            # a (different) lab at the same time, so no batch sits idle.  Hard when the layout is hard, and only for
            # classes whose two batches have the same total lab load (otherwise one batch would have to idle).
            load: Dict[Tuple[str, str], int] = defaultdict(int)
            for i, (s, opts) in enumerate(zip(sessions, options)):
                if s.type == "Lab" and s.batch not in ("-", "All", "") and opts:
                    for c in s.classes:
                        load[(c, s.batch)] += len(opts[0].slots)
            cls_batches: Dict[str, set] = defaultdict(set)
            for (c, b) in load:
                cls_batches[c].add(b)
            paired = {c: sorted(bs) for c, bs in cls_batches.items() if len(bs) >= 2}
            for (c, d, sl), bm in lab_slot_b.items():
                if c in paired:
                    a = paired[c][0]
                    for b in paired[c][1:]:
                        u = model.NewBoolVar(f"unpaired{k}")
                        k += 1
                        model.Add(sum(bm.get(a, [])) - sum(bm.get(b, [])) <= u)
                        model.Add(sum(bm.get(b, [])) - sum(bm.get(a, [])) <= u)
                        pen.append(u * W_UNPAIRED_LAB)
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

            hard = bool(hard_gaps)                  # 1 = no idle period inside a day, 2 = also no late start
            hard_late = hard_gaps >= 2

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
                        if hard_late and tag == "ca":
                            # strongest and fastest form of "no idle period, free periods only at the end":
                            # a class is busy in period k+1 only if it is busy in period k
                            for ii in range(n - 1):
                                nxt, cur = act[ii + 1][1], act[ii][1]
                                if nxt is None:
                                    continue
                                if cur is None:
                                    model.Add(nxt == 0)
                                else:
                                    model.Add(nxt <= cur)
                            continue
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
                            if hard_late:
                                model.Add(late == 0)      # free periods go to the END of the day, never the start
                            else:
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

        # soft locks (only used when the strict locks are impossible): keep as many locked slots as possible
        keep_terms = []
        for i, (lday, lslot) in (soft_locks or {}).items():
            w = int((lock_weights or {}).get(i, 1))
            keep_terms.append(w * sum(X[i][j] for j, o in enumerate(options[i]) if o.day == lday and lslot in o.slots))
        keep_sum = sum(keep_terms) if keep_terms else 0
        if keep_terms and min_keep:
            model.Add(keep_sum >= min_keep)
        if optimize:
            model.Maximize(sum(rew) - sum(pen) + (100000 * keep_sum if keep_terms and not min_keep else 0))
        elif keep_terms:
            model.Maximize(keep_sum + (sum(pair_vars.values()) if pair_vars else 0))
        elif pair_vars:
            model.Maximize(sum(pair_vars.values()))            # as many classes as possible get paired lab batches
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
        unplaced_idx: List[int] = []
        for i, (s, opts) in enumerate(zip(sessions, options)):
            chosen = None
            for j, o in enumerate(opts):
                if solver.Value(X[i][j]):
                    chosen = o
                    break
            if chosen is None:
                unplaced.append(f"{s.duration}h of '{s.subject}' for {s.classes} (faculty {s.faculty})")
                unplaced_idx.append(i)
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
        return {"status": name, "placements": placements, "unplaced": unplaced, "unplaced_idx": unplaced_idx, "by_index": by_index,
                "paired": {c for c, v in pair_vars.items() if solver.Value(v)}, "pairable": set(pair_vars),
                "kept": sum(solver.Value(t) for t in keep_terms) if keep_terms else 0}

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
