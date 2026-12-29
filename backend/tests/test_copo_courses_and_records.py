"""CO-PO: semester-wise courses from the workload, custom subjects, saved records, dynamic calculator."""
import uuid
import pytest
from fastapi.testclient import TestClient

from app.main import app
from app.db.base import SessionLocal
from app.models.academic import Division, Subject, TeachingAssignment
from app.models.user import User, UserRole
from app.core.security import create_access_token, hash_password
from app.services.copo_courses import (
    class_year_and_semester, semester_number, term_parity, parse_semester_text, record_progress,
)

client = TestClient(app)


def _faculty(db, name):
    u = User(email=f"{uuid.uuid4().hex[:8]}@t.test", full_name=name, hashed_password=hash_password("x12345678"),
             role=UserRole.FACULTY)
    db.add(u); db.commit(); db.refresh(u)
    return u, {"Authorization": f"Bearer {create_access_token(u.id)}"}


def test_semester_is_derived_from_class_name_and_term():
    assert semester_number(2, "odd") == 3 and semester_number(2, "even") == 4
    assert term_parity("Even 2026") == "even" and term_parity(None) == "odd"
    assert class_year_and_semester("SY-A", 1, None, "even") == (2, 4)       # class name beats the stored year
    assert class_year_and_semester("TE Comp B", 1, None, "odd") == (3, 5)
    assert class_year_and_semester("Whatever", 4, None, "odd") == (4, 7)     # falls back to stored year
    assert class_year_and_semester("SY-A", 2, "Semester V", "odd") == (3, 5)  # explicit semester wins
    assert parse_semester_text("Sem IV") == 4 and parse_semester_text("Odd 2025") is None


def test_courses_come_from_workload_semester_wise_and_only_for_that_faculty():
    db = SessionLocal()
    try:
        tag = uuid.uuid4().hex[:5]
        me, h_me = _faculty(db, "Me Teacher")
        other, _ = _faculty(db, "Other Teacher")
        d1 = Division(name=f"SY-A-{tag}", year=2, division_code="A")
        d2 = Division(name=f"SY-B-{tag}", year=2, division_code="B")
        d3 = Division(name=f"TY-A-{tag}", year=3, division_code="A")
        s1 = Subject(name=f"Algo {tag}", code=f"A{tag}")
        s2 = Subject(name=f"Compilers {tag}", code=f"C{tag}")
        s3 = Subject(name=f"Secret {tag}", code=f"S{tag}")
        db.add_all([d1, d2, d3, s1, s2, s3]); db.commit()
        for sub, div, fac in [(s1, d1, me), (s1, d2, me), (s2, d3, me), (s3, d1, other)]:
            db.add(TeachingAssignment(faculty_id=fac.id, subject_id=sub.id, division_id=div.id,
                                      session_type="theory", weekly_count=3))
        db.commit()

        data = client.get("/api/copo/courses", headers=h_me).json()
        names = {c["name"]: c for c in data["courses"]}
        assert f"Secret {tag}" not in names                       # another faculty's subject
        assert len(names[f"Algo {tag}"]["divisions"]) == 2        # two classes -> one course
        assert names[f"Algo {tag}"]["semester"] in ("Semester III", "Semester IV")
        assert names[f"Compilers {tag}"]["year"] == "T.Y. B.Tech"
        sems = {g["semester_number"] for g in data["semesters"]}
        assert any(s in sems for s in (3, 4)) and any(s in sems for s in (5, 6))
    finally:
        db.close()


def test_faculty_can_add_edit_and_delete_a_custom_subject_and_it_shows_in_the_list():
    db = SessionLocal()
    try:
        _, h = _faculty(db, "Adder")
    finally:
        db.close()
    body = {"name": "Quantum Computing", "year": 4, "semester_number": 7,
            "co_descriptions": ["Explain qubits", "Apply gates", "Analyse algorithms"]}
    r = client.post("/api/copo/custom-courses", json=body, headers=h)
    assert r.status_code == 201, r.text
    cid = r.json()["id"]
    assert r.json()["semester"] == "Semester VII" and len(r.json()["cos"]) == 3

    listed = client.get("/api/copo/courses", headers=h).json()
    mine = [c for c in listed["courses"] if c.get("id") == cid]
    assert mine and mine[0]["is_custom"] and mine[0]["semester_number"] == 7

    assert client.post("/api/copo/custom-courses", json={**body, "co_descriptions": []}, headers=h).status_code == 400
    body["code"] = r.json()["code"]
    assert client.post("/api/copo/custom-courses", json=body, headers=h).status_code == 409

    body["co_descriptions"].append("Evaluate error correction")
    assert len(client.put(f"/api/copo/custom-courses/{cid}", json=body, headers=h).json()["cos"]) == 4
    assert client.delete(f"/api/copo/custom-courses/{cid}", headers=h).status_code == 200
    assert not [c for c in client.get("/api/copo/courses", headers=h).json()["courses"] if c.get("id") == cid]


