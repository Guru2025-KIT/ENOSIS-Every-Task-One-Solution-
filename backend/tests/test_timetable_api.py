"""
Integration tests for the Timetable module — these go through the real
HTTP layer, real auth/permission checks, and the real database, unlike
test_timetable_solver.py which tests the solver in isolation. Together
they cover: "is the algorithm correct?" (solver test) and
"is it wired up correctly end-to-end?" (this file).

Run with: pytest tests/test_timetable_api.py -v
"""
from unittest.mock import patch

from fastapi.testclient import TestClient

from app.main import app

client = TestClient(app)


def _auth_headers(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


def test_non_admin_cannot_create_division_when_access_restricted(faculty_user):
    """OPEN_TIMETABLE_ACCESS defaults to True (a testing convenience —
    see app/core/config.py), so this test explicitly restricts access to
    prove the underlying permission check itself is still correct."""
    _, faculty_token = faculty_user
    with patch("app.api.deps.settings.OPEN_TIMETABLE_ACCESS", False):
        response = client.post(
            "/timetable/divisions",
            json={"name": "TE-Z", "strength": 60},
            headers=_auth_headers(faculty_token),
        )
    assert response.status_code == 403


def test_admin_can_create_division(admin_token):
    response = client.post(
        "/timetable/divisions",
        json={"name": "TE-Setup-Test", "strength": 60},
        headers=_auth_headers(admin_token),
    )
    assert response.status_code == 201
    assert response.json()["name"] == "TE-Setup-Test"


def test_full_generation_flow(admin_token, faculty_user):
    """
    The real end-to-end path: admin sets up divisions/subjects/rooms/
    assignments -> triggers generation -> the assigned faculty member can
    view their own resulting timetable via GET /timetable/me.
    """
    faculty_id, faculty_token = faculty_user
    headers = _auth_headers(admin_token)

    # 1. Set up a division
    division = client.post(
        "/timetable/divisions",
        json={"name": "TE-Flow-Test", "strength": 50},
        headers=headers,
    ).json()

    # 2. Set up a subject (lecture-only, keep it simple)
    subject = client.post(
        "/timetable/subjects",
        json={"name": "Software Engineering", "code": "SE301", "weekly_lectures": 3},
        headers=headers,
    ).json()

    # 3. Set up a room
    room = client.post(
        "/timetable/rooms",
        json={"name": "Room T1", "type": "lecture", "capacity": 60},
        headers=headers,
    ).json()

    # 4. Assign the faculty member to teach this subject to this division
    assignment_response = client.post(
        "/timetable/assignments",
        json={"faculty_id": faculty_id, "subject_id": subject["id"], "division_id": division["id"]},
        headers=headers,
    )
    assert assignment_response.status_code == 201

    # 5. Generate
    generate_response = client.post("/timetable/generate", headers=headers)
    assert generate_response.status_code == 200
    body = generate_response.json()
    assert body["status"] in ("OPTIMAL", "FEASIBLE")
    assert body["total_entries"] >= 1

    # 6. The assigned faculty can see their own timetable
    my_timetable = client.get("/timetable/me", headers=_auth_headers(faculty_token))
    assert my_timetable.status_code == 200
    entries = my_timetable.json()
    assert any(e["subject_name"] == "Software Engineering" for e in entries)
    assert any(e["division_name"] == "TE-Flow-Test" for e in entries)
    assert any(e["room_name"] == "Room T1" for e in entries)

    # 7. The division's full timetable is also viewable
    division_timetable = client.get(f"/timetable/division/{division['id']}", headers=_auth_headers(faculty_token))
    assert division_timetable.status_code == 200
    assert len(division_timetable.json()) >= 1


def test_generate_requires_admin_when_access_restricted(faculty_user):
    _, faculty_token = faculty_user
    with patch("app.api.deps.settings.OPEN_TIMETABLE_ACCESS", False):
        response = client.post("/timetable/generate", headers=_auth_headers(faculty_token))
    assert response.status_code == 403


def test_unauthenticated_requests_are_rejected():
    with patch("app.api.deps.settings.OPEN_TIMETABLE_ACCESS", False):
        response = client.get("/timetable/divisions")
        assert response.status_code == 401

        response = client.post("/timetable/generate")
        assert response.status_code == 401


def test_viewing_unknown_division_returns_404(faculty_user):
    _, faculty_token = faculty_user
    response = client.get("/timetable/division/does-not-exist", headers=_auth_headers(faculty_token))
    assert response.status_code == 404


def test_assignment_rejects_unknown_faculty_id(admin_token):
    headers = _auth_headers(admin_token)
    division = client.post(
        "/timetable/divisions", json={"name": "TE-Ref-Test", "strength": 50}, headers=headers
    ).json()
    subject = client.post(
        "/timetable/subjects", json={"name": "Test Subject", "weekly_lectures": 1}, headers=headers
    ).json()

    response = client.post(
        "/timetable/assignments",
        json={"faculty_id": "does-not-exist", "subject_id": subject["id"], "division_id": division["id"]},
        headers=headers,
    )
    assert response.status_code == 404


def test_seed_sample_data_then_generate(faculty_user):
    """The real end-to-end proof for the one-tap seeder: seed, then
    generate, and confirm real entries come back for the seeding user."""
    faculty_id, faculty_token = faculty_user
    headers = _auth_headers(faculty_token)

    seed = client.post("/timetable/seed-sample-data", headers=headers)
    assert seed.status_code == 200
    body = seed.json()
    assert body["divisions_created"] == 2
    assert body["subjects_created"] == 4
    assert body["assignments_created"] == 8

    generate = client.post("/timetable/generate", headers=headers)
    assert generate.status_code == 200
    assert generate.json()["total_entries"] > 0

    my_timetable = client.get("/timetable/me", headers=headers)
    assert my_timetable.status_code == 200
    assert len(my_timetable.json()) > 0


def test_seed_sample_data_requires_timetable_manager_access(faculty_user):
    _, faculty_token = faculty_user
    with patch("app.api.deps.settings.OPEN_TIMETABLE_ACCESS", False):
        response = client.post("/timetable/seed-sample-data", headers=_auth_headers(faculty_token))
    assert response.status_code == 403


def test_room_import_is_idempotent_and_retires_auto_created_rooms(admin_token):
    """Importing the same sheet twice never multiplies rooms, and rooms invented by an earlier publish are retired."""
    import io, openpyxl
    from app.db.base import SessionLocal
    from app.models.academic import Room, RoomType
    h = _auth_headers(admin_token)
    db = SessionLocal()
    db.add(Room(id="auto-lab-9", name="Lab 9", type=RoomType.LAB, capacity=60, is_active=True))
    db.commit()
    db.close()

    wb = openpyxl.Workbook()
    ws = wb.active
    ws.append(["Room Name", "Type", "Capacity", "Building", "Equipment"])
    ws.append(["ZZLAB-3", "Lab", 40, "AIML", "Computers Lab"])
    ws.append(["ZZCR-01", "Classroom", 100, "AIML", "Lecture Hall"])
    buf = io.BytesIO(); wb.save(buf)

    def upload():
        return client.post("/timetable/rooms/import-excel", headers=h, files={"file": ("rooms.xlsx", buf.getvalue(), "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")})
    r1 = upload(); r2 = upload()
    assert r1.status_code == 200 and r2.status_code == 200
    assert r2.json()["created"] == 0 and r2.json()["updated"] == 2
    names = [r["name"] for r in client.get("/timetable/rooms", headers=h).json()]
    assert names.count("ZZLAB-3") == 1 and "Lab 9" not in names


def test_workload_row_create_edit_delete_touches_only_that_row(admin_token):
    h = _auth_headers(admin_token)
    base = {"facultyName": "Edit Test Teacher", "subjectName": "Edit Test Subject", "subjectCode": "ETS1",
            "className": "ET-Class-A", "type": "Theory", "batch": "-", "weeklyHours": 3}
    other = {**base, "className": "ET-Class-B"}
    assert client.post("/timetable/workload/save", json={"assignment": base}, headers=h).json()["status"] == "created"
    assert client.post("/timetable/workload/save", json={"assignment": other}, headers=h).json()["status"] == "created"

    def rows():
        r = client.get("/timetable/assignments-detailed", headers=h).json()
        return [x for x in r if x["subject_name"].startswith("Edit Test")]

    assert len(rows()) == 2
    # edit ONLY the class-A row: hours and teacher
    edited = {**base, "facultyName": "Edit Test Teacher Two", "weeklyHours": 5}
    res = client.post("/timetable/workload/save", json={"assignment": edited, "original": base}, headers=h).json()
    assert res["status"] == "updated"
    got = {x["class_name"]: x for x in rows()}
    assert got["ET-Class-A"]["weekly_hours"] == 5 and got["ET-Class-A"]["faculty_name"] == "Edit Test Teacher Two"
    assert got["ET-Class-B"]["weekly_hours"] == 3 and got["ET-Class-B"]["faculty_name"] == "Edit Test Teacher"
    # a continuous lecture and a parallel-batch lab survive the round trip
    blk = {**other, "subjectName": "Edit Test Block", "blockSize": 2, "weeklyHours": 4}
    lab = {**other, "subjectName": "Edit Test Lab", "type": "Lab", "batch": "Batch 1", "parallelBatches": True, "weeklyHours": 2}
    client.post("/timetable/workload/save", json={"assignment": blk}, headers=h)
    client.post("/timetable/workload/save", json={"assignment": lab}, headers=h)
    got = {x["subject_name"]: x for x in rows()}
    assert got["Edit Test Block"]["batch"] == "Block 2"
    assert got["Edit Test Lab"]["joint_group_id"] == "PARALLEL_BATCHES"
    # delete the class-A row only
    d = client.post("/timetable/workload/delete", json={**edited}, headers=h).json()
    assert d["count"] == 1
    assert {x["class_name"] for x in rows() if x["subject_name"] == "Edit Test Subject"} == {"ET-Class-B"}


def test_clear_all_locks_removes_every_saved_lock(admin_token):
    h = _auth_headers(admin_token)
    locks = [{"class_name": "CL-A", "subject_name": "Maths", "faculty_name": "T1", "day_name": "Monday", "slot_number": n}
             for n in (1, 2, 3)]
    assert client.put("/timetable/locks", json={"locks": locks}, headers=h).json()["saved"] == 3

    def active():
        return [c for c in client.get("/timetable/constraints", headers=h).json()
                if c["constraint_type"] in ("fixed_slot", "fixed", "lock")]

    assert len(active()) >= 3
    assert client.put("/timetable/locks", json={"locks": []}, headers=h).json()["saved"] == 0
    assert active() == []


def test_new_department_reset_removes_everything_of_the_previous_one(admin_token):
    """Publish a timetable for 'department 1', reset the workspace, and nothing of it may be left to leak into the next one."""
    h = _auth_headers(admin_token)
    asg = {"facultyName": "Dept One Teacher", "subjectName": "Dept One Subject", "subjectCode": "D1S", "className": "D1-A",
           "type": "Theory", "batch": "-", "weeklyHours": 3}
    client.post("/timetable/workload/save", json={"assignment": asg}, headers=h)
    client.post("/timetable/rooms", json={"name": "D1 Room", "type": "lecture", "capacity": 60}, headers=h)
    pub = client.post("/timetable/publish", headers=h, json={
        "timetable": {"D1-A": {"Monday_1": ["Dept One Subject", "Dept One Teacher", "D1 Room", "All"]}},
        "assignments": [asg]})
    assert pub.status_code == 200, pub.text
    assert any(r["name"] == "D1 Room" for r in client.get("/timetable/rooms", headers=h).json())
    assert client.get("/timetable/published", headers=h).json()

    res = client.post("/timetable/reset-workspace", json={}, headers=h)
    assert res.status_code == 200, res.text
    assert not any(x["class_name"] == "D1-A" for x in client.get("/timetable/assignments-detailed", headers=h).json())
    assert not any(r["name"] == "D1 Room" for r in client.get("/timetable/rooms", headers=h).json())
    pub_after = client.get("/timetable/published", headers=h).json()
    assert "D1-A" not in str(pub_after)
    assert client.get("/timetable/constraints", headers=h).json() == []
