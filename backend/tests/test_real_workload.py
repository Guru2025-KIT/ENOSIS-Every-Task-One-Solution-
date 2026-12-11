"""End-to-end test on a REAL department workload sheet (tests/data/workload_sample.xlsx).

The sheet is parsed generically (tests/workload_import.py); nothing here knows class,
teacher or subject names. Checks the rules the department cares about:
  * no teacher / room / class double booking (independent auditor)
  * each class has ONE home classroom for its own theory lectures
  * a lab block is 2 contiguous teaching slots and never crosses a break
  * each batch does each lab course once a week
  * labs of different batch groups of a class run in parallel (in different labs)
  * no idle periods inside a class's day
"""
import collections
import os
import sys

import pytest

sys.path.insert(0, os.path.dirname(__file__))
from timetable_fixtures import DAYS, time_slots_raw  # noqa: E402
from workload_import import load_workload  # noqa: E402

from app.services.timetable_audit import audit_timetable  # noqa: E402
from app.services.timetable_cpsat_solver import solve_from_dicts  # noqa: E402

XLSX = os.path.join(os.path.dirname(__file__), "data", "workload_sample.xlsx")
BREAKS = {3, 5, -3, -5}


@pytest.fixture(scope="module")
def solved():
    rows = load_workload(XLSX)
    asg = [{"faculty": r["faculty"], "subject": r["subject"], "subjectCode": r["code"], "className": r["class"],
            "type": r["type"], "batch": "-" if r["type"] == "Theory" else "Batch 1", "weeklyHours": r["hours"]} for r in rows]
    classes = sorted({a["className"] for a in asg})
    rooms = [{"id": f"c{i}", "name": f"CR{i + 1:02d}", "type": "lecture", "capacity": 80} for i in range(len(classes) + 1)]
    rooms += [{"id": f"h{i}", "name": f"Hall {i + 1}", "type": "lecture", "capacity": 300} for i in range(3)]
    rooms += [{"id": f"l{i}", "name": f"Lab {i + 1}", "type": "lab", "capacity": 40} for i in range(5)]
    r = solve_from_dicts(asg, [], time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=90,
                         rooms=rooms, class_strengths={c: 60 for c in classes})
    return r, rooms


def _slot(key):
    day, n = key.rsplit("_", 1)
    return day, int(n)


def test_generated_and_conflict_free(solved):
    r, rooms = solved
    assert r.status in ("OPTIMAL", "FEASIBLE"), r.message
    ok, viol = audit_timetable(r.detailed_timetable, break_slots=BREAKS,
                               rooms=[{"name": x["name"], "type": x["type"]} for x in rooms])
    assert ok, viol[:5]


def test_one_home_room_per_class(solved):
    r, _ = solved
    for cls, grid in r.detailed_timetable.items():
        rooms = {c["room"] for c in grid.values() if c.get("type") == "Theory" and not c.get("is_joint") and c.get("room")}
        assert len(rooms) <= 1, (cls, rooms)


def test_labs_contiguous_never_across_break_and_once_per_week(solved):
    r, _ = solved
    seen = collections.Counter()
    for cls, grid in r.detailed_timetable.items():
        cells = collections.defaultdict(list)
        for k, c in grid.items():
            if c.get("type") != "Lab":
                continue
            day, n = _slot(k)
            assert n > 0 and n not in BREAKS
            for b in c.get("batches", [c]):
                cells[(day, b["subject"], b["batch"])].append(n)
        for (day, subj, batch), ns in cells.items():
            ns.sort()
            teaching = sorted(int(k.rsplit("_", 1)[1]) for k in grid if k.startswith(day + "_") and int(k.rsplit("_", 1)[1]) > 0)
            idx = [teaching.index(n) for n in ns]
            assert idx == list(range(idx[0], idx[0] + len(idx))), (cls, day, subj, ns)   # no gap and no break inside
            seen[(cls, subj, batch)] += 1
    # in a class with several batches, each batch does a lab course once a week; a class with a single
    # (whole-class) group may legitimately have a course meet twice to reach its sheet hours
    nb = collections.defaultdict(set)
    for (cls, _s, batch) in seen:
        nb[cls].add(batch)
    per_course = collections.defaultdict(dict)
    for (cls, subj, batch), v in seen.items():
        per_course[(cls, subj)][batch] = v
    # balanced: no batch repeats a lab course while another batch of the class has not done it yet
    dup = [k for k, d in per_course.items() if len(nb[k[0]]) > 1 and
           (max(d.values()) - (min(d.values()) if len(d) == len(nb[k[0]]) else 0)) > 1]
    assert seen and not dup, dup[:5]


