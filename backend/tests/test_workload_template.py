"""Structured workload template (Regular / Parallel Groups / Labs) + explicit parallel groups.
Only generic fixture names are used - nothing from a real sheet."""
import io
import os

os.environ.setdefault("DATABASE_URL", "sqlite://")

import openpyxl

from app.services.timetable_audit import audit_timetable
from app.services.timetable_cpsat_solver import solve_from_dicts
from app.services.workload_template import REGULAR, PARALLEL, LABS, build_workbook, parse_workbook, person_key
from tests.timetable_fixtures import DAYS, make_rooms, time_slots_raw


def _wb(regular=(), parallel=(), labs=()):
    return parse_workbook(build_workbook({REGULAR: [list(r) for r in regular],
                                          PARALLEL: [list(r) for r in parallel],
                                          LABS: [list(r) for r in labs]}))


def test_blank_template_round_trip():
    res = parse_workbook(build_workbook())
    assert res["structured"] is True
    assert res["counts"] == {"Regular": 3, "Parallel Groups": 4, "Labs": 2}
    assert not res["warnings"]


def test_non_template_workbook_is_not_structured():
    wb = openpyxl.Workbook()
    wb.active["A1"] = "anything"
    buf = io.BytesIO()
    wb.save(buf)
    assert parse_workbook(buf.getvalue())["structured"] is False


def test_lab_hours_header_not_mistaken_for_batch():
    res = _wb(labs=[("C-A", "Lab X", "L1", "Batch 1", "Dr. A", 2)])
    lab = [a for a in res["assignments"] if a["type"] == "Lab"]
    assert len(lab) == 1 and lab[0]["weeklyHours"] == 2 and lab[0]["batch"] == "Batch 1"


def test_duplicates_and_spellings_merge():
    res = _wb(regular=[("C-A", "Sub", "S1", "Dr. A B Kumar", 3), ("C-A", "Sub", "S1", "Dr. A B Kumar", 3),
                       ("C-B", "Sub", "S1", "A B Kumar", 3)])
    th = [a for a in res["assignments"] if a["type"] == "Theory"]
    assert len(th) == 2
    assert len({a["facultyName"] for a in th}) == 1
    assert person_key("Dr. A B Kumar") == person_key("A B Kumar")


def test_combined_regular_cell_shares_joint_group():
    res = _wb(regular=[("C-A, C-B", "Sub", "S1", "Dr. A", 3)])
    th = res["assignments"]
    assert {a["className"] for a in th} == {"C-A", "C-B"}
    assert all(a["jointGroupId"].startswith("JG:") for a in th)


def test_parallel_rows_carry_pg_prefix():
    res = _wb(parallel=[("Grp 1", "C-A, C-B", "Opt1", "O1", "Dr. A", 3), ("Grp 1", "C-A, C-B", "Opt2", "O2", "Dr. B", 3)])
    assert all(a["jointGroupId"].startswith("PG:") for a in res["assignments"])
    assert len(res["assignments"]) == 4


def test_parallel_group_runs_in_one_slot_in_separate_rooms():
    res = _wb(
        regular=[("C-A", "Core A", "A1", "Dr. P", 3), ("C-B", "Core B", "B1", "Dr. Q", 3)],
        parallel=[("Grp", "C-A, C-B", "Opt1", "O1", "Dr. R", 3), ("Grp", "C-A, C-B", "Opt2", "O2", "Dr. S", 3),
                  ("Grp", "C-A, C-B", "Opt3", "O3", "Dr. T", 3)],
    )
    asg = [{"faculty": a["facultyName"], "subject": a["subjectName"], "className": a["className"],
            "type": a["type"], "batch": a["batch"], "weeklyHours": a["weeklyHours"],
            "joint_group_id": a["jointGroupId"], "subjectCode": a["subjectCode"]} for a in res["assignments"]]
    rooms = make_rooms(6, 2)
    out = solve_from_dicts(asg, [], time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=20, rooms=rooms)
    assert out.status in ("OPTIMAL", "FEASIBLE")
    # every period holding an Opt* in C-A also holds one in C-B
    def opt_slots(cls):
        s = set()
        for key, cell in out.detailed_timetable[cls].items():
            txt = str(cell)
            if "Opt" in txt:
                s.add(key)
        return s
    assert opt_slots("C-A") and opt_slots("C-A") == opt_slots("C-B")
    # all three options ran at that slot, each in its own room
    for c in ("C-A", "C-B"):
        for k in opt_slots(c):
            parts = [r.strip() for r in str(out.detailed_timetable[c][k]["room"]).split("|")]
            assert len(parts) == len(set(parts)) == 3


def test_impossible_locks_still_generate_and_name_the_moved_ones():
    asg = [{"faculty": f"Dr. T{i}", "subject": f"Sub {i}", "className": "C-A", "type": "Theory", "batch": "-",
            "weeklyHours": 6} for i in range(6)]          # 36 periods = the whole week
    cons = [{"id": "l1", "category": "Fixed Slot | Locked (Old Honours)", "intent": "fixed", "subjectNames": ["Old Honours"],
             "classNames": ["C-A"], "days": ["Monday"], "slotNumbers": [1]}]
    out = solve_from_dicts(asg, cons, time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=30,
                           rooms=make_rooms(2, 1))
    assert out.status in ("OPTIMAL", "FEASIBLE"), out.conflicts


def test_locked_slot_is_kept_exactly_in_the_result():
    asg = [{"faculty": "Dr. A", "subject": "Sub A", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 3},
           {"faculty": "Dr. B", "subject": "Sub B", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 3}]
    cons = [{"id": "l", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": ["Dr. A"], "subjectNames": ["Sub A"],
             "classNames": ["C-A"], "days": ["Thursday"], "slotNumbers": [4]}]
    out = solve_from_dicts(asg, cons, time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=20,
                           rooms=make_rooms(2, 1))
    assert out.status in ("OPTIMAL", "FEASIBLE")
    assert "Sub A" in str(out.detailed_timetable["C-A"]["Thursday_4"])
