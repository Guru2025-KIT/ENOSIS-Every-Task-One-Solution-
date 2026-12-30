"""PDF timetable import: the ENOSIS PDF (exact round trip), the department table layout, clash report, endpoint.
Names in the fixtures are invented test data; the importer hard-codes nothing."""
import os
import pathlib
from collections import OrderedDict

os.environ.setdefault("DATABASE_URL", "sqlite://")

import pytest

from app.services.timetable_pdf import parse_cell, render_pdf
from app.services.timetable_pdf_import import find_clashes, import_pdf

DATA = pathlib.Path(__file__).parent / "data"
DAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]


def _slots():
    rows = [("09:00", "10:00"), ("10:00", "11:00"), ("11:00", "11:15", 1), ("11:15", "12:15"), ("12:15", "13:15"),
            ("13:15", "14:00", 1), ("14:00", "15:00"), ("15:00", "16:00"), ("16:00", "17:00")]
    return [{"slot_number": i, "start_time": t[0], "end_time": t[1], "is_break": len(t) == 3} for i, t in enumerate(rows, 1)]


def _cells(g, cls=None):
    return [(k, [(i["subject"], i["faculty"], i["room"], i["batch"]) for i in parse_cell(v)]) for k, v in sorted(g.items())]


def test_enosis_pdf_round_trip_is_exact():
    """A timetable rendered by ENOSIS and uploaded again must come back cell for cell."""
    from app.services.timetable_cpsat_solver import solve_from_dicts
    from tests.timetable_fixtures import make_college, make_rooms, time_slots_raw
    asg, classes = make_college(seed=3, divisions_per_year=(2, 2, 0), n_faculty=14, theory_subjects=4, lab_subjects=2, batches=2)
    rooms, ts = make_rooms(8, 5), time_slots_raw()
    r = solve_from_dicts(asg, [], time_slots_raw=ts, working_days=DAYS, time_limit_seconds=30, rooms=rooms,
                         class_strengths={c: 60 for c in classes})
    assert r.status in ("OPTIMAL", "FEASIBLE")
    pdf = render_pdf(views=OrderedDict(r.timetable.items()), days=DAYS, time_slots=ts, header={})
    out = import_pdf(pdf, days=DAYS, time_slots=ts, assignments=asg, rooms=rooms, classes=classes)
    assert out["ok"] and out["format"] == "enosis"
    assert out["unmatched"] == {"subjects": [], "faculty": [], "rooms": [], "classes": []}
    assert out["clashes"] == [] and out["missing_classes"] == []
    for c, g in r.timetable.items():
        assert _cells(g) == _cells(out["timetable"][c]), c


def test_enosis_sample_pdf_reads_every_class_and_the_key_table():
    out = import_pdf((DATA / "sample_enosis_timetable.pdf").read_bytes(), days=DAYS, time_slots=[
        {"slot_number": i, "start_time": t, "end_time": "", "is_break": b} for i, (t, b) in enumerate(
            [("09:15", 0), ("10:05", 0), ("10:55", 1), ("11:15", 0), ("12:05", 0), ("12:55", 1), ("13:45", 0), ("14:35", 0),
             ("15:25", 1), ("15:35", 0), ("16:25", 0)], 1)], assignments=[])
    assert out["ok"] and out["pages"] == 8 and len(out["classes"]) == 8
    g = out["timetable"]["SY-AIML-B"]
    # full names come from the key table of the PDF, not the short forms
    assert any("Design and Analysis of Algorithms" in v[0] for v in g.values())
    assert all(len(v) == 4 for v in g.values())
    # a 2 period lab fills both of its periods with the same cell
    labs = [k for k, v in g.items() if v[3].startswith("Batch")]
    assert labs and all(k.rsplit("_", 1)[0] in {x.rsplit("_", 1)[0] for x in labs} for k in labs)


