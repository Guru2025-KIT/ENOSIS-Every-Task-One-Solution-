"""
Smart move / swap of a lecture or lab block in a finished timetable.

The faculty drags a lecture (or a lab block) to another period. This module
  * moves the WHOLE block (a 2-period lab or continuous lecture never splits),
  * moves combined / parallel lectures (same subject + teacher in several classes) together,
  * swaps the displaced block into the freed period (or the nearest free place),
  * automatically relocates any OTHER lecture that would now double-book a teacher,
  * re-assigns rooms that would clash (never touches a locked slot),
  * refuses (and changes nothing) when a locked slot is involved or no clash-free layout exists.

Pure functions on plain dicts, no database. Independent of the solver. Nothing about any real
class, teacher or subject is hard-coded.
"""
from __future__ import annotations

import copy
import re
from collections import defaultdict
from typing import Any, Dict, List, Optional, Set, Tuple

from app.services.timetable_audit import canon_person
from app.services.timetable_pdf import _parts

Grids = Dict[str, Dict[str, List[str]]]
FREE = {"", "free", "-", "--", "none", "break"}
UNASSIGNED_ROOM = "To be assigned"
MAX_CASCADE = 40


def _norm(s: Any) -> str:
    return re.sub(r"[^a-z0-9]+", " ", str(s or "").lower()).strip()


def is_free(cell: Any) -> bool:
    return (not cell) or _norm(cell[0] if len(cell) else "") in FREE


def _cell(grid: Dict[str, List[str]], day: str, slot: int) -> List[str]:
    c = grid.get(f"{day}_{slot}")
    c = list(c) if c else []
    return c + [""] * (4 - len(c))


def _free_cell() -> List[str]:
    return ["Free", "", "", ""]


def _sig(cell: List[str]) -> Tuple[str, str]:
    return (_norm(cell[0]), _norm(cell[1]))


def _people(cell: List[str], i: int) -> List[str]:
    """Teachers of part i of a cell ("A | B" = parallel parts, "A & B" = co-teachers)."""
    facs = _parts(cell[1])
    if not facs:
        return []
    f = facs[i] if len(facs) > i and len(_parts(cell[0])) > 1 else (facs[0] if len(facs) == 1 else ", ".join(facs))
    return [canon_person(p) for p in re.split(r"\s*(?:&|,)\s*", f) if canon_person(p)
            and canon_person(p) not in ("tba", "staff", "unassigned faculty", "unassigned")]


class Ctx:
    def __init__(self, days: List[str], time_slots: List[Dict[str, Any]], locks: List[Dict[str, Any]],
                 rooms: Optional[List[Dict[str, Any]]] = None):
        self.days = list(days)
        runs: List[List[int]] = []
        cur: List[int] = []
        for s in time_slots:
            if s.get("is_break"):
                if cur:
                    runs.append(cur)
                cur = []
            else:
                n = int(s.get("slot_number", s.get("lecture_number", 0)) or 0)
                if n:
                    cur.append(n)
        if cur:
            runs.append(cur)
        self.runs = runs
        self.slots = [n for r in runs for n in r]
        self.locks = locks or []
        self.rooms = rooms or []

    def run_pos(self, slot: int) -> Optional[Tuple[int, int]]:
        for ri, r in enumerate(self.runs):
            if slot in r:
                return ri, r.index(slot)
        return None

    def window(self, start: int, length: int) -> Optional[List[int]]:
        rp = self.run_pos(start)
        if not rp:
            return None
        r = self.runs[rp[0]]
        w = r[rp[1]: rp[1] + length]
        return w if len(w) == length else None

    def all_windows(self, length: int) -> List[List[int]]:
        out = []
        for r in self.runs:
            for i in range(0, len(r) - length + 1):
                out.append(r[i:i + length])
        return out

    def locked(self, cls: str, day: str, slot: int, subject: str = "") -> bool:
        """A slot is locked only while the locked subject is really in it (same rule as the app)."""
        cn = _norm(cls)
        sn = _norm(subject)
        for c in self.locks:
            if not any(str(d).lower() == day.lower() for d in c.get("days", [])):
                continue
            if slot not in [int(x) for x in c.get("slotNumbers", [])]:
                continue
            if not any(_norm(x) == cn for x in c.get("classNames", [])):
                continue
            if not sn or sn in FREE:
                continue
            names = [_norm(x) for x in c.get("subjectNames", []) if _norm(x)]
            if not names:
                return True
            if any(n in sn or sn in n for n in names):
                return True
        return False


