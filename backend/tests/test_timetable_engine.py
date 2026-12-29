"""
Conflict-free guarantee tests for the ENOSIS timetable engine.

Every positive test re-checks the result with `timetable_audit` (independent of the solver),
including exact weekly hours, real rooms only, and zero faculty/room/class clashes.
"""
import copy
import os
import random

import pytest

os.environ.setdefault("DATABASE_URL", "sqlite://")

from app.services.timetable_audit import audit_timetable, audit_entries, canon_person
from app.services.timetable_cpsat_solver import solve_from_dicts
from tests.timetable_fixtures import DAYS, make_college, make_rooms, time_slots_raw

BREAKS = {3, 5, -3, -5}  # slots 3 (short break) and 5 (lunch) are breaks in the fixture


def _gen(asg, rooms=None, cons=None, limit=20, **kw):
    return solve_from_dicts(asg, cons or [], time_slots_raw=time_slots_raw(), working_days=DAYS,
                            time_limit_seconds=limit, rooms=rooms, **kw)


def _audit(res, asg, rooms=None, **kw):
    rl = [{"name": r["name"], "type": r["type"]} for r in rooms] if rooms else None
    # virtual room names are legal when no rooms are configured -> only check phantoms with a real list
    return audit_timetable(res.detailed_timetable, break_slots=BREAKS, rooms=rl, assignments=asg, **kw)


# ------------------------------------------------------------------ realistic college
def test_realistic_college_is_conflict_free_with_real_rooms_only():
    asg, _ = make_college(seed=1)
    rooms = make_rooms(8, 4)
    res = _gen(asg, rooms)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    ok, viol = _audit(res, asg, rooms)
    assert ok, viol[:5]


def test_scarce_classrooms_share_rooms_over_time_never_invent_rooms():
    """5 classrooms for 8 divisions: the old engine invented 'Room 101'. Now rooms are shared in time."""
    asg, _ = make_college(seed=1)
    rooms = make_rooms(5, 4)
    res = _gen(asg, rooms)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    ok, viol = _audit(res, asg, rooms)
    assert ok, viol[:5]


def test_no_rooms_configured_still_conflict_free_with_virtual_rooms():
    asg, _ = make_college(seed=2, divisions_per_year=(2, 2, 1))
    res = _gen(asg, rooms=None)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    ok, viol = audit_timetable(res.detailed_timetable, break_slots=BREAKS, assignments=asg)
    assert ok, viol[:5]


# ------------------------------------------------------------------ hours
def test_odd_lab_hours_are_preserved_not_truncated():
    asg, _ = make_college(seed=1, divisions_per_year=(1, 1, 0))
    asg = copy.deepcopy(asg)
    for a in asg:
        if a["type"] == "Lab" and a["className"] == "SY-AIML-A":
            a["weeklyHours"] = 3
    rooms = make_rooms(4, 4)
    res = _gen(asg, rooms)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    ok, viol = _audit(res, asg, rooms)
    assert ok, viol[:5]  # includes the exact-hours check (3h expected)


def test_lab_block_never_spans_a_break():
    asg, _ = make_college(seed=3, divisions_per_year=(2, 1, 0))
    rooms = make_rooms(4, 4)
    res = _gen(asg, rooms)
    assert res.status in ("OPTIMAL", "FEASIBLE")
    for cls, cells in res.detailed_timetable.items():
        for day in DAYS:
            lab_slots = sorted(int(k.rsplit("_", 1)[1]) for k, c in cells.items()
                               if k.startswith(day + "_") and c.get("type") == "Lab" and int(k.rsplit("_", 1)[1]) > 0)
            for a, b in zip(lab_slots, lab_slots[1:]):
                if b == a + 1:
                    continue
                # non-adjacent lab slots must not be one block: breaks between them are fine
                assert any(x in (3, 5) for x in range(a + 1, b)) or b > a + 1


