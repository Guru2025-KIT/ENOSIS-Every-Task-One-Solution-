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


def test_impossible_locks_are_reported_by_name_and_nothing_is_moved():
    asg = [{"faculty": f"Dr. T{i}", "subject": f"Sub {i}", "className": "C-A", "type": "Theory", "batch": "-",
            "weeklyHours": 6} for i in range(6)]          # 36 periods = the whole week
    cons = [{"id": "l1", "category": "Fixed Slot | Locked (Old Honours)", "intent": "fixed", "subjectNames": ["Old Honours"],
             "classNames": ["C-A"], "days": ["Monday"], "slotNumbers": [1]}]
    out = solve_from_dicts(asg, cons, time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=30,
                           rooms=make_rooms(2, 1))
    # strict locking: the week is already full, so the extra lock is reported instead of being moved or dropped
    assert out.status == "INFEASIBLE", out.conflicts
    assert out.conflicts and not out.timetable


def test_locked_slot_is_kept_exactly_in_the_result():
    asg = [{"faculty": "Dr. A", "subject": "Sub A", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 3},
           {"faculty": "Dr. B", "subject": "Sub B", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 3}]
    cons = [{"id": "l", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": ["Dr. A"], "subjectNames": ["Sub A"],
             "classNames": ["C-A"], "days": ["Thursday"], "slotNumbers": [4]}]
    out = solve_from_dicts(asg, cons, time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=20,
                           rooms=make_rooms(2, 1))
    assert out.status in ("OPTIMAL", "FEASIBLE")
    assert "Sub A" in str(out.detailed_timetable["C-A"]["Thursday_4"])


def test_continuous_theory_block_is_one_consecutive_lecture():
    """block_size = N consecutive periods form one lecture; works for any subject (nothing is subject-specific)."""
    asg = [{"faculty": "Dr. A", "subject": "Sub A", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 4, "blockSize": 2},
           {"faculty": "Dr. B", "subject": "Sub B", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 3},
           {"faculty": "Dr. C", "subject": "Sub C", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 3, "blockSize": 3}]
    out = solve_from_dicts(asg, [], time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=20,
                           rooms=make_rooms(2, 1))
    assert out.status in ("OPTIMAL", "FEASIBLE"), out.conflicts
    grid = out.detailed_timetable["C-A"]
    for sub, size in (("Sub A", 2), ("Sub C", 3)):
        per_day = {}
        for k, cell in grid.items():
            if sub in str(cell):
                d, n = k.rsplit("_", 1)
                per_day.setdefault(d, []).append(int(n))
        runs = sorted(len(v) for v in per_day.values())
        assert all(r >= size for r in runs), (sub, per_day)


def test_two_clashing_locks_are_reported_naming_both_and_nothing_is_moved():
    asg = [{"faculty": "Dr. X", "subject": "Sub One", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 3},
           {"faculty": "Dr. X", "subject": "Sub Two", "className": "C-B", "type": "Theory", "batch": "-", "weeklyHours": 3}]
    def lock(i, sub, cls):
        return {"id": f"k{i}", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": ["Dr. X"],
                "subjectNames": [sub], "classNames": [cls], "days": ["Tuesday"], "slotNumbers": [2]}
    out = solve_from_dicts(asg, [lock(1, "Sub One", "C-A"), lock(2, "Sub Two", "C-B")], time_slots_raw=time_slots_raw(),
                           working_days=DAYS, time_limit_seconds=20, rooms=make_rooms(2, 1))
    assert out.status == "INFEASIBLE"
    msg = " ".join(out.conflicts)
    assert "Sub One" in msg and "Sub Two" in msg and "Tuesday" in msg and "Dr. X" in msg


def test_division_balance_note_names_the_missing_subject():
    from app.services.workload_template import division_balance_notes
    rows = [{"className": c, "subjectName": s, "type": "Theory"} for c in ("SY-X-A", "SY-X-B", "SY-X-C") for s in ("Maths", "Physics")]
    rows = [r for r in rows if not (r["className"] == "SY-X-C" and r["subjectName"] == "Physics")]
    notes = division_balance_notes(rows)
    assert len(notes) == 1 and "SY-X-C" in notes[0] and "Physics" in notes[0]