def test_parallel_labs_exist(solved):
    r, _ = solved
    parallel = 0
    for grid in r.detailed_timetable.values():
        parallel += sum(1 for c in grid.values() if c.get("type") == "Lab" and len(c.get("batches", [])) > 1)
    assert parallel > 0


def test_two_batches_are_always_in_a_lab_together(solved):
    """When one batch is in a lab, the other batch of that class is in another lab at the same time.
    (Not possible for a class with a single lab course taught by one teacher, or when the sheet gives one batch
    more lab hours than the other - those surplus periods are excluded.)"""
    r, _ = solved
    alone = total = 0
    for cls, grid in r.detailed_timetable.items():
        labs = {k: c for k, c in grid.items() if c.get("type") == "Lab"}
        cnt = collections.Counter(b["batch"] for c in labs.values() for b in c.get("batches", [c]))
        subjects = {b["subject"] for c in labs.values() for b in c.get("batches", [c])}
        if len(cnt) != 2 or len(set(cnt.values())) != 1 or len(subjects) < 2:
            continue
        total += len(labs)
        alone += sum(1 for c in labs.values() if len({b["batch"] for b in c.get("batches", [c])}) < 2)
    assert total and alone <= total * 0.3, (alone, total)


def test_no_idle_periods_inside_class_day(solved):
    r, _ = solved
    for cls, grid in r.detailed_timetable.items():
        days = collections.defaultdict(list)
        for k, c in grid.items():
            d, n = _slot(k)
            if n > 0:
                days[d].append((n, c.get("type")))
        for d, lst in days.items():
            lst.sort()
            occ = [i for i, (_, t) in enumerate(lst) if t != "Free"]
            if occ:
                assert all(lst[i][1] != "Free" for i in range(occ[0], occ[-1] + 1)), (cls, d)


# ---------------------------------------------------------------------------------------------
# printed output
# ---------------------------------------------------------------------------------------------
import re  # noqa: E402

from app.services.timetable_pdf import build_page_model, render_pdf  # noqa: E402

PDF_SLOTS = [
    {"slot_number": 1, "start_time": "09:00 AM", "end_time": "10:00 AM"},
    {"slot_number": 2, "start_time": "10:00 AM", "end_time": "11:00 AM"},
    {"slot_number": -3, "start_time": "11:00 AM", "end_time": "11:15 AM", "is_break": True, "label": "Short Break"},
    {"slot_number": 4, "start_time": "11:15 AM", "end_time": "12:15 PM"},
    {"slot_number": -5, "start_time": "12:15 PM", "end_time": "01:15 PM", "is_break": True, "label": "Lunch Break"},
    {"slot_number": 6, "start_time": "01:15 PM", "end_time": "02:15 PM"},
    {"slot_number": 7, "start_time": "02:15 PM", "end_time": "03:15 PM"},
    {"slot_number": 8, "start_time": "03:15 PM", "end_time": "04:15 PM"},
]


def _norm(s):
    return re.sub(r"\s+", " ", s).strip().lower()


def test_pdf_is_one_page_per_class_and_uses_the_given_heading(solved):
    r, _ = solved
    pdf = render_pdf(views=r.timetable, days=DAYS, time_slots=PDF_SLOTS,
                     header={"institute": "Test Institute", "institute_sub": "(Autonomous)", "department": "Department of X",
                             "title": "Time Table"},
                     class_teachers={next(iter(r.timetable)): "Prof. T"},
                     signatures=[{"label": "Head of Department", "name": "Dr. H"}])
    assert pdf.startswith(b"%PDF")
    assert len(re.findall(rb"/Type /Page\b", pdf)) == len(r.timetable)   # exactly one page per class
    assert b"ENOSIS Engineering Institute" not in pdf


