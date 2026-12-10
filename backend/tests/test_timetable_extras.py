import json
from unittest.mock import patch, MagicMock

import pytest
from fastapi.testclient import TestClient

from app.main import app
from app.db.base import SessionLocal
from app.models.user import User
from app.models.academic import RoomType
from app.schemas.timetable import (
    TimetableGenerationRequest,
    SolverDivision,
    SolverSubject,
    SolverRoom,
    SolverAssignment,
    SolverUnavailability,
    SolverSoftConstraint,
    TimetableEntryResult,
)
from app.services.timetable_solver import generate_timetable
from app.services.timetable_validator import validate_generated_timetable

client = TestClient(app)


def _auth_headers(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


# ---------------------------------------------------------------------------
# Unit tests for Validator and Solver Extras
# ---------------------------------------------------------------------------

def test_independent_validator_passes():
    request = TimetableGenerationRequest(
        divisions=[SolverDivision(id="div-1", name="Div A", strength=60)],
        subjects=[SolverSubject(id="sub-1", name="Math", weekly_lectures=2, is_lab=False, lab_sessions_per_week=0, lab_block_size=0)],
        rooms=[SolverRoom(id="room-1", name="R101", type=RoomType.LECTURE, capacity=70)],
        assignments=[SolverAssignment(faculty_id="fac-1", subject_id="sub-1", division_id="div-1")],
        working_days=5,
        periods_per_day=8,
    )
    entries = [
        TimetableEntryResult(division_id="div-1", subject_id="sub-1", faculty_id="fac-1", room_id="room-1", day=0, slot=0),
        TimetableEntryResult(division_id="div-1", subject_id="sub-1", faculty_id="fac-1", room_id="room-1", day=1, slot=1),
    ]
    passed, conflicts = validate_generated_timetable(request, entries)
    assert passed
    assert len(conflicts) == 0


def test_independent_validator_fails_on_double_booking():
    request = TimetableGenerationRequest(
        divisions=[
            SolverDivision(id="div-1", name="Div A", strength=60),
            SolverDivision(id="div-2", name="Div B", strength=60),
        ],
        subjects=[SolverSubject(id="sub-1", name="Math", weekly_lectures=2, is_lab=False, lab_sessions_per_week=0, lab_block_size=0)],
        rooms=[SolverRoom(id="room-1", name="R101", type=RoomType.LECTURE, capacity=70)],
        assignments=[
            SolverAssignment(faculty_id="fac-1", subject_id="sub-1", division_id="div-1"),
            SolverAssignment(faculty_id="fac-1", subject_id="sub-1", division_id="div-2"),
        ],
        working_days=5,
        periods_per_day=8,
    )
    # Faculty is in two places at once!
    entries = [
        TimetableEntryResult(division_id="div-1", subject_id="sub-1", faculty_id="fac-1", room_id="room-1", day=0, slot=0),
        TimetableEntryResult(division_id="div-2", subject_id="sub-1", faculty_id="fac-1", room_id="room-1", day=0, slot=0),
    ]
    passed, conflicts = validate_generated_timetable(request, entries)
    assert not passed
    assert any(c.type == "validation_faculty_double_booked" for c in conflicts)


def test_independent_validator_fails_on_capacity_mismatch():
    request = TimetableGenerationRequest(
        divisions=[SolverDivision(id="div-1", name="Div A", strength=80)],
        subjects=[SolverSubject(id="sub-1", name="Math", weekly_lectures=1, is_lab=False, lab_sessions_per_week=0, lab_block_size=0)],
        rooms=[SolverRoom(id="room-1", name="R101", type=RoomType.LECTURE, capacity=50)], # Too small!
        assignments=[SolverAssignment(faculty_id="fac-1", subject_id="sub-1", division_id="div-1")],
    )
    entries = [
        TimetableEntryResult(division_id="div-1", subject_id="sub-1", faculty_id="fac-1", room_id="room-1", day=0, slot=0)
    ]
    passed, conflicts = validate_generated_timetable(request, entries)
    assert not passed
    assert any(c.type == "validation_capacity_mismatch" for c in conflicts)


# ---------------------------------------------------------------------------
# Integration tests for new endpoints
# ---------------------------------------------------------------------------

def test_schedule_config_endpoint(admin_token):
    headers = _auth_headers(admin_token)
    
    # 1. Get default config
    response = client.get("/timetable/schedule-config", headers=headers)
    assert response.status_code == 200
    assert response.json()["working_days"] in (5, 6)


    # 2. Update config
    update_data = {
        "working_days": 5,
        "day_names": ["Mon", "Tue", "Wed", "Thu", "Fri"],
        "periods_per_day": 7,
        "period_duration_minutes": 50,
        "start_time": "08:30",
        "break_slots": [3],
        "break_labels": {"3": "Lunch"},
        "time_limit_seconds": 15
    }
    response = client.post("/timetable/schedule-config", json=update_data, headers=headers)
    assert response.status_code == 200
    assert response.json()["periods_per_day"] == 7
    assert response.json()["break_slots"] == [3]


def test_constraints_crud_endpoints(admin_token):
    headers = _auth_headers(admin_token)
    
    # Ensure fac-temp-id user exists in DB
    db = SessionLocal()
    if not db.query(User).filter(User.id == "fac-temp-id").first():
        db.add(User(id="fac-temp-id", email="fac-temp@test.com", full_name="Dr. Smith", hashed_password="pw"))
        db.commit()
    db.close()

    # 1. Create constraint
    payload = {
        "constraint_type": "faculty_unavailable",
        "priority": "hard",
        "payload": {"faculty_id": "fac-temp-id", "day": 1, "slot": 4},
        "description": "Dr. Smith unavailable Tue Slot 5"
    }
    response = client.post("/timetable/constraints", json=payload, headers=headers)
    if response.status_code != 201:
        print("DEBUG RESPONSE FAIL:", response.json())
    assert response.status_code == 201
    c_id = response.json()["id"]
    assert response.json()["priority"] == "hard"

    # 2. List constraints
    response = client.get("/timetable/constraints", headers=headers)
    assert response.status_code == 200
    assert any(c["id"] == c_id for c in response.json())

    # 3. Delete constraint
    response = client.delete(f"/timetable/constraints/{c_id}", headers=headers)
    assert response.status_code == 200
    
    # Verify deleted
    response = client.get("/timetable/constraints", headers=headers)
    assert not any(c["id"] == c_id for c in response.json())


def test_pre_validate_endpoint(admin_token):
    headers = _auth_headers(admin_token)
    response = client.get("/timetable/validate", headers=headers)
    assert response.status_code == 200
    assert "valid" in response.json()
    assert "conflicts" in response.json()


def test_generation_history_endpoint(admin_token):
    headers = _auth_headers(admin_token)
    response = client.get("/timetable/history", headers=headers)
    assert response.status_code == 200
    assert isinstance(response.json(), list)


def test_voice_tts_endpoint(faculty_user):
    import sys
    _, token = faculty_user
    payload = {
        "text": "Your timetable configuration is valid.",
        "role": "assistant"
    }

    # Inject a mock edge_tts module into sys.modules so it can be patched
    # regardless of whether the real package is installed.
    mock_edge_tts = MagicMock()
    mock_communicate = MagicMock()
    mock_communicate.return_value.save = MagicMock()
    mock_edge_tts.Communicate = mock_communicate
    sys.modules.setdefault("edge_tts", mock_edge_tts)

    with patch("app.api.routes.voice.HAS_EDGE_TTS", True), \
         patch.dict(sys.modules, {"edge_tts": mock_edge_tts}):

        with patch("builtins.open", MagicMock(
            return_value=MagicMock(
                __enter__=MagicMock(
                    return_value=MagicMock(read=lambda: b"fake-mp3-bytes")
                )
            )
        )):
            response = client.post("/voice/tts", json=payload, headers=_auth_headers(token))

    # Should fall back cleanly or succeed
    assert response.status_code in (200, 503)


def test_voice_parse_constraint_endpoint(faculty_user):
    _, token = faculty_user
    payload = {
        "speech_text": "Prof. Sharma is unavailable on Tuesday slot 1"
    }

    response = client.post("/voice/parse-constraint", json=payload, headers=_auth_headers(token))
    assert response.status_code == 200
    data = response.json()
    # The NLP parser must return a structured response — either parsed or not
    assert "parsed_successfully" in data
    assert "confirmation_message" in data


def test_institutional_course_crud_endpoints(admin_token):
    headers = _auth_headers(admin_token)
    
    # 1. Create institutional course
    payload = {
        "course_name": "Professional Ethics",
        "course_code": "PE101",
        "year": 1,
        "divisions": ["TE-A", "TE-B"],
        "day": 1,
        "start_slot": 2,
        "duration_slots": 1
    }
    response = client.post("/timetable/institutional-courses", json=payload, headers=headers)
    assert response.status_code == 201
    course_id = response.json()["id"]
    assert response.json()["course_name"] == "Professional Ethics"
    assert response.json()["divisions"] == ["TE-A", "TE-B"]

    # 2. List institutional courses
    response = client.get("/timetable/institutional-courses", headers=headers)
    assert response.status_code == 200
    assert any(c["id"] == course_id for c in response.json())

    # 3. Delete institutional course
    response = client.delete(f"/timetable/institutional-courses/{course_id}", headers=headers)
    assert response.status_code == 200
    
    # Verify deleted
    response = client.get("/timetable/institutional-courses", headers=headers)
    assert not any(c["id"] == course_id for c in response.json())


def test_shared_course_crud_endpoints(admin_token):
    headers = _auth_headers(admin_token)
    
    # First, let's get or create a mock faculty to associate with the shared course
    # (Since shared course creation checks if faculty_id is valid in db)
    # Using current admin user's ID
    me_resp = client.get("/auth/me", headers=headers)
    assert me_resp.status_code == 200
    my_id = me_resp.json()["id"]

    # 1. Create shared course
    payload = {
        "course_name": "Advanced AI",
        "course_code": "CS401",
        "year": 1,
        "divisions": ["TE-A", "TE-B"],
        "faculty_id": my_id,
        "duration_slots": 1,
        "weekly_sessions": 2,
        "session_type": "lecture"
    }
    response = client.post("/timetable/shared-courses", json=payload, headers=headers)
    assert response.status_code == 201
    course_id = response.json()["id"]
    assert response.json()["course_name"] == "Advanced AI"

    # 2. List shared courses
    response = client.get("/timetable/shared-courses", headers=headers)
    assert response.status_code == 200
    assert any(c["id"] == course_id for c in response.json())

    # 3. Delete shared course
    response = client.delete(f"/timetable/shared-courses/{course_id}", headers=headers)
    assert response.status_code == 200
    
    # Verify deleted
    response = client.get("/timetable/shared-courses", headers=headers)
    assert not any(c["id"] == course_id for c in response.json())


def test_excel_upload_validation_rejection(admin_token):
    headers = _auth_headers(admin_token)
    
    # Try uploading a completely garbage file as excel, it should raise a 400 rejection
    import io
    fake_file = io.BytesIO(b"garbage content")
    response = client.post(
        "/timetable/upload-excel",
        files={"file": ("test.xlsx", fake_file, "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")},
        headers=headers
    )
    assert response.status_code == 400
    assert "Failed to parse" in response.json()["detail"]


def test_timetable_pdf_export_single_all_and_mixed_free_cells():
    time_slots = [
        {"slot_number": 1, "lecture_number": 1, "start_time": "09:00 AM", "end_time": "10:00 AM", "is_break": False, "label": "Slot 1"},
        {"slot_number": 0, "lecture_number": 0, "start_time": "10:00 AM", "end_time": "10:15 AM", "is_break": True, "label": "Break"},
        {"slot_number": 2, "lecture_number": 2, "start_time": "10:15 AM", "end_time": "11:15 AM", "is_break": False, "label": "Slot 2"},
        {"slot_number": 3, "lecture_number": 3, "start_time": "11:15 AM", "end_time": "12:15 PM", "is_break": False, "label": "Slot 3"},
    ]
    grid = {
        "Monday_1": ["Free | Data Structures", " | Dr. A. Sharma", " | CR-101", " | All"],
        "Monday_2": ["DSA Lab | OS Lab", "Dr. A. Sharma | Prof. B. Verma", "Lab-1 | Lab-2", "B1 | B2"],
        "Monday_3": ["DSA Lab | OS Lab", "Dr. A. Sharma | Prof. B. Verma", "Lab-1 | Lab-2", "B1 | B2"],
    }

    single_resp = client.post(
        "/timetable/export/pdf",
        json={
            "view_title": "CLASS View - SY-A",
            "view_type": "class",
            "target": "SY-A",
            "all_classes": False,
            "days": ["Monday", "Tuesday"],
            "time_slots": time_slots,
            "grid_data": grid,
            "multi_grid_data": {"SY-A": grid, "SY-B": grid},
        },
    )
    assert single_resp.status_code == 200
    assert single_resp.headers["content-type"] == "application/pdf"
    assert single_resp.content.startswith(b"%PDF-")

    all_resp = client.post(
        "/timetable/export/pdf",
        json={
            "view_title": "All Classes Master Timetable",
            "view_type": "class",
            "target": "ALL",
            "all_classes": True,
            "days": ["Monday", "Tuesday"],
            "time_slots": time_slots,
            "multi_grid_data": {"SY-A": grid, "SY-B": grid},
            "classes": ["SY-A", "SY-B"],
        },
    )
    assert all_resp.status_code == 200
    assert all_resp.content.startswith(b"%PDF-")

    # Verify consecutive lab slots merge even when parallel batch track order differs
    from app.services.timetable_pdf import build_page_model
    reordered_grid = {
        "Monday_1": ["Free | Data Structures", " | Dr. A. Sharma", " | CR-101", " | All"],
        "Monday_2": ["DSA Lab | OS Lab", "Dr. A. Sharma | Prof. B. Verma", "Lab-1 | Lab-2", "B1 | B2"],
        "Monday_3": ["OS Lab | DSA Lab", "Prof. B. Verma | Dr. A. Sharma", "Lab-2 | Lab-1", "B2 | B1"],
    }
    model = build_page_model(reordered_grid, ["Monday"], time_slots)
    lab_blocks = [b for b in model["blocks"] if b["is_lab"]]
    assert len(lab_blocks) == 1
    assert lab_blocks[0]["span"] == 2
    assert len(lab_blocks[0]["items"]) == 2

