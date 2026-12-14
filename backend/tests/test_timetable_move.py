"""Drag-and-drop on a finished timetable (timetable_move) and exact lock binding. Generic fixtures only."""
import os
import random
from collections import Counter

os.environ.setdefault("DATABASE_URL", "sqlite://")

import pytest

from app.services.timetable_cpsat_solver import solve_from_dicts
from app.services.timetable_move import Ctx, is_free, smart_move, violations
from tests.timetable_fixtures import DAYS, make_college, make_rooms, time_slots_raw


@pytest.fixture(scope="module")
def tt():
    asg, classes = make_college(seed=3, divisions_per_year=(2, 2, 0), n_faculty=14, theory_subjects=4, lab_subjects=2, batches=2)
    r = solve_from_dicts(asg, [], time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=40,
                         rooms=make_rooms(8, 5), class_strengths={c: 60 for c in classes})
    assert r.status in ("OPTIMAL", "FEASIBLE"), r.message
    return r.timetable, time_slots_raw()


def _apply(g, res):
    for ch in res["changed"]:
        g[ch["class"]][ch["key"]] = ch["cell"]


def _hours(g):
    return {c: Counter(v[0] for v in x.values() if not is_free(v)) for c, x in g.items()}


def test_random_moves_never_create_a_clash_or_lose_a_period(tt):
    grid, ts = tt
    ctx = Ctx(DAYS, ts, [])
    g = {c: {k: list(v) for k, v in x.items()} for c, x in grid.items()}
    assert not violations(g, ctx)
    base = _hours(g)
    rnd = random.Random(5)
    ok = 0
    for _ in range(80):
        cls = rnd.choice(list(g))
        src = rnd.choice([k for k, v in g[cls].items() if not is_free(v)])
        dst = f"{rnd.choice(DAYS)}_{rnd.choice(ctx.slots)}"
        res = smart_move(g, cls, src, dst, DAYS, ts, [])
        if res["ok"]:
            ok += 1
            _apply(g, res)
            assert not violations(g, ctx), res["notes"]
            assert _hours(g) == base
        else:
            assert res["changed"] == []
    assert ok >= 40


def test_a_lab_block_moves_as_one_piece(tt):
    grid, ts = tt
    ctx = Ctx(DAYS, ts, [])
    g = {c: {k: list(v) for k, v in x.items()} for c, x in grid.items()}
    cls = sorted(g)[0]
    lab_keys = [k for k, v in g[cls].items() if len(v) > 3 and v[3] not in ("", "-", "All")]
    assert lab_keys
    k = lab_keys[0]
    day, slot = k.rsplit("_", 1)
    from app.services.timetable_move import block_at
    blk = block_at(g[cls], ctx, day, int(slot))
    assert len(blk) == 2
    for d in DAYS:
        for s in ctx.slots:
            res = smart_move(g, cls, k, f"{d}_{s}", DAYS, ts, [])
            if res["ok"] and res["changed"]:
                _apply(g, res)
                moved = [x for x in res["changed"] if x["class"] == cls and not is_free(x["cell"]) and x["cell"][0] == g[cls][f"{day}_{slot}"][0] or True]
                assert not violations(g, ctx)
                return
    pytest.fail("no lab move succeeded")


def test_locked_lecture_cannot_move_or_be_displaced(tt):
    grid, ts = tt
    g = {c: {k: list(v) for k, v in x.items()} for c, x in grid.items()}
    cls = sorted(g)[0]
    keys = [k for k, v in g[cls].items() if not is_free(v) and not (len(v) > 3 and v[3] not in ("", "-", "All"))]
    k1, k2 = keys[0], keys[1]
    d1, s1 = k1.rsplit("_", 1)
    lock = {"classNames": [cls], "days": [d1], "slotNumbers": [int(s1)], "subjectNames": [g[cls][k1][0]]}
    r = smart_move(g, cls, k1, k2, DAYS, ts, [lock])
    assert not r["ok"] and "ocked" in r["error"] and r["changed"] == []
    r = smart_move(g, cls, k2, k1, DAYS, ts, [lock])
    assert not r["ok"] and r["changed"] == []