# ───────────────────────── blocks ─────────────────────────
def block_at(grid: Dict[str, List[str]], ctx: Ctx, day: str, slot: int) -> List[int]:
    """Consecutive periods (same run, no break between) holding the same subject + teacher."""
    c = _cell(grid, day, slot)
    if is_free(c):
        return []
    rp = ctx.run_pos(slot)
    if not rp:
        return [slot]
    r = ctx.runs[rp[0]]
    sg = _sig(c)
    lo = hi = rp[1]
    while lo > 0 and not is_free(_cell(grid, day, r[lo - 1])) and _sig(_cell(grid, day, r[lo - 1])) == sg:
        lo -= 1
    while hi < len(r) - 1 and not is_free(_cell(grid, day, r[hi + 1])) and _sig(_cell(grid, day, r[hi + 1])) == sg:
        hi += 1
    return r[lo: hi + 1]


def _place_free(grid: Dict[str, List[str]], ctx: Ctx, cls: str, length: int, prefer_day: str,
                prefer_slots: List[int], taken: Set[Tuple[str, int]]) -> Optional[Tuple[str, List[int]]]:
    """A free window for a displaced block: the freed periods first, then the same day, then other days."""
    def free_ok(d, w):
        return all(is_free(_cell(grid, d, s)) and (d, s) not in taken and not _has_lock_slot(ctx, cls, d, s) for s in w)

    wins = ctx.all_windows(length)
    cand = []
    di = ctx.days.index(prefer_day) if prefer_day in ctx.days else 0
    for d in ctx.days:
        for w in wins:
            if not free_ok(d, w):
                continue
            inside = all(s in prefer_slots for s in w) and d == prefer_day
            # keep the day tight: prefer a window that touches the busy periods (no idle hole)
            used = [s for s in ctx.slots if not is_free(_cell(grid, d, s)) or (d, s) in taken]
            touches = (not used) and w[0] == ctx.slots[0] or any(
                ctx.slots.index(w[0]) - 1 == ctx.slots.index(u) or ctx.slots.index(w[-1]) + 1 == ctx.slots.index(u)
                for u in used)
            cand.append(((0 if inside else 1), (0 if touches else 1), abs(ctx.days.index(d) - di), ctx.slots.index(w[0]), d, w))
    if not cand:
        return None
    cand.sort(key=lambda x: x[:4])
    return cand[0][4], cand[0][5]


def _has_lock_slot(ctx: Ctx, cls: str, day: str, slot: int) -> bool:
    cn = _norm(cls)
    for c in ctx.locks:
        if any(str(d).lower() == day.lower() for d in c.get("days", [])) \
                and slot in [int(x) for x in c.get("slotNumbers", [])] \
                and any(_norm(x) == cn for x in c.get("classNames", [])):
            return True
    return False


def relocate(grid: Dict[str, List[str]], ctx: Ctx, cls: str, src_day: str, S: List[int], dst_day: str,
             T: List[int], notes: List[str]) -> Optional[str]:
    """Move block S -> T inside one class grid (mutates). Returns an error text, or None."""
    if len(S) != len(T):
        return "internal: block length mismatch"
    if src_day == dst_day and S == T:
        return None
    moving = [_cell(grid, src_day, s) for s in S]
    subj = moving[0][0]
    if any(ctx.locked(cls, src_day, s, moving[i][0]) for i, s in enumerate(S)):
        return f"'{subj}' is locked in {cls} and cannot be moved."
    Sset = {(src_day, s) for s in S}
    displaced: List[Tuple[str, List[int], List[List[str]]]] = []
    seen: Set[Tuple[str, int]] = set()
    for t in T:
        if (dst_day, t) in seen or (dst_day, t) in Sset:
            continue
        c = _cell(grid, dst_day, t)
        if is_free(c):
            continue
        b = block_at(grid, ctx, dst_day, t)
        if any((dst_day, x) in Sset for x in b):
            return f"'{c[0]}' overlaps the lecture being moved in {cls}; drop it on a different period."
        for x in b:
            seen.add((dst_day, x))
        displaced.append((dst_day, b, [_cell(grid, dst_day, x) for x in b]))
    for d, b, cells in displaced:
        for x, cc in zip(b, cells):
            if ctx.locked(cls, d, x, cc[0]):
                return (f"'{cc[0]}' is locked at {d} period {x} in {cls}, so '{subj}' cannot be placed there. "
                        f"Unlock it or choose another period.")
    # apply
    for s in S:
        grid[f"{src_day}_{s}"] = _free_cell()
    for d, b, _ in displaced:
        for x in b:
            grid[f"{d}_{x}"] = _free_cell()
    for t, c in zip(T, moving):
        grid[f"{dst_day}_{t}"] = list(c)
    taken: Set[Tuple[str, int]] = {(dst_day, t) for t in T}
    for d, b, cells in displaced:
        spot = _place_free(grid, ctx, cls, len(b), src_day, S, taken)
        if not spot:
            return f"No free period in {cls} to move '{cells[0][0]}' to (it would have to leave its place for '{subj}')."
        d2, w = spot
        for x, c in zip(w, cells):
            grid[f"{d2}_{x}"] = list(c)
            taken.add((d2, x))
        notes.append(f"{cls}: '{cells[0][0]}' moved from {d} period {b[0]} to {d2} period {w[0]}.")
    return None