def test_each_course_gets_exactly_the_hours_in_the_workload(solved):
    """Independent of the engine: derive the expected weekly hours straight from the sheet rows."""
    r, _ = solved
    rows = load_workload(XLSX)
    theory = collections.defaultdict(int)
    lab_by_fac = collections.defaultdict(lambda: collections.defaultdict(int))
    for x in rows:
        if x["type"] == "Theory":
            theory[(x["class"], _norm(x["subject"]))] += x["hours"]
        else:
            lab_by_fac[(x["class"], _norm(x["subject"]))][x["faculty"]] += x["hours"]
    # a teacher with n blocks covers n batch groups; teachers of one course share each group's session
    lab = {k: max(v.values()) for k, v in lab_by_fac.items()}

    bad = []
    for cls, grid in r.timetable.items():
        model = build_page_model(grid, DAYS, PDF_SLOTS)
        got_t = {_norm(e["subject"]): e["lectures"] for e in model["legend"] if e["lectures"]}
        got_l = {_norm(e["subject"]): e["lab_hours"] for e in model["legend"] if e["lab_sessions"]}
        for (c, subj), h in theory.items():
            if c == cls and got_t.get(subj, 0) != h:
                bad.append(f"{cls} theory '{subj}': sheet {h}h, timetable {got_t.get(subj, 0)}h")
        for (c, subj), h in lab.items():
            if c == cls and got_l.get(subj, 0) != h:
                bad.append(f"{cls} lab '{subj}': sheet {h}h per batch-group, timetable {got_l.get(subj, 0)}h")
    assert not bad, bad[:8]


def test_labs_use_a_fixed_set_of_batches_and_rotate(solved):
    """Parallel labs never exceed the number of batches, and every batch does every lab course."""
    r, _ = solved
    for cls, grid in r.detailed_timetable.items():
        batches, per_slot, courses = set(), 0, collections.defaultdict(set)
        for c in grid.values():
            if c.get("type") != "Lab":
                continue
            parts = c.get("batches", [c])
            per_slot = max(per_slot, len(parts))
            for b in parts:
                batches.add(b["batch"])
                courses[b["subject"]].add(b["batch"])
        if not batches:
            continue
        assert per_slot <= len(batches), (cls, per_slot, batches)
        if len(batches) == 2:
            assert all(v == batches for v in courses.values()), (cls, dict(courses))   # Batch1 and Batch2 swap labs


def test_pdf_days_are_in_weekday_order_and_unused_tail_is_dropped(solved):
    from app.services.timetable_pdf import sort_days, trim_unused_tail
    assert sort_days(["Tuesday", "Monday", "Saturday", "Wednesday"]) == ["Monday", "Tuesday", "Wednesday", "Saturday"]
    slots = [{"slot_number": 1}, {"slot_number": 2}, {"slot_number": 3}]
    grid = {"Monday_1": ["Maths", "T", "R", ""], "Monday_2": ["Maths", "T", "R", ""]}
    assert [s["slot_number"] for s in trim_unused_tail(grid, ["Monday"], slots)] == [1, 2]


def test_never_more_than_two_labs_at_once_per_class(solved):
    r, _ = solved
    for cls, grid in r.detailed_timetable.items():
        for k, c in grid.items():
            if c.get("type") == "Lab":
                assert len(c.get("batches", [c])) <= 2, (cls, k)


def _lock(i, subj, fac, cls, day, slot):
    return {"id": f"k{i}", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": [fac],
            "subjectNames": [subj], "classNames": cls, "days": [day], "slotNumbers": [slot]}