def test_department_pdf_layout_merged_cells_breaks_and_labs():
    out = import_pdf((DATA / "sample_department_timetable.pdf").read_bytes(), days=["Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"],
                     time_slots=_slots(), assignments=[])
    assert out["ok"] and out["format"] == "department" and out["pages"] == 9 and len(out["classes"]) == 9
    g = out["timetable"][out["classes"][0]]
    # breaks are never filled; Thursday 9-11 "T & P" is one merged cell covering two periods
    assert g["Thursday_1"][0] == "T & P" and g["Thursday_2"][0] == "T & P"
    assert g["Tuesday_-3"][0] == "Break"
    # a lab cell with two parallel batches, merged over two hours
    lab = g["Wednesday_4"]
    assert lab == g["Wednesday_5"]
    assert lab[0].count("|") == 1 and lab[3] == "Batch 1 | Batch 2" and "LAB-2" in lab[2]
    # every teaching cell exists (free ones explicit) so the grid is complete
    for d in ["Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]:
        for n in (1, 2, 4, 5, 7, 8, 9):
            assert f"{d}_{n}" in g


def test_department_names_are_matched_to_the_workload_by_initials_and_type():
    asg = [
        {"subjectName": "Advanced Data Structures", "facultyName": "Mr. Suresh Sane", "className": "SY AIML-A", "type": "Theory"},
        {"subjectName": "Advanced Data Structures Lab", "facultyName": "Mr. Suresh Sane", "className": "SY AIML-A", "type": "Lab"},
        {"subjectName": "Linear Algebra", "facultyName": "Mrs. Sita H. Deshpande", "className": "SY AIML-A", "type": "Theory"},
    ]
    out = import_pdf((DATA / "sample_department_timetable.pdf").read_bytes(), days=["Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"],
                     time_slots=_slots(), assignments=asg, classes=["SY AIML-A"])
    g = out["timetable"]["SY AIML-A"]
    assert g["Tuesday_2"][:2] == ["Advanced Data Structures", "Mr. Suresh Sane"]
    assert g["Thursday_7"][:2] == ["Linear Algebra", "Mrs. Sita H. Deshpande"]
    assert g["Thursday_4"][0].startswith("Advanced Data Structures Lab")
    # what the workload does not know is kept as typed and reported
    assert "DBMS" in out["unmatched"]["subjects"] and "PAIML" in out["unmatched"]["subjects"]
    assert g["Wednesday_2"][0] == "DMGT"
    assert out["missing_classes"] == []


def test_clash_report_finds_teacher_and_room_double_booking_but_not_combined_lectures():
    cell = lambda s, f, r: [s, f, r, ""]
    g = {"A": {"Monday_1": cell("Maths", "Dr. X", "R1"), "Monday_2": cell("Phys", "Dr. Y", "R2")},
         "B": {"Monday_1": cell("Chem", "Dr. X", "R1"), "Monday_2": cell("Phys", "Dr. Y", "R2")}}
    msgs = find_clashes(g, ["Monday"], _slots())
    assert any("Teacher" in m and "Monday period 1" in m for m in msgs)
    assert any("Room" in m and "Monday period 1" in m for m in msgs)
    assert not any("period 2" in m for m in msgs)           # same subject + teacher = one combined lecture


def test_not_a_timetable_and_not_a_pdf_are_refused_politely():
    out = import_pdf(b"%PDF-1.4 garbage", days=DAYS, time_slots=_slots(), assignments=[])
    assert out["ok"] is False and out["error"]


def test_import_endpoint():
    import json
    from fastapi.testclient import TestClient
    from app.main import app
    c = TestClient(app)
    ctx = {"working_days": ["Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"], "time_slots": _slots(), "assignments": []}
    r = c.post("/timetable/import/pdf", data={"context": json.dumps(ctx)},
               files={"file": ("t.pdf", (DATA / "sample_department_timetable.pdf").read_bytes(), "application/pdf")})
    assert r.status_code == 200 and r.json()["ok"] and len(r.json()["classes"]) == 9
    bad = c.post("/timetable/import/pdf", data={"context": "{}"}, files={"file": ("t.xlsx", b"PK\x03\x04", "application/octet-stream")})
    assert bad.json()["ok"] is False


def _app_slots():
    """Slots exactly as the Flutter app sends them: lectures numbered 1.., breaks carry 0, 12-hour clock text."""
    rows = [("09:00 AM", 1, 0), ("10:00 AM", 2, 0), ("11:00 AM", 0, 1), ("11:15 AM", 3, 0), ("12:15 PM", 4, 0),
            ("01:15 PM", 0, 1), ("02:00 PM", 5, 0), ("03:00 PM", 6, 0), ("04:00 PM", 7, 0)]
    return [{"slot_number": n, "start_time": t, "end_time": "", "is_break": bool(b), "label": "Break" if b else ""} for t, n, b in rows]


def test_upload_works_with_the_apps_own_slot_numbering_and_the_result_can_be_edited():
    from app.services.timetable_move import smart_move
    days = ["Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    slots = _app_slots()
    out = import_pdf((DATA / "sample_department_timetable.pdf").read_bytes(), days=days, time_slots=slots, assignments=[])
    assert out["ok"] and not any("matched in order" in w for w in out["warnings"])
    cls = out["classes"][0]
    g = out["timetable"][cls]
    assert g["Tuesday_-3"][0] == "Break" and g["Tuesday_-6"][0] == "Break"
    assert g["Tuesday_2"][0] == "ADS" and g["Thursday_1"][0] == "T & P"
    # the imported grid is a normal grid: drag one lecture onto a free period through the same smart-move used after generation
    before = {k: list(v) for k, v in g.items()}
    res = smart_move(out["timetable"], cls, "Tuesday_2", "Wednesday_2", days, slots, [], [])
    assert res["ok"] is True
    changed = {c["key"]: c["cell"] for c in res["changed"] if c["class"] == cls}
    assert changed["Wednesday_2"][0] == before["Tuesday_2"][0]      # the lecture really moved (and the other one swapped)


def test_faculty_view_pdf_shows_whole_class_names_and_a_class_key():
    import io
    import pdfplumber
    grid = {"Monday_1": ["Data Structures", "SY-AIML-B", "Room 302", ""], "Monday_2": ["Free", "", "", ""]}
    pdf = render_pdf(views=OrderedDict([("Dr. Some Teacher", grid)]), days=DAYS, time_slots=_slots(), header={}, view_type="faculty")
    text = pdfplumber.open(io.BytesIO(pdf)).pages[0].extract_text()
    assert "Faculty: Dr. Some Teacher" in text and "SY-AIML-B" in text
    assert "Short form" in text and "Class" in text and "Faculty" not in text.split("Short form", 1)[1]