def test_saved_record_round_trips_and_is_private_to_the_faculty():
    db = SessionLocal()
    try:
        _, h1 = _faculty(db, "One")
        _, h2 = _faculty(db, "Two")
    finally:
        db.close()
    payload = {"matrix": [[3, 0], [0, 2]], "roster": [{"roll_no": "1"}],
               "ise1": {"scores": [{"roll_no": "1", "marks": 7}]}, "survey": []}
    assert client.get("/api/copo/records/X1?academic_year=2025-26", headers=h1).json() == {"exists": False}
    r = client.put("/api/copo/records/X1", json={"academic_year": "2025-26", "course_name": "X", "payload": payload}, headers=h1)
    assert r.status_code == 200 and r.json()["progress"] == round(100 * 3 / 7)
    got = client.get("/api/copo/records/X1?academic_year=2025-26", headers=h1).json()
    assert got["exists"] and got["payload"] == payload
    assert client.get("/api/copo/records/X1?academic_year=2025-26", headers=h2).json() == {"exists": False}
    payload["roster"] = []
    client.put("/api/copo/records/X1", json={"academic_year": "2025-26", "payload": payload}, headers=h1)
    assert client.get("/api/copo/records", headers=h1).json()["records"][0]["progress"] == round(100 * 2 / 7)
    assert record_progress({}) == 0


def _req(**master):
    return {
        "master": {"course_code": "T", "course_name": "T", "target_attainment": 2.0, **master},
        "matrix": {"matrix": [[3] + [0] * 13 for _ in range(3)]},
        "total_strength": 4, "roster": None,
        "ise1": {"exam_type": "ISE1", "max_marks": 10, "mapped_co": "CO1", "mapped_cos": ["CO1"],
                 "scores": [{"roll_no": str(i), "marks": 9} for i in range(4)]},
        "ise2": {"exam_type": "ISE2", "max_marks": 10, "mapped_co": "CO2", "mapped_cos": ["CO2"], "scores": []},
        "mse": {"exam_type": "MSE", "questions": [{"question_id": "Q1", "co_tag": "CO1", "max_marks": 10},
                                                   {"question_id": "Q2", "co_tag": "CO3", "max_marks": 10}],
                "student_scores": [{"roll_no": str(i), "scores": {"Q1": 2, "Q2": 9}} for i in range(4)]},
        "ese": {"exam_type": "ESE", "questions": [], "student_scores": []},
        "survey": {"responses": []},
    }


def test_calculator_handles_any_number_of_cos_and_skips_exams_with_no_marks():
    rep = client.post("/api/copo/calculate", json=_req()).json()
    assert rep["co_ids"] == ["CO1", "CO2", "CO3"]                      # 3 matrix rows -> 3 COs
    co = {c["co_id"]: c for c in rep["co_attainments"]}
    assert co["CO2"]["remark"] == "No data"                            # ISE2 had no marks: not "Level 0"
    assert co["CO3"]["direct_attainment"] == 3.0
    assert co["CO1"]["survey_collected"] is False and co["CO1"]["final_attainment"] == co["CO1"]["direct_attainment"]
    assert rep["overall_course_attainment"] == round((co["CO1"]["final_attainment"] + 3.0) / 2, 2)
    assert any("CO2" in w for w in rep["warnings"])


def test_direct_attainment_is_the_plain_average_of_the_exams():
    equal = client.post("/api/copo/calculate", json=_req()).json()["co_attainments"][0]
    # CO1: ISE1 level 3 (all 9/10), MSE Q1 level 0 (all 2/10)  -> plain average 1.5
    assert equal["direct_attainment"] == 1.5
    # typed weights are ignored: Direct is always the plain average
    heavy = client.post("/api/copo/calculate", json=_req(exam_weights={"ISE1": 30, "MSE": 10})).json()["co_attainments"][0]
    assert heavy["direct_attainment"] == 1.5
    # an exam switched off (not conducted) is left out of the average
    off = client.post("/api/copo/calculate", json=_req(exam_weights={"MSE": 0})).json()["co_attainments"][0]
    assert off["direct_attainment"] == 3.0 and off["exams_used"] == ["ISE1"]


def test_excel_export_uses_the_same_numbers_as_the_calculation():
    import io, openpyxl
    body = _req(exam_weights={"ISE1": 30, "MSE": 10})
    body["survey"] = {"responses": [{"co_id": "CO1", "strongly_agree_3": 4, "agree_2": 0, "neutral_1": 0}]}
    rep = client.post("/api/copo/calculate", json=body).json()
    r = client.post("/api/copo/export-excel", json=body)
    assert r.status_code == 200, r.text
    from tests.xl_recalc import recalculated
    ws = recalculated(r.content)["Final CO Attainment"]          # the cells are formulas: recalculate first
    rows = {row[1]: row for row in ws.iter_rows(values_only=True) if row[1] in ("CO1", "CO2", "CO3", "CO4", "CO5")}
    assert set(rows) == {"CO1", "CO2", "CO3"}                          # 3 COs, not a fixed 5
    assert rows["CO1"][4] == rep["co_attainments"][0]["final_attainment"]
    assert rows["CO2"][6] == "No data"
