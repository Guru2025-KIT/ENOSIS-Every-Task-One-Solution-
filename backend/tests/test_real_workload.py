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
    assert seen and max(seen.values()) == 1, [k for k, v in seen.items() if v > 1][:5]


def test_parallel_labs_exist(solved):
    r, _ = solved
    parallel = 0
    for grid in r.detailed_timetable.values():
        parallel += sum(1 for c in grid.values() if c.get("type") == "Lab" and len(c.get("batches", [])) > 1)
    assert parallel > 0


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
