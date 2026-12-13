"""
Fill the empty periods of a finished timetable with chosen subjects (post-generation, never touches the solver).

Rules
  * only periods that are really empty are used; nothing that is already placed (or locked) is moved
  * the chosen subjects are laid out ALTERNATELY: two neighbouring periods never get the same subject
    (as long as the counts allow it; otherwise the unavoidable repeat is reported)
  * a teacher is never put in two places (checked against every class), a room is never double-booked
  * subjects without a teacher (library, mentoring ...) need no teacher or room
Pure functions on plain dicts. Nothing about any subject, teacher or class is hard-coded.
"""
from __future__ import annotations

import re
from collections import Counter
from typing import Any, Dict, List, Optional, Set, Tuple

from app.services.timetable_move import Ctx, UNASSIGNED_ROOM, _cell, _norm, _people, is_free, violations
from app.services.timetable_audit import canon_person

Grids = Dict[str, Dict[str, List[str]]]


def _busy(grids: Grids, ctx: Ctx, day: str, slot: int) -> Set[str]:
    out: Set[str] = set()
    for g in grids.values():
        c = _cell(g, day, slot)
        if is_free(c):
            continue
        for i in range(max(1, len(c[0].split(" | ")))):
            out.update(_people(c, i))
    return out


def _rooms_busy(grids: Grids, day: str, slot: int) -> Set[str]:
    out: Set[str] = set()
    for g in grids.values():
        c = _cell(g, day, slot)
        if not is_free(c):
            out.update(_norm(r) for r in c[2].split(" | ") if r.strip())
    return out


def fill_empty_slots(grids: Grids, class_name: str, subjects: List[Dict[str, Any]], days: List[str],
                     time_slots: List[Dict[str, Any]], locks: Optional[List[Dict[str, Any]]] = None,
                     rooms: Optional[List[Dict[str, Any]]] = None) -> Dict[str, Any]:
    ctx = Ctx(days, time_slots, locks or [], rooms)
    work: Grids = {c: {k: list(v) for k, v in g.items()} for c, g in grids.items()}
    fail = lambda m: {"ok": False, "error": m, "changed": [], "notes": [], "filled": 0, "unfilled": 0}  # noqa: E731
    if class_name not in work:
        return fail(f"Unknown class {class_name}.")
    want: Dict[str, int] = {}
    meta: Dict[str, Dict[str, Any]] = {}
    for s in subjects or []:
        name = str(s.get("subject") or s.get("name") or "").strip()
        n = int(s.get("lectures") or s.get("count") or 0)
        if name and n > 0:
            want[name] = want.get(name, 0) + n
            meta[name] = {"faculty": str(s.get("faculty") or "").strip(), "room": str(s.get("room") or "").strip()}
    if not want:
        return fail("Choose at least one subject and how many lectures it needs.")
    base = violations(work, ctx)

    # empty periods of this class, in timetable order
    free: List[Tuple[str, int]] = []
    for d in ctx.days:
        for s in ctx.slots:
            c = _cell(work[class_name], d, s)
            if is_free(c) and not any(
                    str(x).lower() == d.lower() and s in [int(y) for y in lk.get("slotNumbers", [])]
                    and any(_norm(z) == _norm(class_name) for z in lk.get("classNames", []))
                    for lk in ctx.locks for x in lk.get("days", [])):
                free.append((d, s))
    if not free:
        return fail("There are no empty periods in this class.")

    # home room of the class = its most used room
    used_rooms = Counter(r.strip() for c in work[class_name].values() if not is_free(c) and len(c) > 2
                         for r in c[2].split(" | ") if r.strip() and r.strip() != UNASSIGNED_ROOM)
    home = used_rooms.most_common(1)[0][0] if used_rooms else ""
    pool = sorted({r.strip() for g in work.values() for c in g.values() if not is_free(c) and len(c) > 2 and not (len(c) > 3 and c[3] not in ("", "All", "-"))
                   for r in c[2].split(" | ") if r.strip() and r.strip() != UNASSIGNED_ROOM})
    if rooms:
        pool = sorted({r["name"] for r in rooms if not str(r.get("type", "")).lower().startswith("lab")}) or pool

    remaining = dict(want)
    notes: List[str] = []
    placed: List[Tuple[str, int, str]] = []
    prev: Optional[Tuple[str, int, str]] = None
    for (d, s) in free:
        adj = prev is not None and prev[0] == d and ctx.slots.index(s) - ctx.slots.index(prev[1]) == 1 \
            and any(prev[1] in r and s in r for r in ctx.runs)
        busy = _busy(work, ctx, d, s)
        cands = []
        for name, left in remaining.items():
            if left <= 0:
                continue
            fac = meta[name]["faculty"]
            if fac and canon_person(fac) in busy:
                continue
            cands.append(name)
        if not cands:
            prev = None if not placed else prev
            continue
        diff = [n for n in cands if not (adj and prev and prev[2] == n)]
        pick_from = diff or cands
        if not diff and adj:
            notes.append(f"'{pick_from[0]}' ends up in two neighbouring periods on {d} because no other chosen subject is free then.")
        # the subject with most lectures left goes first (keeps the alternation possible to the end)
        pick = sorted(pick_from, key=lambda n: (-remaining[n], n))[0]
        fac = meta[pick]["faculty"]
        room = meta[pick]["room"]
        if fac and not room:
            taken = _rooms_busy(work, d, s)
            room = home if home and _norm(home) not in taken else next((r for r in pool if _norm(r) not in taken), UNASSIGNED_ROOM)
        work[class_name][f"{d}_{s}"] = [pick, fac, room, "All"]
        remaining[pick] -= 1
        prev = (d, s, pick)
        placed.append((d, s, pick))
    unfilled = sum(max(0, v) for v in remaining.values())
    if unfilled:
        left = ", ".join(f"{k}: {v}" for k, v in remaining.items() if v > 0)
        notes.append(f"Could not place {unfilled} lecture(s) ({left}): not enough empty periods, or the teacher is busy in the free ones.")
    if (violations(work, ctx) - base):
        return fail("Filling would create a clash; nothing was changed.")
    changed = [{"class": class_name, "key": f"{d}_{s}", "cell": list(work[class_name][f"{d}_{s}"])} for d, s, _ in placed]
    left_free = len(free) - len(placed)
    if left_free:
        notes.append(f"{left_free} period(s) are still empty.")
    return {"ok": True, "error": None, "changed": changed, "notes": notes, "filled": len(placed), "unfilled": unfilled,
            "empty_remaining": left_free}