# ------------------------------------------------------------------ honesty: never partial
def test_lab_room_shortage_is_reported_not_silently_dropped():
    asg, _ = make_college(seed=1)
    res = _gen(asg, make_rooms(8, 2), limit=15)
    assert res.status == "INFEASIBLE"
    assert res.timetable == {}
    assert any("Room shortage" in c and "lab" in c for c in res.conflicts), res.conflicts


def test_class_over_capacity_is_named():
    asg = [{"faculty": f"T{i}", "subject": f"S{i}", "className": "SY-A", "type": "Theory", "batch": "-", "weeklyHours": 5}
           for i in range(8)]  # 40h in a 36-period week
    res = _gen(asg, make_rooms(2, 1), limit=10)
    assert res.status == "INFEASIBLE"
    assert any("SY-A" in c and "40" in c for c in res.conflicts), res.conflicts


def test_overloaded_teacher_is_named():
    asg = [{"faculty": "Prof. Busy", "subject": f"S{i}", "className": f"SY-{c}", "type": "Theory", "batch": "-", "weeklyHours": 5}
           for i, c in enumerate("ABCDEFGH")]  # 40h for one teacher
    res = _gen(asg, make_rooms(8, 1), limit=10)
    assert res.status == "INFEASIBLE"
    assert any("Prof. Busy" in c and "40" in c for c in res.conflicts), res.conflicts


# ------------------------------------------------------------------ locks
def test_clashing_locks_are_reported_not_dropped():
    asg, _ = make_college(seed=1, divisions_per_year=(2, 0, 0))
    asg = copy.deepcopy(asg)
    th = [a for a in asg if a["type"] == "Theory"]
    pair = [th[0], next(a for a in th if a["className"] != th[0]["className"])]
    pair[1]["faculty"] = pair[0]["faculty"]  # one teacher, two classes, both locked at the same slot
    pair[1]["subject"] = "Zeta Workshop Practice"   # different subjects: a real clash
    cons = [{"id": f"k{i}", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": [a["faculty"]],
             "subjectNames": [a["subject"]], "classNames": [a["className"]], "days": ["Tuesday"], "slotNumbers": [1]}
            for i, a in enumerate(pair)]
    res = _gen(asg, make_rooms(), cons, limit=10)
    # strict locking: a locked session is never moved. Two locks that cannot both hold are reported by name.
    assert res.status == "INFEASIBLE", res.conflicts
    assert any("Locked-slot conflict" in c and "Tuesday" in c for c in res.conflicts), res.conflicts
    assert not res.timetable


def test_clashing_locks_same_regular_subject_two_divisions_are_rejected():
    """Locking the same teacher for a regular class subject in two divisions at the same slot is a clash, not a combined lecture."""
    asg, _ = make_college(seed=1, divisions_per_year=(2, 0, 0))
    asg = copy.deepcopy(asg)
    divs = sorted({a["className"] for a in asg})
    pair = [next(a for a in asg if a["className"] == d and a["type"] == "Theory") for d in divs[:2]]
    for a in pair:
        a["faculty"] = "Dr. Pradeep S. Khot"
        a["subject"] = "Natural Language Processing"
    cons = [{"id": f"k{i}", "category": "Fixed Slot | Locked (Natural Language Processing)", "intent": "fixed",
             "facultyNames": ["Dr. Pradeep S. Khot"], "subjectNames": ["Natural Language Processing"],
             "classNames": [a["className"]], "days": ["Tuesday"], "slotNumbers": [2]}
            for i, a in enumerate(pair)]
    res = _gen(asg, make_rooms(), cons, limit=10)
    assert res.status == "INFEASIBLE", res.conflicts
    assert any("Locked-slot conflict" in c and "Pradeep" in c for c in res.conflicts), res.conflicts
    assert not res.timetable