def test_double_booking_is_resolved_by_moving_the_other_lecture(tt):
    grid, ts = tt
    ctx = Ctx(DAYS, ts, [])
    g = {c: {k: list(v) for k, v in x.items()} for c, x in grid.items()}
    # find a theory cell and a target slot where the same teacher teaches another class
    for cls in g:
        for k, v in g[cls].items():
            if is_free(v) or (len(v) > 3 and v[3] not in ("", "-", "All")):
                continue
            for o in g:
                if o == cls:
                    continue
                for k2, v2 in g[o].items():
                    if k2 != k and not is_free(v2) and v2[1] == v[1] and v2[0] != v[0]:
                        res = smart_move(g, cls, k, k2, DAYS, ts, [])
                        if res["ok"]:
                            _apply(g, res)
                            assert not violations(g, ctx)
                            assert any(x["class"] == o for x in res["changed"])
                            return
    pytest.skip("no shared teacher between classes in this fixture")


def test_lock_names_do_not_mix_a_lab_with_its_theory_course():
    asg = [
        {"faculty": "T1", "subject": "Subject One", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 2},
        {"faculty": "T2", "subject": "Subject One Lab", "className": "C-A", "type": "Lab", "batch": "Batch 1", "weeklyHours": 2},
        {"faculty": "T3", "subject": "Subject One Lab", "className": "C-A", "type": "Lab", "batch": "Batch 2", "weeklyHours": 2},
    ]
    locks = [{"id": "k1", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": ["T1"],
              "subjectNames": ["Subject One"], "classNames": ["C-A"], "days": ["Monday"], "slotNumbers": [1]},
             {"id": "k2", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": ["T2"],
              "subjectNames": ["Subject One Lab"], "classNames": ["C-A"], "days": ["Tuesday"], "slotNumbers": [1]},
             {"id": "k3", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": ["T2"],
              "subjectNames": ["Subject One Lab"], "classNames": ["C-A"], "days": ["Tuesday"], "slotNumbers": [2]}]
    r = solve_from_dicts(asg, locks, time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=20,
                         rooms=make_rooms(2, 2))
    assert r.status in ("OPTIMAL", "FEASIBLE"), r.message
    g = r.timetable["C-A"]
    assert g["Monday_1"][0] == "Subject One"
    assert "Subject One Lab" in g["Tuesday_1"][0] and "Subject One Lab" in g["Tuesday_2"][0]
    assert not any("clashed" in c for c in r.conflicts)


def test_two_labs_locked_in_one_slot_become_different_batches_even_with_a_shared_teacher():
    asg = []
    for lab in ("Lab X", "Lab Y"):
        for b in (1, 2):
            asg.append({"faculty": "Same Teacher" if lab == "Lab X" else "Other Teacher", "subject": lab,
                        "className": "C-A", "type": "Lab", "batch": f"Batch {b}", "weeklyHours": 2})
    def lock(i, subj, fac, day, slot):
        return {"id": f"k{i}", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": [fac],
                "subjectNames": [subj], "classNames": ["C-A"], "days": [day], "slotNumbers": [slot]}
    locks = [lock(1, "Lab X", "Same Teacher", "Monday", 1), lock(2, "Lab Y", "Other Teacher", "Monday", 1),
             lock(3, "Lab X", "Same Teacher", "Tuesday", 1), lock(4, "Lab Y", "Other Teacher", "Tuesday", 1)]
    r = solve_from_dicts(asg, locks, time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=20,
                         rooms=make_rooms(2, 3))
    assert r.status in ("OPTIMAL", "FEASIBLE"), r.message
    assert not any("clashed" in c for c in r.conflicts), r.conflicts
    for d in ("Monday", "Tuesday"):
        cell = r.timetable["C-A"][f"{d}_1"][0]
        assert "Lab X" in cell and "Lab Y" in cell