# ───────────────────────── violations ─────────────────────────
def violations(grids: Grids, ctx: Ctx) -> Set[Tuple]:
    fac: Dict[Tuple[str, int, str], Set[str]] = defaultdict(set)
    room: Dict[Tuple[str, int, str], Set[Tuple[str, str]]] = defaultdict(set)
    for cls, g in grids.items():
        for d in ctx.days:
            for s in ctx.slots:
                c = _cell(g, d, s)
                if is_free(c):
                    continue
                n = max(1, len(_parts(c[0])))
                subs = _parts(c[0]) or [c[0]]
                rooms = _parts(c[2])
                for i in range(n):
                    sid = _norm(subs[i] if i < len(subs) else subs[0])
                    for p in _people(c, i):
                        fac[(d, s, p)].add(sid)
                    r = rooms[i] if len(rooms) > i else (rooms[0] if len(rooms) == 1 else "")
                    if r and _norm(r) != _norm(UNASSIGNED_ROOM):
                        fp = _norm(_parts(c[1])[i] if len(_parts(c[1])) > i else c[1])
                        room[(d, s, _norm(r))].add((sid, fp))
    out: Set[Tuple] = set()
    for (d, s, p), subs in fac.items():
        if len(subs) > 1:
            out.add(("faculty", d, s, p))
    for (d, s, r), ses in room.items():
        if len(ses) > 1:
            out.add(("room", d, s, r))
    return out


def describe(v: Tuple, grids: Grids, ctx: Ctx) -> str:
    kind, d, s, who = v
    where = [f"{cls} ({_cell(g, d, s)[0]})" for cls, g in grids.items() if not is_free(_cell(g, d, s))
             and (who in [canon_person(x) for x in re.split(r"\s*(?:&|,|\|)\s*", _cell(g, d, s)[1])] if kind == "faculty"
                  else who in [_norm(x) for x in _parts(_cell(g, d, s)[2])])]
    label = "Teacher" if kind == "faculty" else "Room"
    return f"{label} '{who}' would be in two places at {d} period {s}: " + "; ".join(where)


# ───────────────────────── group helpers ─────────────────────────
def group_of(grids: Grids, ctx: Ctx, cls: str, day: str, S: List[int]) -> List[str]:
    """Classes holding the same subject + teacher in exactly the same periods (combined / parallel lectures)."""
    base = [_sig(_cell(grids[cls], day, s)) for s in S]
    out = [cls]
    for o, g in grids.items():
        if o == cls:
            continue
        if all(not is_free(_cell(g, day, s)) and _sig(_cell(g, day, s)) == b for s, b in zip(S, base)) \
                and block_at(g, ctx, day, S[0]) == S:
            out.append(o)
    return out


def _changed_cells(old: Grids, new: Grids) -> List[Tuple[str, str]]:
    ch = []
    for cls in new:
        for k, v in new[cls].items():
            if list(v) != list(old.get(cls, {}).get(k, ["Free", "", "", ""])):
                ch.append((cls, k))
        for k in old.get(cls, {}):
            if k not in new[cls]:
                ch.append((cls, k))
    return ch


def _move_group(grids: Grids, ctx: Ctx, members: List[str], day: str, S: List[int], dst_day: str, T: List[int],
                notes: List[str]) -> Optional[str]:
    for m in members:
        e = relocate(grids[m], ctx, m, day, S, dst_day, T, notes)
        if e:
            return e
    return None