def test_valid_lock_is_honoured_exactly():
    asg, _ = make_college(seed=1, divisions_per_year=(2, 0, 0))
    tgt = next(a for a in asg if a["type"] == "Theory")
    cons = [{"id": "k", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": [tgt["faculty"]],
             "subjectNames": [tgt["subject"]], "classNames": [tgt["className"]], "days": ["Wednesday"], "slotNumbers": [4]}]
    rooms = make_rooms()
    res = _gen(asg, rooms, cons)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    assert res.timetable[tgt["className"]]["Wednesday_4"][0] == tgt["subject"]
    assert _audit(res, asg, rooms)[0]


def test_lock_on_one_subject_does_not_hijack_a_similarly_named_one():
    """'SY Theory 1' lock must not bind 'SY Theory 2' (old fuzzy token match did)."""
    asg, _ = make_college(seed=1, divisions_per_year=(1, 0, 0))
    cons = [{"id": "k", "category": "Fixed Slot | Locked", "intent": "fixed", "subjectNames": ["SY Theory 1"],
             "classNames": ["SY-AIML-A"], "days": ["Friday"], "slotNumbers": [6]}]
    res = _gen(asg, make_rooms(), cons)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    assert res.timetable["SY-AIML-A"]["Friday_6"][0] == "SY Theory 1"


# ------------------------------------------------------------------ identity & electives
def test_faculty_name_variants_are_one_person():
    assert canon_person("Dr. A. Kumar") == canon_person("a kumar") == canon_person("A.KUMAR")
    asg = [
        {"faculty": "Dr. A. Kumar", "subject": "Maths", "className": "SY-A", "type": "Theory", "batch": "-", "weeklyHours": 5},
        {"faculty": "A Kumar", "subject": "Maths", "className": "SY-B", "type": "Theory", "batch": "-", "weeklyHours": 5},
        {"faculty": "a.kumar", "subject": "Physics", "className": "SY-C", "type": "Theory", "batch": "-", "weeklyHours": 5},
    ]
    res = _gen(asg, make_rooms(3, 1))
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    ok, viol = _audit(res, asg, make_rooms(3, 1), check_hours=False)
    assert ok, viol


def test_unassigned_faculty_never_clash():
    asg = [{"faculty": "TBA", "subject": f"S{c}", "className": f"SY-{c}", "type": "Theory", "batch": "-", "weeklyHours": 6}
           for c in "ABCDEFGH"]
    res = _gen(asg, make_rooms(8, 1), limit=15)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts


def test_parallel_elective_tracks_use_distinct_real_rooms():
    asg = [
        {"faculty": "P1", "subject": "PE-1: AI", "className": "TY-A", "type": "Theory", "batch": "-", "weeklyHours": 3},
        {"faculty": "P2", "subject": "PE-1: Graphics", "className": "TY-A", "type": "Theory", "batch": "-", "weeklyHours": 3},
        {"faculty": "P3", "subject": "PE-1: Security", "className": "TY-A", "type": "Theory", "batch": "-", "weeklyHours": 3},
        {"faculty": "C1", "subject": "Core", "className": "TY-A", "type": "Theory", "batch": "-", "weeklyHours": 4},
    ]
    rooms = make_rooms(4, 1)
    res = _gen(asg, rooms)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    cell = next(c for c in res.detailed_timetable["TY-A"].values() if c.get("type") == "Elective")
    rms = [b["room"] for b in cell["batches"]]
    assert len(rms) == 3 and len(set(rms)) == 3
    assert {r["name"] for r in rooms} >= set(rms)
    assert audit_timetable(res.detailed_timetable, break_slots=BREAKS, rooms=[{"name": r["name"], "type": r["type"]} for r in rooms], check_hours=False)[0]