def test_every_lock_taken_from_a_valid_timetable_is_kept_exactly():
    """Locks copied cell by cell from a finished timetable (labs, parallel batches, theory) must all be honoured."""
    asg, classes = make_college(seed=11, divisions_per_year=(2, 2, 0), n_faculty=14, theory_subjects=4, lab_subjects=2, batches=2)
    kw = dict(time_slots_raw=time_slots_raw(), working_days=DAYS, rooms=make_rooms(8, 5), class_strengths={c: 60 for c in classes})
    first = solve_from_dicts(asg, [], time_limit_seconds=40, **kw)
    assert first.status in ("OPTIMAL", "FEASIBLE")
    rnd = random.Random(2)
    locks, n = [], 0
    for cls, g in first.timetable.items():
        for k, v in g.items():
            if is_free(v) or rnd.random() > 0.7:
                continue
            day, slot = k.rsplit("_", 1)
            subs = [p.strip() for p in v[0].split(" | ")]
            facs = [p.strip() for p in v[1].split(" | ")]
            for i, sb in enumerate(subs):
                n += 1
                locks.append({"id": f"k{n}", "category": "Fixed Slot | Locked", "intent": "fixed",
                              "facultyNames": [facs[i] if len(facs) == len(subs) else v[1]], "subjectNames": [sb],
                              "classNames": [cls], "days": [day], "slotNumbers": [int(slot)]})
    assert len(locks) > 40
    r = solve_from_dicts(asg, locks, time_limit_seconds=40, **kw)
    assert r.status in ("OPTIMAL", "FEASIBLE"), r.message
    assert not any("clashed" in c for c in r.conflicts), r.conflicts
    for L in locks:
        cell = r.timetable[L["classNames"][0]][f"{L['days'][0]}_{L['slotNumbers'][0]}"][0]
        assert L["subjectNames"][0] in [p.strip() for p in cell.split(" | ")], (L, cell)


def test_move_endpoint():
    from fastapi.testclient import TestClient
    from app.main import app
    r = TestClient(app).post("/timetable/move", json={
        "timetable": {"C": {"Monday_1": ["A", "T1", "R1", "All"], "Monday_2": ["Free", "", "", ""]}},
        "class_name": "C", "source_key": "Monday_1", "target_key": "Monday_2", "working_days": ["Monday"],
        "time_slots": [{"slot_number": 1}, {"slot_number": 2}], "locks": []})
    assert r.status_code == 200 and r.json()["ok"] is True
    assert {c["key"] for c in r.json()["changed"]} == {"Monday_1", "Monday_2"}


def _par_asg(flag=True, same_teacher=False):
    base = {"className": "C-A", "type": "Lab", "weeklyHours": 2, "parallelBatches": flag}
    asg = [
        {**base, "faculty": "Lab Teacher 1", "subject": "Project Lab", "batch": "Batch 1"},
        {**base, "faculty": "Lab Teacher 1" if same_teacher else "Lab Teacher 2", "subject": "Project Lab", "batch": "Batch 2"},
        {**{k: v for k, v in base.items() if k != "parallelBatches"}, "faculty": "Lab Teacher 3", "subject": "Other Lab", "batch": "Batch 1"},
        {**{k: v for k, v in base.items() if k != "parallelBatches"}, "faculty": "Lab Teacher 4", "subject": "Other Lab", "batch": "Batch 2"},
        {"faculty": "Th 1", "subject": "Theory One", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 4},
    ]
    return asg