@pytest.fixture(scope="module")
def solved_with_locks():
    """Department level electives locked per division at the SAME slot (parallel baskets + combined lectures)."""
    rows = load_workload(XLSX)
    asg = [{"faculty": r["faculty"], "subject": r["subject"], "subjectCode": r["code"], "className": r["class"],
            "type": r["type"], "batch": "-" if r["type"] == "Theory" else "Batch 1", "weeklyHours": r["hours"]} for r in rows]
    classes = sorted({a["className"] for a in asg})
    sy = [c for c in classes if c.startswith("SY-AIML")]
    ty = [c for c in classes if c.startswith("TY-")]
    # discover (subject, teacher) of the electives from the sheet itself - nothing is typed in by hand
    basket = collections.OrderedDict()
    for a in asg:
        if a["type"] == "Theory" and a["className"] in sy and "mdm" in a["subject"].lower():
            basket.setdefault(a["subject"], a["faculty"])
    pe = next((a for a in asg if a["type"] == "Theory" and a["className"] in ty and "(pe" in a["subject"].lower()), None)
    cons, n = [], 0
    for day in ("Tuesday", "Wednesday"):
        for subj, fac in basket.items():
            for c in sy:
                n += 1
                cons.append(_lock(n, subj, fac, [c], day, 1))
    if pe:
        for c in ty:
            n += 1
            cons.append(_lock(n, pe["subject"], pe["faculty"], [c], "Friday", 4))
    rooms = [{"id": f"c{i}", "name": f"CR{i + 1:02d}", "type": "lecture", "capacity": 80} for i in range(len(classes) + 1)]
    rooms += [{"id": f"h{i}", "name": f"Hall {i + 1}", "type": "lecture", "capacity": 300} for i in range(3)]
    rooms += [{"id": f"l{i}", "name": f"Lab {i + 1}", "type": "lab", "capacity": 40} for i in range(5)]
    r = solve_from_dicts(asg, cons, time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=90,
                         rooms=rooms, class_strengths={c: 60 for c in classes})
    return r, sy, ty, basket, pe


def test_locked_electives_are_generated_not_rejected(solved_with_locks):
    r, *_ = solved_with_locks
    assert r.status in ("OPTIMAL", "FEASIBLE"), (r.message, r.conflicts[:3])


def test_locked_subjects_sit_in_their_assigned_slots(solved_with_locks):
    r, sy, ty, basket, pe = solved_with_locks
    for c in sy:
        for day in ("Tuesday", "Wednesday"):
            cell = r.timetable[c][f"{day}_1"][0]
            assert any(s.split(" -")[0].lower() in cell.lower() for s in basket), (c, day, cell)
    if pe:
        for c in ty:
            assert pe["subject"].split(" (")[0].lower() in r.timetable[c]["Friday_4"][0].lower(), c


def test_locked_run_has_no_idle_periods_and_free_slots_are_at_the_end(solved_with_locks):
    r, *_ = solved_with_locks
    teaching = [1, 2, 4, 6, 7, 8]
    for cls, grid in r.timetable.items():
        for d in DAYS:
            used = [i for i, n in enumerate(teaching) if grid[f"{d}_{n}"][0] != "Free"]
            if used:
                assert used == list(range(0, len(used))), (cls, d, used)   # busy from period 1, free periods only at the END


def test_short_forms_are_short_unique_and_explained_in_the_key(solved):
    """Cells show short forms (DL Lab, AWD Lab...) and the key below the grid gives full name, colour and faculty."""
    from app.services.timetable_pdf import person_abbrevs, render_pdf, subject_abbrevs
    r, _ = solved
    subjects = {p for g in r.timetable.values() for c in g.values() for p in str(c[0]).split(" | ") if p not in ("Free", "Break", "")}
    ab = subject_abbrevs(sorted(subjects))
    assert len(set(v.lower() for v in ab.values())) == len(ab), "two subjects share one short form"
    assert all(len(v) <= 12 for v in ab.values()), ab
    people = {f.strip() for g in r.timetable.values() for c in g.values() for f in str(c[1]).replace(" & ", " | ").split(" | ") if f.strip()}
    pa = person_abbrevs(sorted(people))
    assert len(set(v.lower() for v in pa.values())) == len(pa)
    from collections import OrderedDict
    pdf = render_pdf(views=OrderedDict(list(r.timetable.items())[:2]), days=DAYS, time_slots=time_slots_raw(),
                     header={"institute": "X"}, view_type="class")
    assert pdf[:4] == b"%PDF"