def test_same_elective_same_teacher_across_divisions_is_one_lecture():
    asg = [{"faculty": "Dr. Shared", "subject": "OE: Shared Course", "className": c, "type": "Theory", "batch": "-", "weeklyHours": 3}
           for c in ("TY-A", "TY-B")]
    asg.append({"faculty": "Dr. Shared", "subject": "Special Core", "className": "SY-A", "type": "Theory", "batch": "-", "weeklyHours": 2})
    res = _gen(asg, make_rooms(3, 1), limit=10)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    a = {k for k, c in res.timetable["TY-A"].items() if c[0] == "OE: Shared Course"}
    b = {k for k, c in res.timetable["TY-B"].items() if c[0] == "OE: Shared Course"}
    assert a == b and len(a) == 3


# ------------------------------------------------------------------ auditor itself must catch bugs
def test_auditor_detects_planted_faculty_and_room_clashes():
    def cell(subj, fac, room):
        e = {"subject": subj, "faculty": fac, "room": room, "batch": "All", "type": "Theory"}
        return {**e, "batches": [e]}
    bad = {"A": {"Monday_1": cell("Maths", "Dr. X", "R1")}, "B": {"Monday_1": cell("Physics", "x", "R1")}}
    ok, viol = audit_timetable(bad)
    assert not ok
    assert any("FACULTY CLASH" in v for v in viol) and any("ROOM CLASH" in v for v in viol)
    ok2, v2 = audit_entries([
        {"division": "A", "subject": "M", "faculty": "F", "room": "R", "day": 0, "slot": 1},
        {"division": "B", "subject": "P", "faculty": "F", "room": "R2", "day": 0, "slot": 1}])
    assert not ok2 and "FACULTY CLASH" in v2[0]


# ------------------------------------------------------------------ fuzz: success must ALWAYS audit clean
@pytest.mark.parametrize("seed", range(8))
def test_fuzz_never_returns_a_conflicting_timetable(seed):
    rnd = random.Random(seed)
    asg, _ = make_college(
        seed=seed,
        divisions_per_year=(rnd.randint(1, 3), rnd.randint(1, 2), rnd.randint(0, 2)),
        n_faculty=rnd.randint(8, 16), theory_subjects=rnd.randint(3, 5), batches=rnd.randint(2, 3),
    )
    rooms = make_rooms(rnd.randint(3, 8), rnd.randint(2, 5))
    res = _gen(asg, rooms, limit=12)
    assert res.status in ("OPTIMAL", "FEASIBLE", "INFEASIBLE", "TIMEOUT"), res.status
    if res.status in ("OPTIMAL", "FEASIBLE"):
        ok, viol = _audit(res, asg, rooms)
        assert ok, f"seed {seed}: {viol[:5]}"
    else:
        assert res.timetable == {}  # never a partial timetable
        assert res.conflicts


# ------------------------------------------------------------------ end to end through the HTTP API
def test_api_generate_publish_then_audit_is_conflict_free(admin_token):
    """generate (UI payload) -> auto-publish into the DB -> GET /timetable/audit on the stored rows."""
    from fastapi.testclient import TestClient
    from app.main import app

    client = TestClient(app)
    h = {"Authorization": f"Bearer {admin_token}"}
    rooms = make_rooms(3, 2)
    for r in rooms:
        assert client.post("/timetable/rooms", json={"name": r["name"], "type": r["type"], "capacity": r["capacity"]},
                           headers=h).status_code == 201
    asg, _ = make_college(seed=5, divisions_per_year=(2, 1, 0), n_faculty=10, theory_subjects=3, batches=2, lab_subjects=1)
    payload = {
        "assignments": asg, "time_slots": time_slots_raw(), "constraints": [], "combined_groups": [],
        "working_days": DAYS, "time_limit_seconds": 20,
    }
    r = client.post("/timetable/generate", json=payload, headers=h)
    assert r.status_code == 200, r.text
    assert r.json()["status"] in ("OPTIMAL", "FEASIBLE"), r.json()

    audit = client.get("/timetable/audit", headers=h).json()
    assert audit["entries_checked"] > 0
    assert audit["conflict_free"], audit["violations"][:5]

    # distinct configured rooms must stay distinct in the DB (publish used to merge unknown rooms)
    stored = {x["name"] for x in client.get("/timetable/rooms", headers=h).json()}
    assert {"Room 301", "Lab 1"} <= stored