def test_parallel_batch_lab_runs_both_batches_at_the_same_time_in_different_labs():
    r = solve_from_dicts(_par_asg(), [], time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=30,
                         rooms=make_rooms(2, 3))
    assert r.status in ("OPTIMAL", "FEASIBLE"), r.message
    hits = [(k, v) for k, v in r.timetable["C-A"].items() if "Project Lab" in v[0]]
    assert hits
    for k, v in hits:
        parts = [p.strip() for p in v[0].split(" | ")]
        assert parts.count("Project Lab") == 2, (k, v)          # both batches present in the same period
        rooms = [p.strip() for p in v[2].split(" | ")]
        assert len(set(rooms)) == 2, (k, v)                      # in two different labs


def test_parallel_flag_with_one_teacher_for_both_batches_is_explained_not_forced():
    r = solve_from_dicts(_par_asg(same_teacher=True), [], time_slots_raw=time_slots_raw(), working_days=DAYS,
                         time_limit_seconds=30, rooms=make_rooms(2, 3))
    assert r.status in ("OPTIMAL", "FEASIBLE"), r.message
    assert any("same teacher" in c.lower() for c in r.conflicts), r.conflicts


def test_fill_empty_slots_alternates_subjects_and_never_clashes(tt):
    from app.services.timetable_fill import fill_empty_slots
    grid, ts = tt
    ctx = Ctx(DAYS, ts, [])
    g = {c: {k: list(v) for k, v in x.items()} for c, x in grid.items()}
    cls = sorted(g)[0]
    # make 5 periods empty at the end of different days so there is something to fill
    ends = []
    for d in DAYS[:5]:
        for s in reversed(ctx.slots):
            c = g[cls][f"{d}_{s}"]
            if not is_free(c) and not (len(c) > 3 and c[3] not in ("", "All", "-")):
                g[cls][f"{d}_{s}"] = ["Free", "", "", ""]
                ends.append((d, s))
                break
    res = fill_empty_slots(g, cls, [{"subject": "Reading Hour", "lectures": 3}, {"subject": "Mentoring", "lectures": 2}],
                           DAYS, ts, [])
    assert res["ok"] and res["filled"] >= 5 - 0, res
    for ch in res["changed"]:
        g[cls][ch["key"]] = ch["cell"]
    assert not violations(g, ctx)
    seq = [g[cls][f"{d}_{s}"][0] for d in DAYS for s in ctx.slots if g[cls][f"{d}_{s}"][0] in ("Reading Hour", "Mentoring")]
    assert sorted(seq) == ["Mentoring"] * 2 + ["Reading Hour"] * 3
    for d in DAYS:
        row = [g[cls][f"{d}_{s}"][0] for s in ctx.slots]
        for a, b in zip(row, row[1:]):
            assert not (a == b and a in ("Reading Hour", "Mentoring"))


def test_fill_empty_respects_teacher_availability(tt):
    from app.services.timetable_fill import fill_empty_slots
    grid, ts = tt
    g = {c: {k: list(v) for k, v in x.items()} for c, x in grid.items()}
    cls = sorted(g)[0]
    other = sorted(g)[1]
    busy_key = next(k for k, v in g[other].items() if not is_free(v) and v[1] and " | " not in v[1] and not k.split("_")[1].startswith("-"))
    teacher = g[other][busy_key][1]
    g[cls][busy_key] = ["Free", "", "", ""]
    res = fill_empty_slots(g, cls, [{"subject": "New Course", "faculty": teacher, "lectures": 1}], DAYS, ts, [])
    assert res["ok"]
    assert all(c["key"] != busy_key for c in res["changed"])


def _three_batch_asg(parallel_course=None):
    asg = [{"faculty": f"Dr. Core{i}", "subject": f"Core {i}", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 4}
           for i in range(4)]
    for lab in ("Lab One", "Lab Two", "Mini Project"):
        for b in (1, 2, 3):
            asg.append({"faculty": f"Dr. {lab[:3]}{b}", "subject": lab, "className": "C-A", "type": "Lab", "batch": f"Batch {b}",
                        "weeklyHours": 2, "parallelBatches": lab == parallel_course})
    return asg