def _room_fix(grids: Grids, ctx: Ctx, cells: Set[Tuple[str, str]], notes: List[str]) -> None:
    """Give a clashing room to a free one of the same kind; never changes day/period."""
    lab_rooms = {r["name"] for r in ctx.rooms if str(r.get("type", "")).lower().startswith("lab")} if ctx.rooms else set()
    cls_rooms = {r["name"] for r in ctx.rooms if not str(r.get("type", "")).lower().startswith("lab")} if ctx.rooms else set()
    if not ctx.rooms:
        for g in grids.values():
            for c in g.values():
                c = list(c) + [""] * (4 - len(c))
                for r in _parts(c[2]):
                    if _norm(r) == _norm(UNASSIGNED_ROOM) or not r:
                        continue
                    (lab_rooms if _parts(c[3]) and _norm(c[3]) not in ("all", "") else cls_rooms).add(r)
        cls_rooms -= lab_rooms

    def used(day, slot):
        u: Set[str] = set()
        for g in grids.values():
            for r in _parts(_cell(g, day, slot)[2]):
                u.add(_norm(r))
        return u

    for _ in range(3):
        bad = {v for v in violations(grids, ctx) if v[0] == "room"}
        if not bad:
            return
        for (_, d, s, r) in sorted(bad):
            for cls, k in sorted(cells):
                dd, ss = k.rsplit("_", 1)
                if dd != d or int(ss) != s:
                    continue
                c = _cell(grids[cls], d, s)
                rooms = _parts(c[2])
                if not rooms or r not in [_norm(x) for x in rooms]:
                    continue
                blk = block_at(grids[cls], ctx, d, s)
                lab = bool(_parts(c[3])) and _norm(c[3]) not in ("all",)
                pool = sorted(lab_rooms if lab else cls_rooms)
                new = UNASSIGNED_ROOM
                for cand in pool:
                    if all(_norm(cand) not in used(d, b) for b in blk):
                        new = cand
                        break
                for b in blk:
                    cc = _cell(grids[cls], d, b)
                    rr = _parts(cc[2])
                    cc[2] = " | ".join(new if _norm(x) == r else x for x in rr)
                    grids[cls][f"{d}_{b}"] = cc
                notes.append(f"{cls}: room for '{c[0]}' at {d} period {blk[0]} changed to {new} to avoid a clash.")
                break


def _locked_sessions_in(grids: Grids, ctx: Ctx, cls: str, d: str, slots: List[int]) -> bool:
    return any(ctx.locked(cls, d, s, _cell(grids[cls], d, s)[0]) for s in slots)