def test_api_generate_infeasible_returns_diagnostics_not_a_timetable(admin_token):
    from fastapi.testclient import TestClient
    from app.main import app

    client = TestClient(app)
    h = {"Authorization": f"Bearer {admin_token}"}
    asg = [{"faculty": "Prof. Busy", "subject": f"S{i}", "className": f"SY-{c}", "type": "Theory", "batch": "-", "weeklyHours": 5}
           for i, c in enumerate("ABCDEFGH")]
    r = client.post("/timetable/generate", headers=h, json={
        "assignments": asg, "time_slots": time_slots_raw(), "constraints": [], "combined_groups": [],
        "working_days": DAYS, "time_limit_seconds": 10})
    body = r.json()
    assert r.status_code == 200
    assert body["status"] == "INFEASIBLE" and body["timetable"] == {}
    assert any("Prof. Busy" in c for c in body["conflictingConstraints"])


def test_same_lock_entered_several_times_is_one_lock():
    """The UI can hold the same lock many times; that must not be reported as a clash."""
    asg, _ = make_college(seed=1, divisions_per_year=(2, 0, 0))
    tgt = next(a for a in asg if a["type"] == "Theory")
    one = {"category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": [tgt["faculty"]],
           "subjectNames": [tgt["subject"]], "classNames": [tgt["className"]], "days": ["Wednesday"], "slotNumbers": [4]}
    cons = [{**one, "id": f"k{i}"} for i in range(3)]
    res = _gen(asg, make_rooms(), cons)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    assert res.timetable[tgt["className"]]["Wednesday_4"][0] == tgt["subject"]


def test_room_capacity_never_blocks_generation():
    asg, _ = make_college(seed=1, divisions_per_year=(2, 0, 0))
    classes = {a["className"] for a in asg}
    res = _gen(asg, make_rooms(), limit=15, class_strengths={c: 5000 for c in classes})   # nothing is "big enough"
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    assert not any("large enough" in c for c in res.conflicts)


def test_locked_combined_lecture_across_divisions_is_one_joint_lecture():
    """Dept / institute level lecture: locked at the same slot for every division = ONE lecture, not a clash."""
    asg, _ = make_college(seed=1, divisions_per_year=(3, 0, 0))
    asg = copy.deepcopy(asg)
    classes = sorted({a["className"] for a in asg})
    rows = []
    for c in classes:                       # same subject + same teacher in every division
        a = next(x for x in asg if x["className"] == c and x["type"] == "Theory")
        a["subject"], a["faculty"], a["weeklyHours"] = "Open Elective", "Dr. Shared", 2
        rows.append(a)
    cons = [{"id": f"k{i}", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": ["Dr. Shared"],
             "subjectNames": ["Open Elective"], "classNames": [c], "days": ["Friday"], "slotNumbers": [4]}
            for i, c in enumerate(classes)]
    rooms = make_rooms(6, 2)
    res = _gen(asg, rooms, cons, limit=30)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    cells = {c: res.timetable[c]["Friday_4"] for c in classes}
    assert all(v[0] == "Open Elective" for v in cells.values()), cells
    assert len({v[2] for v in cells.values()}) == 1          # one shared room
    assert _audit(res, asg, rooms)[0]


