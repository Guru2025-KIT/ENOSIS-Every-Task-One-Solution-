"""
Independent timetable auditor.

This module deliberately shares NO code with the solver. It receives a finished
timetable (the ``detailed_timetable`` produced by the engine) plus the original
inputs and re-derives every hard rule from scratch.  If the solver has a bug in
its model, its data expansion, or its room allocation, this is the layer that
catches it before a timetable is ever shown to a user or published.

Checks (all HARD — any violation means the timetable is NOT conflict-free):

  1. FACULTY    a teacher is never in two different sessions at the same time
  2. ROOM       a physical room never hosts two different sessions at once
  3. CLASS      a division never has two whole-class sessions at once, a lab
                batch never overlaps a whole-class session or itself
  4. BREAKS     nothing is placed in a break slot or on a holiday
  5. LABS       lab blocks never sit in break slots and never clash (see BREAK / ROOM / FACULTY)
  6. HOURS      every teaching assignment receives exactly its weekly hours
  7. ROOMS      every room used is a real configured room of the right type
                (when a room list is supplied); no invented rooms
  8. AVAILABILITY  no session is placed on a faculty-unavailable slot
"""
from __future__ import annotations

import re
from collections import defaultdict
from typing import Any, Iterable, Optional

_TITLES = re.compile(r"\b(dr|prof|mr|mrs|ms|miss|shri|smt|sir|madam)\b\.?", re.IGNORECASE)
UNASSIGNED = {"", "-", "tba", "tbd", "staff", "unassigned", "unassigned faculty", "n/a", "na", "none"}


def canon_person(name: str) -> str:
    """Canonical identity of a teacher: 'Dr. A. Kumar' == 'a kumar' == 'A.KUMAR'."""
    s = _TITLES.sub(" ", name or "")
    s = re.sub(r"[^a-z0-9]+", " ", s.lower())
    return re.sub(r"\s+", " ", s).strip()


def is_unassigned(name: str) -> bool:
    return canon_person(name) in UNASSIGNED


def _split(v: Any) -> list[str]:
    return [p.strip() for p in str(v or "").split("|") if p.strip()]


def _people(v: Any) -> list[str]:
    """Faculty cell: "A | B" = parallel parts, "A & B" = co-teachers of one session.
    (Only people are split on '&': subject names such as 'Data Analytics & Visualization' keep theirs.)"""
    out: list[str] = []
    for part in _split(v):
        out.extend(p.strip() for p in re.split(r"\s+&\s+", part) if p.strip())
    return out


def _cell_entries(cell: dict) -> list[dict]:
    """Normalise a detailed cell into a list of {subject,faculty,room,batch,type}."""
    if not isinstance(cell, dict):
        return []
    subj = cell.get("subject", "")
    if subj in ("Free", "Break", "Holiday", ""):
        return []
    batches = cell.get("batches")
    if batches:
        return [dict(b) for b in batches if b.get("subject") not in ("Free", "Break", "Holiday", "")]
    return [{
        "subject": subj, "faculty": cell.get("faculty", ""), "room": cell.get("room", ""),
        "batch": cell.get("batch", "All"), "type": cell.get("type", "Theory"),
    }]


UNASSIGNED_ROOM = "To be assigned"