def smart_move(grids: Grids, class_name: str, source_key: str, target_key: str, days: List[str],
               time_slots: List[Dict[str, Any]], locks: Optional[List[Dict[str, Any]]] = None,
               rooms: Optional[List[Dict[str, Any]]] = None) -> Dict[str, Any]:
    """Return {ok, error?, timetable (changed classes only), changed [{class,key,cell}], notes}."""
    ctx = Ctx(days, time_slots, locks or [], rooms)
    work: Grids = {c: {k: list(v) for k, v in g.items()} for c, g in grids.items()}
    fail = lambda m: {"ok": False, "error": m, "timetable": {}, "changed": [], "notes": []}  # noqa: E731
    if class_name not in work:
        return fail(f"Unknown class {class_name}.")
    try:
        sd, ss = source_key.rsplit("_", 1)
        dd, ds = target_key.rsplit("_", 1)
        ss, ds = int(ss), int(ds)
    except Exception:
        return fail("Invalid period.")
    if sd not in ctx.days or dd not in ctx.days or ctx.run_pos(ss) is None or ctx.run_pos(ds) is None:
        return fail("That is not a teaching period.")
    S = block_at(work[class_name], ctx, sd, ss)
    if not S:
        return fail("There is no lecture in the period you dragged.")
    offset = S.index(ss)
    ri, pos = ctx.run_pos(ds)
    run = ctx.runs[ri]
    # the dropped period is where the same period of the block should land; if the block does not fit
    # there, use the nearest window of the same length that contains the dropped period
    starts = [pos - offset] + sorted((x for x in range(pos - len(S) + 1, pos + 1) if x != pos - offset),
                                     key=lambda x: abs(x - (pos - offset)))
    T = None
    for t0 in starts:
        if t0 >= 0 and t0 + len(S) <= len(run):
            T = run[t0: t0 + len(S)]
            break
    if T is None:
        return fail(f"'{_cell(work[class_name], sd, ss)[0]}' needs {len(S)} periods in a row and does not fit there "
                    f"(a break or the end of the day is in the way).")
    if sd == dd and S == T:
        return {"ok": True, "timetable": {}, "changed": [], "notes": ["Nothing to change."], "error": None}
    members = group_of(work, ctx, class_name, sd, S)
    subj = _cell(work[class_name], sd, S[0])[0]
    for m in members:
        if _locked_sessions_in(work, ctx, m, sd, S):
            return fail(f"Locked: '{subj}' is locked for {m} and cannot be moved. Unlock it in the lock screen first.")
    baseline = violations(work, ctx)
    notes: List[str] = []
    e = _move_group(work, ctx, members, sd, S, dd, T, notes)
    if e:
        return fail(e)
    frozen = {(m, dd, t) for m in members for t in T}

    def new_v():
        return violations(work, ctx) - baseline

    it = 0
    while True:
        bad = sorted(v for v in new_v() if v[0] == "faculty")
        if not bad:
            break
        it += 1
        if it > MAX_CASCADE:
            return fail("Could not find a clash-free arrangement: " + describe(bad[0], work, ctx))
        kind, d, s, who = bad[0]
        victims = []
        for cls, g in work.items():
            c = _cell(g, d, s)
            if is_free(c) or (cls, d, s) in frozen:
                continue
            if who in [canon_person(x) for x in re.split(r"\s*(?:&|,|\|)\s*", c[1])]:
                victims.append(cls)
        if not victims:
            return fail("Could not find a clash-free arrangement: " + describe(bad[0], work, ctx))
        vcls = victims[0]
        VS = block_at(work[vcls], ctx, d, s)
        vmembers = [m for m in group_of(work, ctx, vcls, d, VS) if (m, d, VS[0]) not in frozen]
        vsubj = _cell(work[vcls], d, VS[0])[0]
        if any(_locked_sessions_in(work, ctx, m, d, VS) for m in vmembers):
            return fail(f"Teacher '{who}' is already teaching '{vsubj}' in {vcls} at {d} period {s}, and that slot is "
                        f"locked. Choose another period or unlock it.")
        before = len(new_v())
        best = None
        order = [(sd, [x for x in S][:len(VS)])] if len(S) == len(VS) else []
        cands = []
        for dy in ctx.days:
            for w in ctx.all_windows(len(VS)):
                if dy == d and w == VS:
                    continue
                cands.append((0 if (dy == sd and w[0] == S[0]) else 1, abs(ctx.days.index(dy) - ctx.days.index(d)),
                              abs(ctx.slots.index(w[0]) - ctx.slots.index(VS[0])), dy, w))
        cands.sort(key=lambda x: x[:3])
        for _, _, _, dy, w in cands:
            if any((m, dy, x) in frozen for m in vmembers for x in w):
                continue
            trial = {c: {k: list(v) for k, v in g.items()} for c, g in work.items()}
            tn: List[str] = []
            if _move_group(trial, ctx, vmembers, d, VS, dy, w, tn):
                continue
            tv = violations(trial, ctx) - baseline
            if len(tv) < before and not (tv - (violations(work, ctx) - baseline)) :
                best = (trial, tn, dy, w)
                break
        if not best:
            return fail("Could not find a clash-free arrangement: " + describe(bad[0], work, ctx) +
                        ". Move one of them manually or change the teacher.")
        work.clear()
        work.update(best[0])
        notes.append(f"{', '.join(vmembers)}: '{vsubj}' moved from {d} period {VS[0]} to {best[2]} period {best[3][0]} "
                     f"to avoid a double booking of {who}.")
        notes.extend(best[1])
    changed_cells = set(_changed_cells(grids, work))
    _room_fix(work, ctx, changed_cells, notes)
    if (violations(work, ctx) - baseline):
        return fail("Could not find a clash-free arrangement: " + describe(sorted(violations(work, ctx) - baseline)[0], work, ctx))
    changed = _changed_cells(grids, work)
    out_tt: Dict[str, Dict[str, List[str]]] = {}
    ch_list = []
    for cls, k in changed:
        out_tt.setdefault(cls, {})[k] = list(work[cls].get(k, _free_cell()))
        ch_list.append({"class": cls, "key": k, "cell": list(work[cls].get(k, _free_cell()))})
    moved = [f"{', '.join(members)}: '{subj}' moved from {sd} period {S[0]} to {dd} period {T[0]}."]
    return {"ok": True, "error": None, "timetable": out_tt, "changed": ch_list, "notes": moved + notes}