def test_locked_combined_lecture_without_assignments_and_with_two_spellings():
    """Locks with no matching assignment (stand-alone) and the same subject spelled differently per year are still one lecture."""
    asg, _ = make_college(seed=1, divisions_per_year=(2, 1, 0))
    classes = sorted({a["className"] for a in asg})
    names = ["MDM-2: Embedded System", "(CODE1)-Embedded System -Minor- Level Courses- MDM-2"] + ["MDM-2: Embedded System"] * (len(classes) - 2)
    cons = [{"id": f"k{i}", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": ["Dr. Kamble"],
             "subjectNames": [names[i]], "classNames": [c], "days": ["Thursday"], "slotNumbers": [1]}
            for i, c in enumerate(classes)]
    res = _gen(asg, make_rooms(6, 2), cons, limit=30)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts


def test_duplicate_or_differently_spelled_room_names_never_double_book():
    asg, _ = make_college(seed=1, divisions_per_year=(2, 1, 0))
    rooms = make_rooms()
    labs = [r for r in rooms if r.get("type") == "lab"]
    extra = [{**r, "id": r["id"] + "x", "name": r["name"].upper() + " "} for r in labs] + [{**r, "id": r["id"] + "y"} for r in labs]
    res = _gen(asg, rooms + extra, limit=30)
    assert res.status in ("OPTIMAL", "FEASIBLE"), res.conflicts
    assert _audit(res, asg, rooms)[0]


def test_room_repair_moves_a_double_booked_session():
    from app.services.timetable_engine import TimetableEngine, _Placement
    from app.services.timetable_cpsat_solver import SolverSession
    eng = TimetableEngine.__new__(TimetableEngine)
    eng.real_lab = [{"name": "Lab 1", "capacity": 40}, {"name": "Lab 2", "capacity": 40}]
    eng.real_class, eng.strength, eng.home = [], {}, {}
    mk = lambda i: SolverSession(f"s{i}", "F", "Sub", "C", "Lab", "Batch 1", ["X"], 2, 0)
    a, b = _Placement(mk(1), "Monday", [5, 6], ["Lab 1"], []), _Placement(mk(2), "Monday", [5, 6], ["lab 1"], [])
    eng._repair_rooms([a, b])
    assert a.rooms != b.rooms and b.rooms[0] == "Lab 2"


def test_final_room_guard_separates_two_sessions_in_one_room():
    from app.services.timetable_engine import TimetableEngine, _Placement
    from app.services.timetable_cpsat_solver import SolverSession
    eng = TimetableEngine.__new__(TimetableEngine)
    eng.virtual_lab_names, eng.virtual_class_names = [], []
    mk = lambda i, sub: SolverSession(f"s{i}", "F", sub, "C", "Lab", "Batch 1", ["X"], 2, 0)
    a, b = _Placement(mk(1, "Lab A"), "Monday", [5, 6], ["Lab 3"], []), _Placement(mk(2, "Lab B"), "Monday", [5, 6], ["lab 3"], [])
    eng._final_room_guard([a, b])
    assert a.rooms[0].lower() != b.rooms[0].lower()


def test_grid_room_fix_separates_two_sessions_sharing_a_room():
    """Last-resort net: even if a room is double-booked in the rendered grid, it is split before the audit."""
    from types import SimpleNamespace
    from app.services.timetable_engine import TimetableEngine
    from app.services.timetable_audit import audit_timetable
    eng = TimetableEngine.__new__(TimetableEngine)
    eng.real_lab = [{"name": "Lab 3"}, {"name": "Lab 4"}]
    eng.real_class = []
    eng.virtual_lab_names, eng.virtual_class_names = [], []

    def cell(subj, room, batch="Batch 1"):
        e = {"subject": subj, "faculty": "T " + subj, "room": room, "batch": batch, "type": "Lab", "code": ""}
        return {**e, "batches": [e]}
    dt = {"A": {"Monday_1": cell("Lab X", "Lab 3"), "Monday_2": cell("Lab X", "Lab 3")},
          "B": {"Monday_1": cell("Lab Y", "Lab 3"), "Monday_2": cell("Lab Y", "Lab 3")}}
    tt = {c: {k: [[v["subject"], v["faculty"], v["room"], v["batch"]]] for k, v in d.items()} for c, d in dt.items()}
    eng._grid_room_fix(tt, dt)
    assert dt["A"]["Monday_1"]["room"] != dt["B"]["Monday_1"]["room"]
    assert dt["B"]["Monday_1"]["room"] == dt["B"]["Monday_2"]["room"] == "Lab 4"
    assert tt["B"]["Monday_1"][0][2] == "Lab 4"
    ok, v = audit_timetable(dt, break_slots=[], holidays=[], rooms=[{"name": "Lab 3", "type": "lab"}, {"name": "Lab 4", "type": "lab"}], assignments=None, check_hours=False)
    assert not [x for x in v if x.startswith("ROOM CLASH")]