def test_block_in_sheet_survives_as_batch_text_and_is_scheduled_as_a_block():
    res = _wb(regular=[("C-A", "Sub", "S1", "Dr. A", 4, 2)])
    a = res["assignments"][0]
    assert a["batch"] == "Block 2" and a["blockSize"] == 2
    row = {k: a[k] for k in ("facultyName", "subjectName", "className", "type", "batch", "weeklyHours")}
    asg = [{"faculty": row["facultyName"], "subject": row["subjectName"], "className": row["className"], "type": "Theory",
            "batch": row["batch"], "weeklyHours": row["weeklyHours"]}]     # blockSize deliberately missing: only batch text
    out = solve_from_dicts(asg, [], time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=15, rooms=make_rooms(2, 1))
    grid = out.detailed_timetable["C-A"]
    days = {}
    for k, c in grid.items():
        if "Sub" in str(c):
            d, n = k.rsplit("_", 1); days.setdefault(d, []).append(int(n))
    assert all(len(v) == 2 and v[1] - v[0] == 1 for v in days.values()), days


def test_parallel_batches_column_is_read_and_does_not_confuse_the_batch_column():
    wb = build_workbook({LABS: [["C-A", "Project Lab", "P1", "Batch 1", "Dr. A", 2, "Yes"],
                                ["C-A", "Project Lab", "P1", "Batch 2", "Dr. B", 2, "Yes"],
                                ["C-A", "Other Lab", "O1", "Batch 1", "Dr. C", 2, ""]]})
    res = parse_workbook(wb)
    labs = {(a["subjectName"], a["batch"]): a for a in res["assignments"]}
    assert labs[("Project Lab", "Batch 1")]["parallelBatches"] is True
    assert labs[("Project Lab", "Batch 2")]["parallelBatches"] is True
    assert "parallelBatches" not in labs[("Other Lab", "Batch 1")]
    assert labs[("Project Lab", "Batch 2")]["batch"] == "Batch 2"


def test_lock_on_a_subject_without_faculty_binds_to_it_whatever_the_placeholder():
    """'-', '.', 'TBA' or blank on either side means 'no teacher': the lock must attach to the subject, not become an extra session."""
    for placeholder_sheet, placeholder_lock in (("", "-"), ("TBA", "."), (".", "-"), ("-", "-")):
        asg = [{"faculty": f"Dr. T{i}", "subject": f"Core {i}", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 5}
               for i in range(5)]
        asg.append({"faculty": placeholder_sheet, "subject": "Open Elective", "className": "C-A", "type": "Theory", "batch": "-", "weeklyHours": 2})
        cons = [{"id": "l", "category": "Fixed Slot | Locked", "intent": "fixed", "facultyNames": [placeholder_lock],
                 "subjectNames": ["Open Elective"], "classNames": ["C-A"], "days": ["Friday"], "slotNumbers": [4]}]
        out = solve_from_dicts(asg, cons, time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=30,
                               rooms=make_rooms(2, 1))
        assert out.status in ("OPTIMAL", "FEASIBLE"), (placeholder_sheet, placeholder_lock, out.conflicts)
        assert "Open Elective" in str(out.detailed_timetable["C-A"]["Friday_4"])
        assert not any("NOT in the workload" in c for c in out.conflicts), out.conflicts


def test_institutional_elective_without_teacher_is_one_lecture_for_all_divisions():
    """OE with 'no teacher' written differently per division ('-', 'TBA', '.', blank) is still ONE lecture for the cohort."""
    asg = []
    for c, ph in (("TY-A", "-"), ("TY-B", "TBA"), ("TY-C", "")):
        asg += [{"faculty": f"Dr. {c}{i}", "subject": f"Core {i}", "className": c, "type": "Theory", "batch": "-", "weeklyHours": 5}
                for i in range(5)]
        asg.append({"faculty": ph, "subject": "OE - II", "className": c, "type": "Theory", "batch": "-", "weeklyHours": 3})
    out = solve_from_dicts(asg, [], time_slots_raw=time_slots_raw(), working_days=DAYS, time_limit_seconds=40,
                           rooms=make_rooms(5, 2))
    assert out.status in ("OPTIMAL", "FEASIBLE"), out.conflicts
    when = {c: {k for k, v in g.items() if "OE - II" in str(v)} for c, g in out.detailed_timetable.items()}
    assert len(when["TY-A"]) == 3 and when["TY-A"] == when["TY-B"] == when["TY-C"], when