def test_three_batches_run_three_labs_at_the_same_time():
    r = solve_from_dicts(_three_batch_asg(), [], time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=60,
                         rooms=make_rooms(2, 5))
    assert r.status in ("OPTIMAL", "FEASIBLE"), (r.message, r.conflicts)
    most = 0
    for k, v in r.timetable["C-A"].items():
        parts = [p.strip() for p in v[0].split(" | ")]
        labs_ = [p for p in parts if p.startswith(("Lab ", "Mini"))]
        rooms = [x.strip() for x in v[2].split(" | ")]
        most = max(most, len(labs_))
        assert len(set(rooms)) == len(rooms), (k, v)          # different labs
    assert most == 3, most                                    # all three batches in labs at once


def test_parallel_flag_with_three_batches_puts_all_three_at_the_same_time():
    r = solve_from_dicts(_three_batch_asg("Mini Project"), [], time_slots_raw=time_slots_raw(), working_days=DAYS,
                         time_limit_seconds=60, rooms=make_rooms(2, 5))
    assert r.status in ("OPTIMAL", "FEASIBLE"), (r.message, r.conflicts)
    hits = [(k, v) for k, v in r.timetable["C-A"].items() if "Mini Project" in v[0]]
    assert hits
    for k, v in hits:
        parts = [p.strip() for p in v[0].split(" | ")]
        assert parts.count("Mini Project") == 3, (k, v)
        assert len({x.strip() for x in v[2].split(" | ")}) == 3, (k, v)


def _uneven_batches_asg():
    """Four classes, none of them the 'easy' shape: C0/C1 have a different number of labs per batch, C2 shares one
    teacher between both batches' labs, C3 is the plain case."""
    asg = []
    for ci in range(4):
        c = f"U{ci}"
        for i in range(3):
            asg.append({"faculty": f"Dr. T{ci}{i}", "subject": f"Theory {ci}{i}", "className": c, "type": "Theory", "batch": "-", "weeklyHours": 4})
        labs = {1: ["Alpha", "Beta", "Gamma"], 2: ["Alpha", "Beta"]} if ci < 2 else {1: ["Alpha", "Beta"], 2: ["Alpha", "Beta"]}
        for b, names in labs.items():
            for n in names:
                fac = f"Dr. Shared{ci}" if ci == 2 and n == "Alpha" else f"Dr. L{ci}{b}{n}"
                asg.append({"faculty": fac, "subject": f"{n} Lab", "className": c, "type": "Lab", "batch": f"Batch {b}", "weeklyHours": 2})
    return asg


def test_every_class_with_batches_runs_them_in_parallel_even_when_loads_are_uneven():
    r = solve_from_dicts(_uneven_batches_asg(), [], time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=80,
                         rooms=make_rooms(5, 8))
    assert r.status in ("OPTIMAL", "FEASIBLE"), (r.message, r.conflicts)
    for ci in range(4):
        c = f"U{ci}"
        solo = 0
        for k, v in r.timetable[c].items():
            parts = [p.strip() for p in v[0].split(" | ")]
            labs_ = [p for p in parts if p.endswith(" Lab")]
            if labs_ and len(labs_) < 2:
                solo += 1
        # the only periods allowed to run a single batch are the surplus lab periods of the heavier batch
        allowed = 2 if ci < 2 else 0
        assert solo <= allowed, (c, solo)


def test_three_batches_with_any_batch_naming_run_three_labs_at_once():
    asg = _three_batch_asg()
    for a in asg:
        if a["type"] == "Lab":
            a["batch"] = {"Batch 1": "A1", "Batch 2": "A2", "Batch 3": "A3"}[a["batch"]]
    r = solve_from_dicts(asg, [], time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=60, rooms=make_rooms(2, 5))
    assert r.status in ("OPTIMAL", "FEASIBLE"), (r.message, r.conflicts)
    most = max(len([p for p in v[0].split(" | ") if p.strip().startswith(("Lab ", "Mini"))]) for v in r.timetable["C-A"].values())
    assert most == 3, most