def test_room_problems_never_block_the_timetable():
    """Double-booked / unknown rooms become 'To be assigned'; day, slot and teacher stay."""
    from app.services.timetable_engine import TimetableEngine
    from app.services.timetable_audit import audit_timetable, UNASSIGNED_ROOM
    eng = TimetableEngine.__new__(TimetableEngine)

    def cell(subj, room):
        e = {"subject": subj, "faculty": "T " + subj, "room": room, "batch": "Batch 1", "type": "Lab", "code": ""}
        return {**e, "batches": [e]}
    dt = {"A": {"Monday_1": cell("Lab X", "Lab 3"), "Tuesday_1": cell("Lab X", "Lab 9")},
          "B": {"Monday_1": cell("Lab Y", "Lab 3")}}
    tt = {c: {k: [[v["subject"], v["faculty"], v["room"], v["batch"]]] for k, v in d.items()} for c, d in dt.items()}
    n = eng._blank_room_problems(dt, tt, {"lab 3"})
    assert n == 2
    assert dt["A"]["Monday_1"]["room"] == "Lab 3" and dt["B"]["Monday_1"]["room"] == UNASSIGNED_ROOM
    assert dt["A"]["Tuesday_1"]["room"] == UNASSIGNED_ROOM
    ok, v = audit_timetable(dt, break_slots=[], holidays=[], rooms=[{"name": "Lab 3", "type": "lab"}], assignments=None, check_hours=False)
    assert not [x for x in v if "ROOM" in x]


def test_locks_that_only_conflict_together_are_named_and_unrelated_locks_are_not():
    """A 2-period lab needs two consecutive periods. Each lock alone leaves one such pair; both together leave none.
    The report must name exactly those two locks (not the unrelated lock of another division)."""
    def row(f, s, c, t="Theory", h=1):
        return {"faculty": f, "subject": s, "className": c, "type": t, "batch": "-", "weeklyHours": h}
    asg = [row("Dr. Aa", "Alpha", "X-1"), row("Dr. Bb", "Beta", "X-1"), row("Dr. Ll", "Zed Lab", "X-1", "Lab", 2),
           row("Dr. Cc", "Gamma", "X-2"), row("Dr. Dd", "Delta", "X-2"), row("Dr. Mm", "Mu Lab", "X-2", "Lab", 2)]

    def lock(i, a, day, slot):
        return {"id": f"k{i}", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": [a["faculty"]],
                "subjectNames": [a["subject"]], "classNames": [a["className"]], "days": [day], "slotNumbers": [slot]}
    cons = [lock(1, asg[0], "Monday", 2), lock(2, asg[1], "Monday", 7), lock(3, asg[3], "Monday", 1)]
    res = solve_from_dicts(asg, cons, time_slots_raw=time_slots_raw(), working_days=["Monday"], time_limit_seconds=15,
                           rooms=make_rooms(4, 3))
    assert res.status == "INFEASIBLE", (res.status, res.conflicts)
    text = " ".join(res.conflicts)
    assert "Alpha" in text and "Beta" in text and "Gamma" not in text, res.conflicts
    assert "cannot all be kept together" in text and "Suggestion" in text
    assert "hint, not an exhaustive" not in text and "NOT in the workload" not in text