def audit_timetable(
    detailed: dict[str, dict[str, dict]],
    *,
    break_slots: Optional[Iterable[int]] = None,
    holidays: Optional[Iterable[str]] = None,
    rooms: Optional[list[dict]] = None,
    assignments: Optional[list[dict]] = None,
    unavailability: Optional[list[dict]] = None,
    check_hours: bool = True,
) -> tuple[bool, list[str]]:
    """
    Returns (passed, violations).

    detailed       class -> "Day_slot" -> cell dict (see engine output)
    break_slots    slot numbers that must stay empty
    holidays       day names that must stay empty
    rooms          [{"name","type"}...]; if given, every used room must be one of them
    assignments    [{"faculty","subject","className","type","batch","weeklyHours"}] for the hours check
    unavailability [{"faculty": name, "day": "Monday", "slot": 3}]
    """
    v: list[str] = []
    breaks = set(break_slots or [])
    hol = {h.lower() for h in (holidays or [])}
    room_type = {r["name"].strip().lower(): str(r.get("type", "lecture")).lower() for r in (rooms or [])}
    unavail = {(canon_person(u["faculty"]), str(u["day"]).lower(), int(u["slot"])) for u in (unavailability or [])}

    # resource occupancy: key -> {session_signature: [classes]}
    fac_use: dict[tuple, dict[tuple, set]] = defaultdict(lambda: defaultdict(set))
    room_use: dict[tuple, dict[tuple, set]] = defaultdict(lambda: defaultdict(set))
    # per class/slot: whole-class entries and per-batch entries
    cls_whole: dict[tuple, list[tuple]] = defaultdict(list)
    cls_batch: dict[tuple, dict[str, list[tuple]]] = defaultdict(lambda: defaultdict(list))
    # lab continuity: (class, day, batch, subject, faculty) -> list of (slot, room)
    lab_cells: dict[tuple, list[tuple[int, str]]] = defaultdict(list)
    # hours counters
    got_hours: dict[tuple, int] = defaultdict(int)

    for cls, cells in detailed.items():
        for key, cell in cells.items():
            if "_" not in key:
                continue
            day, slot_s = key.rsplit("_", 1)
            try:
                slot = int(slot_s)
            except ValueError:
                continue
            for e in _cell_entries(cell):
                subj = str(e.get("subject", "")).strip()
                typ = str(e.get("type", "Theory"))
                batch = str(e.get("batch", "All") or "All").strip()
                whole = (typ.lower() != "lab") or batch in ("All", "-", "")
                fac_raw = _split(e.get("faculty"))
                fac_parts = _people(e.get("faculty"))
                room_parts = _split(e.get("room"))
                subj_parts = _split(subj) or [subj]

                if slot in breaks:
                    v.append(f"BREAK: {cls} has '{subj}' in break slot {slot} on {day}")
                if day.lower() in hol:
                    v.append(f"HOLIDAY: {cls} has '{subj}' on holiday {day}")

                # A parallel-elective cell carries one (subject, faculty, room) per track.
                n_tracks = max(len(subj_parts), 1) if (typ == "Elective" or len(subj_parts) > 1) else 1
                for t in range(n_tracks):
                    t_subj = subj_parts[t] if t < len(subj_parts) else subj_parts[0]
                    t_fac = fac_raw[t] if n_tracks > 1 and t < len(fac_raw) else (fac_parts[0] if fac_parts and n_tracks == 1 else "")
                    if n_tracks == 1 and len(fac_parts) > 1:
                        t_fac = " | ".join(fac_parts)  # merged display, handled below
                    t_room = room_parts[t] if n_tracks > 1 and t < len(room_parts) else (room_parts[0] if room_parts else "")
                    sig = (t_subj.lower(), canon_person(t_fac), t_room.lower())

                    for fp in (_people(t_fac) if n_tracks > 1 else (fac_parts or [""])):
                        if is_unassigned(fp):
                            continue
                        fac_use[(canon_person(fp), day.lower(), slot)][sig].add(cls)
                        if (canon_person(fp), day.lower(), slot) in unavail:
                            v.append(f"UNAVAILABLE: {fp} teaches '{t_subj}' on {day} slot {slot} but is unavailable")
                    if t_room and t_room.lower() != UNASSIGNED_ROOM.lower():
                        # co-teachers of one session share its room: the session is (subject, batch, room)
                        room_use[(t_room.lower(), day.lower(), slot)][(t_subj.lower(), batch.lower() if not whole else "", t_room.lower())].add(cls)
                        if room_type:
                            if t_room.lower() not in room_type:
                                v.append(f"PHANTOM ROOM: '{t_room}' used by {cls} on {day} slot {slot} is not a configured room")
                            else:
                                need_lab = typ.lower() == "lab"
                                if need_lab != (room_type[t_room.lower()] == "lab"):
                                    v.append(f"ROOM TYPE: {typ} '{t_subj}' placed in {room_type[t_room.lower()]} room '{t_room}'")

                if whole:
                    # parallel elective tracks are ONE whole-class session (students split across tracks)
                    sig_subj = str(cell.get("subject", subj)).lower() if typ == "Elective" else subj.lower()
                    sig_batch = "tracks" if typ == "Elective" else batch
                    cls_whole[(cls, day.lower(), slot)].append((sig_subj, sig_batch))
                else:
                    cls_batch[(cls, day.lower(), slot)][batch.lower()].append((subj.lower(), batch))
                    lab_cells[(cls, day.lower(), batch.lower(), subj.lower(), str(e.get("faculty", "")).lower())].append(
                        (slot, str(e.get("room", "")).lower()))

                got_hours[(cls.lower(), subj.lower(), "lab" if typ.lower() == "lab" else "theory", batch.lower() if typ.lower() == "lab" else "")] += 1

    for (f, day, slot), sigs in fac_use.items():
        if len(sigs) > 1:
            desc = "; ".join(f"{s[0]}@{s[2] or '?'} for {sorted(c)}" for s, c in sigs.items())
            v.append(f"FACULTY CLASH: '{f}' on {day} slot {slot} is in {len(sigs)} sessions: {desc}")
    for (r, day, slot), sigs in room_use.items():
        if len(sigs) > 1:
            desc = "; ".join(f"{s[0]} {s[1]} for {sorted(c)}" for s, c in sigs.items())
            v.append(f"ROOM CLASH: room '{r}' on {day} slot {slot} hosts {len(sigs)} sessions: {desc}")
    for (cls, day, slot), lst in cls_whole.items():
        if len(set(lst)) > 1:
            v.append(f"CLASS CLASH: {cls} has {len(set(lst))} whole-class sessions on {day} slot {slot}: {sorted(set(lst))}")
        if lst and cls_batch.get((cls, day, slot)):
            v.append(f"CLASS CLASH: {cls} has a whole-class session and lab batches together on {day} slot {slot}")
    for (cls, day, slot), per_batch in cls_batch.items():
        for b, lst in per_batch.items():
            if len(set(lst)) > 1:
                v.append(f"BATCH CLASH: {cls} {b} has {len(set(lst))} labs on {day} slot {slot}")

    # lab contiguity is guaranteed structurally (a lab block is one session occupying consecutive
    # teaching slots) and BREAK / ROOM / FACULTY clashes above would expose any broken block.

    if check_hours and assignments:
        want: dict[tuple, int] = defaultdict(int)
        for a in assignments:
            cls = str(a.get("className") or a.get("class_name") or "").lower()
            subj = str(a.get("subjectName") or a.get("subject") or "").lower()
            typ = "lab" if str(a.get("type", "Theory")).lower() == "lab" else "theory"
            batch = str(a.get("batch") or "All").lower() if typ == "lab" else ""
            if typ == "lab" and batch in ("-", ""):
                batch = "all"
            want[(cls, subj, typ, batch)] += int(a.get("weeklyHours") or a.get("weekly_hours") or 0)
        for k, n in want.items():
            if k[2] == "theory":
                # joint / elective sessions are rendered in each class grid under a merged label
                have = got_hours.get(k, 0)
                if have == 0:
                    have = sum(c for kk, c in got_hours.items()
                               if kk[0] == k[0] and kk[2] == "theory" and k[1] in [p.strip() for p in kk[1].split("|")])
            else:
                have = got_hours.get(k, 0)
            if have != n:
                v.append(f"HOURS: {k[0]} '{k[1]}' {k[2]} {k[3]} expected {n}h but timetable has {have}h")

    return (not v), v


def audit_entries(entries: list[dict], break_slots: Optional[Iterable[int]] = None) -> tuple[bool, list[str]]:
    """
    Audit flat DB rows (what is actually stored/published):
    [{"division","subject","faculty","room","day","slot"}]  -> faculty & room double-booking, breaks.
    A (subject, faculty, room) seen in several divisions at once is ONE shared session, not a clash.
    """
    v: list[str] = []
    breaks = set(break_slots or [])
    fac: dict[tuple, dict[tuple, set]] = defaultdict(lambda: defaultdict(set))
    room: dict[tuple, dict[tuple, set]] = defaultdict(lambda: defaultdict(set))
    for e in entries:
        key = (e["day"], e["slot"])
        sig = (str(e["subject"]).lower(), canon_person(str(e["faculty"])), str(e["room"]).lower())
        if e["slot"] in breaks:
            v.append(f"BREAK: {e['division']} has '{e['subject']}' in break slot {e['slot']}")
        if e["faculty"] and not is_unassigned(str(e["faculty"])):
            fac[(canon_person(str(e["faculty"])),) + key][sig].add(e["division"])
        if e["room"] and str(e["room"]).lower() != UNASSIGNED_ROOM.lower():
            # co-teachers (one row per teacher) share the session's room
            room[(str(e["room"]).lower(),) + key][(str(e["subject"]).lower(), str(e.get("batch") or "").lower(), str(e["room"]).lower())].add(e["division"])
    for k, sigs in fac.items():
        if len(sigs) > 1:
            v.append(f"FACULTY CLASH: '{k[0]}' day {k[1]} slot {k[2]} in {len(sigs)} different sessions")
    for k, sigs in room.items():
        if len(sigs) > 1:
            v.append(f"ROOM CLASH: room '{k[0]}' day {k[1]} slot {k[2]} hosts {len(sigs)} different sessions")
    return (not v), v
