import uuid
import io
import csv
import re
import threading
import logging
import openpyxl
from collections import defaultdict
from datetime import datetime, timezone
from typing import Any

logger = logging.getLogger("timetable")

from fastapi import APIRouter, Depends, HTTPException, status, UploadFile, File, Form, Response, Body
from sqlalchemy import func
from sqlalchemy.orm import Session

from app.api.deps import get_current_user, require_timetable_manager, get_optional_current_user
from app.services.timetable_export_service import generate_timetable_excel, generate_timetable_pdf
from app.core.config import settings
from app.db.base import get_db
from app.models.academic import (
    Division, Subject, Room, RoomType, TeachingAssignment, FacultyUnavailability,
    InstitutionalCourse, SharedCourse
)
from app.models.sli import Department, Semester, AcademicClass, Enrollment, Student
from app.models.timetable import TimetableEntry
from app.models.user import User, UserRole
from app.models.schedule_config import ScheduleConfig
from app.models.constraints import TimetableConstraint
from app.models.generation_history import GenerationRun
from app.schemas.timetable import (
    DivisionCreate, DivisionOut,
    SubjectCreate, SubjectOut,
    RoomCreate, RoomOut,
    TeachingAssignmentCreate, TeachingAssignmentOut,
    FacultyUnavailabilityCreate,
    ScheduleConfigCreate, ScheduleConfigOut,
    ConstraintCreate, ConstraintOut,
    TimetableGenerationRequest, SolverDivision, SolverSubject, SolverRoom,
    SolverAssignment, SolverUnavailability, SolverSoftConstraint,
    SolverInstitutionalCourse, SolverSharedCourse,
    TimetableEntryOut, CollegeInfo, GenerationRunOut, ValidationResponse,
    ConflictDetail,
    InstitutionalCourseCreate, InstitutionalCourseOut,
    SharedCourseCreate, SharedCourseOut,
    TimetableGenerateRequestBody, TimetableGenerateResponseBody
)
from app.services.timetable_solver import generate_timetable, validate_request
from app.services.timetable_cpsat_solver import solve_from_dicts
from app.services.timetable_validator import validate_generated_timetable
from app.services.timetable_preflight import run_preflight_checks
from app.services.timetable_staged_solver import StagedTimetableSolver
from app.services.notifications import notify


def _clean_title(name_str: str) -> str:
    """Helper to clean and normalize faculty titles for resilient lookup."""
    s = (name_str or "").lower().strip()
    for prefix in ["dr.", "dr ", "prof.", "prof ", "mr.", "mr ", "mrs.", "mrs ", "ms.", "ms ", "er.", "er "]:
        if s.startswith(prefix):
            s = s[len(prefix):].strip()
    return s


def _match_or_create_faculty_user(
    fac_name: str,
    user_cache: dict[str, User],
    all_existing_users: list[User],
    db: Session,
) -> User:
    """
    Find or create a faculty user. Strictly matches by exact or normalized name.
    Guarantees no accidental assignment to arbitrary users or logged-in users.
    """
    clean_fac = (fac_name or "").strip()
    if not clean_fac or clean_fac.lower() in ("-", "tba", "staff", "none", "null", "free", "break"):
        # Unassigned placeholder
        unassigned = user_cache.get("__unassigned__")
        if not unassigned:
            unassigned = db.query(User).filter(User.full_name == "Unassigned Faculty").first()
            if not unassigned:
                unassigned = User(
                    id=str(uuid.uuid4()),
                    email="unassigned.faculty@enosis.edu",
                    full_name="Unassigned Faculty",
                    hashed_password="hashed_placeholder_pw",
                    role=UserRole.FACULTY,
                )
                db.add(unassigned)
                db.flush()
            user_cache["__unassigned__"] = unassigned
        return unassigned

    fac_lower = clean_fac.lower()
    fac_title_clean = _clean_title(clean_fac)

    # 1. Exact or cleaned in cache
    if fac_lower in user_cache:
        return user_cache[fac_lower]
    if fac_title_clean and fac_title_clean in user_cache:
        return user_cache[fac_title_clean]

    # 2. Strict match against existing users list
    for u in all_existing_users:
        if not u.full_name or not u.full_name.strip():
            continue
        u_lower = u.full_name.strip().lower()
        u_clean = _clean_title(u.full_name)
        if fac_lower == u_lower or (fac_title_clean and u_clean and fac_title_clean == u_clean):
            user_cache[fac_lower] = u
            if fac_title_clean:
                user_cache[fac_title_clean] = u
            return u

    # 3. Create a new user specifically for this faculty name
    email_prefix = fac_title_clean.replace(" ", ".").replace("..", ".") if fac_title_clean else f"faculty_{uuid.uuid4().hex[:6]}"
    email_prefix = re.sub(r'[^a-zA-Z0-9.]', '', email_prefix).strip('.') or f"faculty_{uuid.uuid4().hex[:6]}"
    fac_email = f"{email_prefix}@enosis.edu"
    if db.query(User).filter(User.email == fac_email).first():
        fac_email = f"{email_prefix}_{uuid.uuid4().hex[:4]}@enosis.edu"

    new_user = User(
        id=str(uuid.uuid4()),
        email=fac_email,
        full_name=clean_fac,
        hashed_password="hashed_placeholder_pw",
        role=UserRole.FACULTY,
    )
    db.add(new_user)
    db.flush()
    all_existing_users.append(new_user)
    user_cache[fac_lower] = new_user
    if fac_title_clean:
        user_cache[fac_title_clean] = new_user
    return new_user


router = APIRouter(prefix="/timetable", tags=["timetable"])


@router.get("/college-info", response_model=CollegeInfo)
def college_info(db: Session = Depends(get_db)):
    """
    Public (no auth) — the app's splash/login/timetable screens display
    the institution's name. First checks if a database schedule configuration
    exists and has a college name, otherwise falls back to .env settings.
    """
    config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
    if config and config.college_name:
        return CollegeInfo(college_name=config.college_name)
    return CollegeInfo(college_name=settings.COLLEGE_NAME)


@router.get("/faculty-list")
def faculty_list(db: Session = Depends(get_db), _: User = Depends(require_timetable_manager)):
    """
    A minimal faculty picker for the assignment-creation screen.
    """
    from app.services.admin_service import list_faculty
    fac_list = list_faculty(db, is_active=True)
    return [{"id": u.id, "full_name": u.full_name, "email": u.email} for u in fac_list]


# ---------------------------------------------------------------------------
# Global Schedule Configuration (CRUD)
# ---------------------------------------------------------------------------

@router.get("/schedule-config", response_model=ScheduleConfigOut)
def get_schedule_config(db: Session = Depends(get_db), _: User | None = Depends(get_optional_current_user)):
    """Retrieves the active timetable schedule configuration (always uses id='default')."""
    config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
    if not config:
        # Auto-create a default configuration if none exists yet
        config = ScheduleConfig(
            id="default",
            working_days=6,
            day_names=["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"],
            periods_per_day=8,
            period_duration_minutes=60,
            lecture_duration_minutes=60,
            lab_duration_minutes=120,
            tutorial_duration_minutes=60,
            start_time="09:00",
            end_time="17:00",
            break1_enabled=True,
            break1_after_lectures=2,
            break1_duration_minutes=15,
            break2_enabled=True,
            break2_after_lectures=5,
            break2_duration_minutes=30,
            break_slots=[],
            break_labels={},
            max_lectures_per_day_per_faculty=None,
            college_name=settings.COLLEGE_NAME,
            department_name="Computer Science & Engineering",
            academic_year="2026-2027",
            semester="Odd",
            hod_name="Dr. Uma Gurav",
            time_limit_seconds=30
        )
        db.add(config)
        db.commit()
        db.refresh(config)
    return config


@router.post("/schedule-config", response_model=ScheduleConfigOut)
def update_schedule_config(
    payload: ScheduleConfigCreate,
    db: Session = Depends(get_db),
    _: User | None = Depends(require_timetable_manager)
):
    """Upserts the active schedule configuration."""
    config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
    if not config:
        config = ScheduleConfig(id="default")
        db.add(config)

    for field, value in payload.model_dump().items():
        setattr(config, field, value)

    db.commit()
    db.refresh(config)
    return config


# ---------------------------------------------------------------------------
# Generic Timetable Constraints (CRUD)
# ---------------------------------------------------------------------------

def _validate_and_normalize_constraint(payload: ConstraintCreate, db: Session) -> tuple[str, str, int, dict, str]:
    """
    Validates a constraint on save according to Step 1(d):
    - Validates rule_type against generic types
    - Checks that existing subject, faculty, division actually exist in the DB
    - Checks that slot is within range and NOT on a break slot
    - Returns (rule_type, priority, weight, payload_normalized, description)
    """
    raw_payload = payload.payload or {}

    # 1. Determine rule_type
    raw_type = (
        payload.rule_type
        or payload.constraint_type
        or raw_payload.get("rule_type")
        or raw_payload.get("category", "")
    )
    raw_lower = str(raw_type).lower()

    if "unavailable" in raw_lower or "blacklist" in raw_lower:
        rule_type = "faculty_unavailable"
    elif "fixed" in raw_lower:
        rule_type = "fixed_slot"
    elif "placement" in raw_lower or "lunch" in raw_lower or "window" in raw_lower:
        rule_type = "placement_window"
    elif "max" in raw_lower:
        rule_type = "max_per_day"
    elif "spread" in raw_lower or "consecutive" in raw_lower:
        rule_type = "spread"
    elif "lab_daily" in raw_lower or "continuity" in raw_lower:
        rule_type = "lab_daily"
    elif "no_gap" in raw_lower or "nogap" in raw_lower:
        rule_type = "no_gap"
    elif "preferred" in raw_lower or "morning" in raw_lower or "evening" in raw_lower:
        rule_type = "preferred_slot"
    else:
        rule_type = payload.rule_type or payload.constraint_type or "fixed_slot"

    valid_types = {
        "fixed_slot", "faculty_unavailable", "placement_window",
        "max_per_day", "spread", "lab_daily", "no_gap", "preferred_slot"
    }
    if rule_type not in valid_types:
        raise HTTPException(
            status_code=400,
            detail=f"Unsupported rule_type '{rule_type}'. Supported generic rules: {sorted(list(valid_types))}"
        )

    # 2. Extract scope & params
    scope = payload.scope.model_dump() if payload.scope else {}
    params = dict(payload.params or {})

    divisions_in = list(scope.get("divisions") or raw_payload.get("divisions") or raw_payload.get("classNames") or [])
    if raw_payload.get("class_name") and raw_payload.get("class_name") not in divisions_in:
        divisions_in.append(raw_payload.get("class_name"))
    if raw_payload.get("className") and raw_payload.get("className") not in divisions_in:
        divisions_in.append(raw_payload.get("className"))

    subjects_in = list(scope.get("subjects") or raw_payload.get("subjects") or raw_payload.get("subjectNames") or [])
    if raw_payload.get("subject_name") and raw_payload.get("subject_name") not in subjects_in:
        subjects_in.append(raw_payload.get("subject_name"))
    if raw_payload.get("subjectName") and raw_payload.get("subjectName") not in subjects_in:
        subjects_in.append(raw_payload.get("subjectName"))

    faculty_in = list(scope.get("faculty") or raw_payload.get("faculty") or raw_payload.get("facultyNames") or [])
    if raw_payload.get("faculty_name") and raw_payload.get("faculty_name") not in faculty_in:
        faculty_in.append(raw_payload.get("faculty_name"))
    if raw_payload.get("facultyName") and raw_payload.get("facultyName") not in faculty_in:
        faculty_in.append(raw_payload.get("facultyName"))

    session_types_in = list(scope.get("session_types") or raw_payload.get("session_types") or [])

    if "division_id" in raw_payload:
        divisions_in.append(raw_payload["division_id"])
    if "subject_id" in raw_payload:
        subjects_in.append(raw_payload["subject_id"])
    if "faculty_id" in raw_payload:
        faculty_in.append(raw_payload["faculty_id"])

    # 3. Validate entities in DB
    resolved_div_ids = []
    for d in divisions_in:
        d_str = str(d).strip()
        if not d_str:
            continue
        div_rec = db.query(Division).filter(
            (Division.id == d_str) | (Division.name.ilike(d_str)) | (Division.division_code.ilike(d_str))
        ).first()
        if not div_rec:
            # Fallback for transient / custom classes
            resolved_div_ids.append(d_str)
        else:
            resolved_div_ids.append(div_rec.id)

    resolved_sub_ids = []
    for s in subjects_in:
        s_str = str(s).strip()
        if not s_str:
            continue
        sub_rec = db.query(Subject).filter(
            (Subject.id == s_str) | (Subject.code.ilike(s_str)) | (Subject.name.ilike(s_str))
        ).first()
        if not sub_rec:
            resolved_sub_ids.append(s_str)
        else:
            resolved_sub_ids.append(sub_rec.id)

    resolved_fac_ids = []
    for f in faculty_in:
        f_str = str(f).strip()
        if not f_str:
            continue
        fac_rec = db.query(User).filter(
            (User.id == f_str) | (User.email.ilike(f_str)) | (User.full_name.ilike(f_str))
        ).first()
        if not fac_rec:
            resolved_fac_ids.append(f_str)
        else:
            resolved_fac_ids.append(fac_rec.id)

    # 4. Validate days & slots & breaks against ScheduleConfig
    config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
    if not config:
        config = ScheduleConfig(id="default", working_days=6, periods_per_day=8, break_slots=[])

    break_slots = set(config.get_break_slots())
    periods_per_day = config.periods_per_day or 8
    working_days = config.working_days or 6

    day_map = {
        "monday": 0, "tuesday": 1, "wednesday": 2, "thursday": 3, "friday": 4, "saturday": 5, "sunday": 6,
        "mon": 0, "tue": 1, "wed": 2, "thu": 3, "fri": 4, "sat": 5, "sun": 6
    }
    raw_day = params.get("day", raw_payload.get("day", (raw_payload.get("days") or [None])[0]))
    if raw_day is not None:
        if isinstance(raw_day, str) and raw_day.lower() in day_map:
            params["day"] = day_map[raw_day.lower()]
        elif isinstance(raw_day, (int, str)) and str(raw_day).isdigit():
            d_int = int(raw_day)
            if not (0 <= d_int < working_days):
                raise HTTPException(status_code=400, detail=f"Day {d_int} is out of range (0 to {working_days - 1}).")
            params["day"] = d_int

    raw_slots = params.get("slot") or raw_payload.get("slot") or params.get("slots") or raw_payload.get("slotNumbers") or []
    if not isinstance(raw_slots, list):
        raw_slots = [raw_slots]

    validated_slots = []
    for s in raw_slots:
        if s is None:
            continue
        try:
            s_val = int(s)
            if s_val >= periods_per_day and s_val <= periods_per_day:
                s_val = s_val - 1
            if not (0 <= s_val < periods_per_day):
                raise HTTPException(status_code=400, detail=f"Slot {s} is out of range (0 to {periods_per_day - 1}).")
            if s_val in break_slots:
                break_lbl = (config.break_labels or {}).get(str(s_val), "break")
                raise HTTPException(status_code=400, detail=f"Slot {s_val} is a {break_lbl} slot and cannot have classes scheduled.")
            validated_slots.append(s_val)
        except ValueError:
            pass

    if validated_slots:
        params["slot"] = validated_slots[0]
        params["slots"] = validated_slots

    if rule_type == "placement_window":
        w = str(params.get("window", raw_payload.get("window", "after_lunch"))).lower()
        if w not in ("before_lunch", "after_lunch", "slot_range"):
            raise HTTPException(
                status_code=400,
                detail=f"Invalid placement window '{w}'. Must be 'before_lunch', 'after_lunch', or 'slot_range'."
            )
        params["window"] = w

    priority = str(payload.priority or "hard").lower()
    if priority not in ("hard", "soft"):
        priority = "hard"
    weight = int(payload.weight or 10)

    normalized_payload = {
        "rule_type": rule_type,
        "scope": {
            "divisions": resolved_div_ids,
            "subjects": resolved_sub_ids,
            "faculty": resolved_fac_ids,
            "session_types": session_types_in
        },
        "params": params,
        "priority": priority,
        "weight": weight,
        "class_name": raw_payload.get("class_name") or raw_payload.get("className") or (divisions_in[0] if divisions_in else ""),
        "subject_name": raw_payload.get("subject_name") or raw_payload.get("subjectName") or (subjects_in[0] if subjects_in else ""),
        "faculty_name": raw_payload.get("faculty_name") or raw_payload.get("facultyName") or (faculty_in[0] if faculty_in else ""),
        "day_name": raw_payload.get("day_name") or raw_payload.get("day") or "",
        "slot_number": raw_payload.get("slot_number") or raw_payload.get("slot") or (params.get("slot")),
    }

    desc = payload.description or f"{rule_type.replace('_', ' ').title()} ({priority})"
    return rule_type, priority, weight, normalized_payload, desc


@router.post("/constraints", response_model=ConstraintOut, status_code=status.HTTP_201_CREATED)
def create_constraint(
    payload: ConstraintCreate,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """Creates a new timetable constraint with strict generic validation."""
    rule_type, priority, weight, normalized_payload, desc = _validate_and_normalize_constraint(payload, db)

    constraint = TimetableConstraint(
        id=str(uuid.uuid4()),
        constraint_type=rule_type,
        priority=priority,
        weight=weight,
        payload=normalized_payload,
        description=desc,
        is_active=payload.is_active
    )
    db.add(constraint)
    db.commit()
    db.refresh(constraint)
    return constraint



_locks_write_lock = threading.Lock()


@router.put("/locks")
def replace_locks(
    body: dict,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager),
):
    """Replace ALL saved slot locks with exactly the list sent (the lock screen's current state).

    Old locks never survive: they are deleted first, so a removed lock cannot come back and a lock for a
    subject that left the workload cannot be added to a class again.
    """
    with _locks_write_lock:
        db.query(TimetableConstraint).filter(
            TimetableConstraint.constraint_type.in_(["fixed_slot", "fixed", "lock"])
        ).delete(synchronize_session=False)
        n = 0
        seen = set()
        for it in body.get("locks") or []:
            if not isinstance(it, dict):
                continue
            cls = str(it.get("class_name") or "").strip()
            sub = str(it.get("subject_name") or "").strip()
            day = str(it.get("day_name") or "").strip()
            try:
                slot = int(it.get("slot_number"))
            except (TypeError, ValueError):
                continue
            fac = str(it.get("faculty_name") or "").strip()
            key = (cls.upper(), day.title(), slot)
            if not (cls and sub and day) or key in seen:
                continue
            seen.add(key)
            db.add(TimetableConstraint(
                id=str(uuid.uuid4()), constraint_type="fixed_slot", priority="hard", weight=10,
                description=f"Locked {sub} on {day} Slot {slot} for {cls}", is_active=True,
                payload={"class_name": cls, "subject_name": sub, "faculty_name": fac, "day": day, "day_name": day,
                         "slot": slot, "slot_number": slot, "order": n},
            ))
            n += 1
        db.commit()
    return {"saved": n}


@router.get("/constraints", response_model=list[ConstraintOut])
def list_constraints(db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    """Lists all active and inactive constraints saved in the database."""
    rows = db.query(TimetableConstraint).order_by(TimetableConstraint.created_at.desc()).all()
    # saved locks come back in the order they were added (first come, first served priority)
    rows.sort(key=lambda r: (r.payload or {}).get("order", 10**9) if isinstance(r.payload, dict) else 10**9)
    return rows


@router.delete("/constraints/{constraint_id}")
def delete_constraint(
    constraint_id: str,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """Deletes a constraint by ID."""
    constraint = db.query(TimetableConstraint).filter(TimetableConstraint.id == constraint_id).first()
    if not constraint:
        raise HTTPException(status_code=404, detail="Constraint not found")
    db.delete(constraint)
    db.commit()
    return {"status": "deleted"}


# ---------------------------------------------------------------------------
# Setup Data Entities (CRUD)
# ---------------------------------------------------------------------------

@router.post("/divisions", response_model=DivisionOut, status_code=status.HTTP_201_CREATED)
def create_division(payload: DivisionCreate, db: Session = Depends(get_db), _: User = Depends(require_timetable_manager)):
    division = Division(**payload.model_dump())
    db.add(division)
    db.commit()
    db.refresh(division)
    return division


@router.get("/divisions", response_model=list[DivisionOut])
def list_divisions(
    year: int | None = None,
    db: Session = Depends(get_db),
    _: User = Depends(get_current_user),
):
    query = db.query(Division)
    if year is not None:
        query = query.filter(Division.year == year)
    return query.order_by(Division.year, Division.division_code).all()


@router.put("/divisions/{division_id}", response_model=DivisionOut)
def update_division(
    division_id: str,
    payload: DivisionCreate,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """Updates an existing division by ID."""
    division = db.query(Division).filter(Division.id == division_id).first()
    if not division:
        raise HTTPException(status_code=404, detail="Division not found")
    for field, value in payload.model_dump().items():
        setattr(division, field, value)
    db.commit()
    db.refresh(division)
    return division


@router.delete("/divisions/{division_id}")
def delete_division(
    division_id: str,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """Deletes a division and its associated teaching assignments."""
    division = db.query(Division).filter(Division.id == division_id).first()
    if not division:
        raise HTTPException(status_code=404, detail="Division not found")
    # Cascade-delete assignments and timetable entries for this division
    db.query(TeachingAssignment).filter(TeachingAssignment.division_id == division_id).delete()
    db.query(TimetableEntry).filter(TimetableEntry.division_id == division_id).delete()
    db.delete(division)
    db.commit()
    return {"status": "deleted"}


@router.post("/subjects", response_model=SubjectOut, status_code=status.HTTP_201_CREATED)
def create_subject(payload: SubjectCreate, db: Session = Depends(get_db), _: User = Depends(require_timetable_manager)):
    name_clean = payload.name.strip()
    code_clean = (payload.code or "").strip().upper()

    # Check if a subject with the same code or name already exists
    existing = None
    if code_clean:
        existing = db.query(Subject).filter(Subject.code == code_clean).first()
    if not existing:
        existing = db.query(Subject).filter(Subject.name.ilike(name_clean)).first()

    if existing:
        for field, value in payload.model_dump().items():
            if value is not None:
                setattr(existing, field, value)
        db.commit()
        db.refresh(existing)
        return existing

    subject = Subject(**payload.model_dump())
    db.add(subject)
    db.commit()
    db.refresh(subject)
    return subject


@router.get("/subjects", response_model=list[SubjectOut])
def list_subjects(db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    all_subjects = db.query(Subject).filter(
        ~Subject.name.contains(" | "),
        ~Subject.name.contains(" / "),
        Subject.name != "",
    ).order_by(Subject.name.asc()).all()

    seen_names = set()
    seen_codes = set()
    unique_subjects = []
    for s in all_subjects:
        norm_name = (s.name or "").strip().lower()
        norm_code = (s.code or "").strip().lower()
        if norm_name in seen_names:
            continue
        if norm_code and norm_code in seen_codes:
            continue
        seen_names.add(norm_name)
        if norm_code:
            seen_codes.add(norm_code)
        unique_subjects.append(s)
    return unique_subjects


@router.put("/subjects/{subject_id}", response_model=SubjectOut)
def update_subject(
    subject_id: str,
    payload: SubjectCreate,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """Updates an existing subject."""
    subject = db.query(Subject).filter(Subject.id == subject_id).first()
    if not subject:
        raise HTTPException(status_code=404, detail="Subject not found")
    for field, value in payload.model_dump().items():
        setattr(subject, field, value)
    db.commit()
    db.refresh(subject)
    return subject


@router.delete("/subjects/{subject_id}")
def delete_subject(
    subject_id: str,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """Deletes a subject and its associated teaching assignments."""
    subject = db.query(Subject).filter(Subject.id == subject_id).first()
    if not subject:
        raise HTTPException(status_code=404, detail="Subject not found")
    db.query(TeachingAssignment).filter(TeachingAssignment.subject_id == subject_id).delete()
    db.query(TimetableEntry).filter(TimetableEntry.subject_id == subject_id).delete()
    db.delete(subject)
    db.commit()
    return {"status": "deleted"}


def _room_key(name: str) -> str:
    """'LAB-3', 'Lab 3' and 'lab3' are the same physical room."""
    return re.sub(r"[^a-z0-9]", "", str(name or "").lower())


_AUTO_ROOM_RE = re.compile(r"^(lab|room|classroom)[\s\-]*x?\d+(\s*-.*)?$", re.I)


def _is_auto_room(r) -> bool:
    """Leftovers created automatically by an earlier publish (generic name, default capacity, no building/equipment)."""
    if (r.building or "").strip() or (r.equipment or []):
        return False
    name = str(r.name or "").strip()
    # "Lab 3 | Lab 5 | Lab 7" is a parallel-batch cell that an old publish saved as ONE room: never a real room
    return _is_composite_room_name(name) or _AUTO_ROOM_RE.match(name) is not None


def _is_composite_room_name(name: str) -> bool:
    return "|" in name or " / " in name or "&" in name


def _retire_auto_rooms(db) -> None:
    """Deactivate rooms the app invented (combined names always; generic ones once real rooms exist)."""
    rooms = db.query(Room).filter(Room.is_active == True).all()
    has_real = any(not _is_auto_room(r) for r in rooms)
    changed = False
    for r in rooms:
        if _is_auto_room(r) and (has_real or _is_composite_room_name(str(r.name or ""))):
            r.is_active = False
            changed = True
    if changed:
        db.commit()


@router.post("/rooms", response_model=RoomOut, status_code=status.HTTP_201_CREATED)
def create_room(payload: RoomCreate, db: Session = Depends(get_db), _: User = Depends(require_timetable_manager)):
    # Check if a room with the same name already exists — upsert if so
    room_name = payload.name.strip()
    existing_room = db.query(Room).filter(Room.name.ilike(room_name)).first()
    if existing_room:
        for field, value in payload.model_dump().items():
            setattr(existing_room, field, value)
        db.commit()
        db.refresh(existing_room)
        return existing_room

    room = Room(id=str(uuid.uuid4()), **payload.model_dump())
    db.add(room)
    db.commit()
    db.refresh(room)
    return room


@router.get("/rooms", response_model=list[RoomOut])
def list_rooms(db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    _retire_auto_rooms(db)
    return db.query(Room).filter(Room.is_active == True).all()


@router.put("/rooms/{room_id}", response_model=RoomOut)
def update_room(
    room_id: str,
    payload: RoomCreate,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """Updates an existing room."""
    room = db.query(Room).filter(Room.id == room_id).first()
    if not room:
        raise HTTPException(status_code=404, detail="Room not found")
    for field, value in payload.model_dump().items():
        setattr(room, field, value)
    db.commit()
    db.refresh(room)
    return room


@router.delete("/rooms/clear-all")
def clear_all_rooms(
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """Clears every room/lab so the next generation starts clean.
    Rooms that a published timetable still points to cannot be removed (foreign key): they are switched off
    instead, so they disappear from the lists and are never used by a new generation."""
    removed, hidden = _clear_rooms(db)
    return {"status": "cleared", "removed": removed, "deactivated": hidden,
            "message": "All rooms and laboratories cleared."}


@router.delete("/rooms/{room_id}")
def delete_room(
    room_id: str,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """Deletes a room."""
    room = db.query(Room).filter(Room.id == room_id).first()
    if not room:
        raise HTTPException(status_code=404, detail="Room not found")
    db.delete(room)
    db.commit()
    return {"status": "deleted"}



def _clear_rooms(db: Session) -> tuple[int, int]:
    used = {rid for (rid,) in db.query(TimetableEntry.room_id).distinct().all() if rid}
    removed = hidden = 0
    for r in db.query(Room).all():
        if r.id in used:
            r.is_active = False
            hidden += 1
        else:
            db.delete(r)
            removed += 1
    db.commit()
    return removed, hidden


@router.post("/reset-workspace")
def reset_workspace(
    payload: dict = Body(default={}),
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager),
):
    """Start a NEW department: forget everything that belongs to the previous one (published timetable, workload,
    locks, constraints, generation history, divisions, subjects and - unless keep_rooms - rooms and labs) so nothing
    from it can leak into the next generation. The schedule configuration (days, periods, breaks) is kept."""
    keep_rooms = bool((payload or {}).get("keep_rooms", False))
    counts: dict[str, int] = {}
    for label, model in (("timetable_entries", TimetableEntry), ("unavailability", FacultyUnavailability),
                         ("constraints", TimetableConstraint), ("generation_runs", GenerationRun),
                         ("workload_rows", TeachingAssignment)):
        counts[label] = db.query(model).delete()
    db.commit()
    for label, model in (("divisions", Division), ("subjects", Subject)):
        try:
            counts[label] = db.query(model).delete()
            db.commit()
        except Exception:                      # still referenced by another module (students, assessments ...)
            db.rollback()
            counts[label] = 0
    rooms_removed = rooms_hidden = 0
    if not keep_rooms:
        rooms_removed, rooms_hidden = _clear_rooms(db)
    return {"status": "reset", "deleted": counts, "rooms_removed": rooms_removed, "rooms_deactivated": rooms_hidden,
            "message": "Previous department data cleared."}


@router.get("/workload/template")
def download_workload_template(_: User = Depends(require_timetable_manager)):
    """Blank structured workload template: Regular / Parallel Groups / Labs."""
    from app.services.workload_template import build_workbook
    return Response(
        content=build_workbook(),
        media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        headers={"Content-Disposition": "attachment; filename=enosis_workload_template.xlsx"},
    )


@router.post("/workload/parse")
def parse_workload_excel(file: UploadFile = File(...), _: User = Depends(require_timetable_manager)):
    """Reads a workbook in the structured template. structured=false means: use the legacy sheet reader."""
    from app.services.workload_template import parse_workbook
    try:
        return parse_workbook(file.file.read())
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@router.get("/rooms/template-excel")
def download_room_excel_template(_: User = Depends(require_timetable_manager)):
    """Returns a real Excel workbook template for room imports."""
    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = "Rooms Import"
    
    headers = ["Room Name", "Type", "Capacity", "Building", "Equipment"]
    ws.append(headers)
    
    sample_rows = [
        ["CR-101", "Classroom", 60, "Main Block", "Projector, Audio System"],
        ["CR-102", "Classroom", 60, "Main Block", "Projector"],
        ["LAB-201", "Lab", 30, "Tech Block", "Computers, LAN"],
        ["LAB-202", "Lab", 30, "Tech Block", "Computers, IoT Kits"],
    ]
    for row in sample_rows:
        ws.append(row)
        
    buffer = io.BytesIO()
    wb.save(buffer)
    buffer.seek(0)
    
    return Response(
        content=buffer.getvalue(),
        media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        headers={"Content-Disposition": "attachment; filename=room_import_template.xlsx"}
    )


@router.post("/rooms/import-excel")
def import_rooms_excel(
    file: UploadFile = File(...),
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """Imports rooms from an uploaded Excel (.xlsx) file, returning detailed validation and result statistics."""
    filename_lower = (file.filename or "").lower()
    if not (filename_lower.endswith('.xlsx') or filename_lower.endswith('.xls')):
        # Check if contents can be opened with openpyxl anyway
        pass
        
    contents = file.file.read()
    try:
        wb = openpyxl.load_workbook(io.BytesIO(contents))
    except Exception as e:
        raise HTTPException(status_code=400, detail=f"Invalid Excel file format: {e}")

    ws = wb.active
    processed = 0
    created = 0
    updated = 0
    rejected = 0
    errors = []

    rows = list(ws.iter_rows(values_only=True))
    if not rows:
        raise HTTPException(status_code=400, detail="Uploaded Excel file is empty.")
    uploaded_keys: set = set()

    start_idx = 0
    header_col1 = str(rows[0][0] or '').strip().lower()
    if 'room' in header_col1 or 'name' in header_col1 or 'capacity' in str(rows[0]).lower():
        start_idx = 1

    for row_idx, row in enumerate(rows[start_idx:], start=start_idx + 1):
        if not row or all(val is None or str(val).strip() == '' for val in row):
            continue

        processed += 1
        name = str(row[0]).strip() if row[0] is not None else ""
        raw_type = str(row[1]).strip() if len(row) > 1 and row[1] is not None else "Classroom"
        raw_cap = row[2] if len(row) > 2 else 60
        building = str(row[3]).strip() if len(row) > 3 and row[3] is not None else None
        equipment = str(row[4]).strip() if len(row) > 4 and row[4] is not None else None

        if not name:
            errors.append(f"Row {row_idx}: Room name is required.")
            rejected += 1
            continue

        try:
            capacity = int(raw_cap)
            if capacity <= 0:
                raise ValueError("Capacity must be positive")
        except Exception:
            errors.append(f"Row {row_idx}: Invalid capacity '{raw_cap}'. Must be a positive integer.")
            rejected += 1
            continue

        type_lower = raw_type.lower()
        if "lab" in type_lower:
            room_type = RoomType.LAB
        elif "class" in type_lower or "lecture" in type_lower or "theory" in type_lower:
            room_type = RoomType.LECTURE
        else:
            errors.append(f"Row {row_idx}: Invalid room type '{raw_type}'. Expected 'Classroom' or 'Lab'.")
            rejected += 1
            continue

        equip_list = [e.strip() for e in equipment.split(',')] if equipment else []

        existing_room = next((r for r in db.query(Room).all() if _room_key(r.name) == _room_key(name)), None)
        uploaded_keys.add(_room_key(name))
        if existing_room:
            existing_room.is_active = True
            existing_room.type = room_type
            existing_room.capacity = capacity
            if building:
                existing_room.building = building
            if equip_list:
                existing_room.equipment = equip_list
            updated += 1
        else:
            new_room = Room(
                id=str(uuid.uuid4()),
                name=name,
                type=room_type,
                capacity=capacity,
                building=building,
                equipment=equip_list,
                is_active=True
            )
            db.add(new_room)
            created += 1

    db.flush()
    # rooms that an earlier timetable publish invented ("Lab 7", "Room 101", ...) are not part of this sheet: retire them
    removed_auto = 0
    for r in db.query(Room).filter(Room.is_active == True).all():
        if _room_key(r.name) not in uploaded_keys and _is_auto_room(r):
            r.is_active = False
            removed_auto += 1
    db.commit()

    return {
        "status": "success" if rejected == 0 else "partial_success",
        "auto_rooms_removed": removed_auto,
        "processed": processed,
        "created": created,
        "updated": updated,
        "rejected": rejected,
        "errors": errors,
        "message": f"Processed {processed} rows: {created} created, {updated} updated, {rejected} rejected." + (f" {removed_auto} automatically created rooms removed." if removed_auto else "")
    }


@router.post("/assignments", response_model=TeachingAssignmentOut, status_code=status.HTTP_201_CREATED)
def create_assignment(payload: TeachingAssignmentCreate, db: Session = Depends(get_db), _: User = Depends(require_timetable_manager)):
    for model, field_id, label in [
        (User, payload.faculty_id, "faculty"),
        (Subject, payload.subject_id, "subject"),
        (Division, payload.division_id, "division"),
    ]:
        if db.query(model).filter(model.id == field_id).first() is None:
            raise HTTPException(status_code=404, detail=f"No {label} found with id {field_id}")

    assignment = TeachingAssignment(**payload.model_dump())
    db.add(assignment)
    db.commit()
    db.refresh(assignment)
    return assignment


@router.get("/assignments", response_model=list[TeachingAssignmentOut])
def list_assignments(db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    return db.query(TeachingAssignment).all()


@router.get("/assignments-detailed")
def list_assignments_detailed(db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    """Returns assignments with resolved faculty name, subject name, division name, and category for workbench display."""
    assignments = db.query(TeachingAssignment).all()
    result = []
    seen_assignments: set = set()
    for a in assignments:
        div_name = ""
        if a.division:
            div_name = a.division.name or f"Year {a.division.year} - Div {a.division.division_code}"
        else:
            div_name = "All"

        hrs = (a.weekly_count or 1) * (a.duration_slots or 1) if (a.weekly_count and a.duration_slots) else (a.weekly_count or 3)
        stype = "Lab" if (a.session_type or "").lower() == "lab" else "Theory"

        _k = (a.faculty_id, str(a.subject.name if a.subject else "").strip().lower(), a.division_id, stype,
              str(a.batch_name or "").strip().lower(), str(a.joint_group_id or ""))
        if _k in seen_assignments:
            continue                      # identical workload row stored twice
        seen_assignments.add(_k)
        result.append({
            "id": a.id,
            "faculty_id": a.faculty_id,
            "faculty_name": a.faculty.full_name if a.faculty else "Unknown",
            "subject_id": a.subject_id,
            "subject_name": a.subject.name if a.subject else "Unknown",
            "subject_code": a.subject.code if a.subject else "",
            "division_id": a.division_id,
            "division_name": div_name,
            "class_name": div_name,
            "className": div_name,
            "type": stype,
            "weekly_hours": hrs,
            "weeklyHours": hrs,
            "batch": a.batch_name or ("Batch 1" if stype == "Lab" else "-"),
            "joint_group_id": a.joint_group_id or "",
        })

    # Include Institutional Courses so they appear in Institutional Elective tray
    inst_courses = db.query(InstitutionalCourse).all()
    for ic in inst_courses:
        div_str = ", ".join(ic.divisions) if ic.divisions else f"Year {ic.year}"
        result.append({
            "id": ic.id,
            "faculty_id": ic.faculty_id,
            "faculty_name": ic.faculty.full_name if ic.faculty else "Faculty",
            "subject_id": None,
            "subject_name": ic.course_name,
            "subject_code": ic.course_code or "",
            "division_id": None,
            "division_name": div_str,
            "class_name": div_str,
            "className": div_str,
            "type": "Theory",
            "weekly_hours": ic.duration_slots or 3,
            "weeklyHours": ic.duration_slots or 3,
            "batch": "-",
            "category": "institutional",
        })

    # Include Shared / Elective Courses so they appear in Departmental Elective tray
    shared_courses = db.query(SharedCourse).all()
    for sc in shared_courses:
        div_str = ", ".join(sc.divisions) if sc.divisions else f"Year {sc.year}"
        result.append({
            "id": sc.id,
            "faculty_id": sc.faculty_id,
            "faculty_name": sc.faculty.full_name if sc.faculty else "Faculty",
            "subject_id": None,
            "subject_name": sc.course_name,
            "subject_code": sc.course_code or "",
            "division_id": None,
            "division_name": div_str,
            "class_name": div_str,
            "className": div_str,
            "type": "Lab" if (sc.session_type or "").lower() == "lab" else "Theory",
            "weekly_hours": (sc.weekly_sessions or 1) * (sc.duration_slots or 1),
            "weeklyHours": (sc.weekly_sessions or 1) * (sc.duration_slots or 1),
            "batch": "-",
            "category": "departmental",
        })

    # If no assignments exist at all, populate from existing subjects table so trays are populated
    if not result:
        subs = db.query(Subject).all()
        for s in subs:
            result.append({
                "id": s.id,
                "faculty_id": None,
                "faculty_name": "Faculty",
                "subject_id": s.id,
                "subject_name": s.name,
                "subject_code": s.code or "",
                "division_id": None,
                "division_name": "All",
                "class_name": "All",
                "className": "All",
                "type": "Lab" if (s.subject_type or "").lower() == "lab" else "Theory",
                "weekly_hours": 3,
                "weeklyHours": 3,
                "batch": "-",
            })

    return result


@router.delete("/assignments/{assignment_id}")
def delete_assignment(
    assignment_id: str,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """Deletes a teaching assignment by ID."""
    assignment = db.query(TeachingAssignment).filter(TeachingAssignment.id == assignment_id).first()
    if not assignment:
        raise HTTPException(status_code=404, detail="Assignment not found")
    db.delete(assignment)
    db.commit()
    return {"status": "deleted"}


@router.post("/unavailability", status_code=status.HTTP_201_CREATED)
def create_unavailability(payload: FacultyUnavailabilityCreate, db: Session = Depends(get_db), _: User = Depends(require_timetable_manager)):
    entry = FacultyUnavailability(**payload.model_dump())
    db.add(entry)
    db.commit()
    return {"status": "created"}


# ---------------------------------------------------------------------------
# Institutional Course CRUD
# ---------------------------------------------------------------------------

@router.post("/institutional-courses", response_model=InstitutionalCourseOut, status_code=status.HTTP_201_CREATED)
def create_institutional_course(
    payload: InstitutionalCourseCreate,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    if payload.faculty_id and db.query(User).filter(User.id == payload.faculty_id).first() is None:
        raise HTTPException(status_code=404, detail=f"No faculty found with id {payload.faculty_id}")
    if payload.room_id and db.query(Room).filter(Room.id == payload.room_id).first() is None:
        raise HTTPException(status_code=404, detail=f"No room found with id {payload.room_id}")

    course = InstitutionalCourse(**payload.model_dump())
    db.add(course)
    db.commit()
    db.refresh(course)
    return course


@router.get("/institutional-courses", response_model=list[InstitutionalCourseOut])
def list_institutional_courses(db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    return db.query(InstitutionalCourse).all()


@router.delete("/institutional-courses/{course_id}")
def delete_institutional_course(
    course_id: str,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    course = db.query(InstitutionalCourse).filter(InstitutionalCourse.id == course_id).first()
    if not course:
        raise HTTPException(status_code=404, detail="Institutional course not found")
    db.delete(course)
    db.commit()
    return {"status": "deleted"}


# ---------------------------------------------------------------------------
# Shared Course CRUD
# ---------------------------------------------------------------------------

@router.post("/shared-courses", response_model=SharedCourseOut, status_code=status.HTTP_201_CREATED)
def create_shared_course(
    payload: SharedCourseCreate,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    if db.query(User).filter(User.id == payload.faculty_id).first() is None:
        raise HTTPException(status_code=404, detail=f"No faculty found with id {payload.faculty_id}")
    if payload.room_id and db.query(Room).filter(Room.id == payload.room_id).first() is None:
        raise HTTPException(status_code=404, detail=f"No room found with id {payload.room_id}")

    course = SharedCourse(**payload.model_dump())
    db.add(course)
    db.commit()
    db.refresh(course)
    return course


@router.get("/shared-courses", response_model=list[SharedCourseOut])
def list_shared_courses(db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    return db.query(SharedCourse).all()


@router.delete("/shared-courses/{course_id}")
def delete_shared_course(
    course_id: str,
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    course = db.query(SharedCourse).filter(SharedCourse.id == course_id).first()
    if not course:
        raise HTTPException(status_code=404, detail="Shared course not found")
    db.delete(course)
    db.commit()
    return {"status": "deleted"}


# ---------------------------------------------------------------------------
# Pre-flight validation & Solve endpoint
# ---------------------------------------------------------------------------

def _build_generation_request(db: Session) -> TimetableGenerationRequest:
    # 1. Fetch config or default
    config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
    if not config:
        config = ScheduleConfig(
            working_days=6,
            periods_per_day=8,
            break_slots=[],
            max_lectures_per_day_per_faculty=None,
            time_limit_seconds=30
        )

    divisions = db.query(Division).all()
    subjects = db.query(Subject).all()
    rooms = db.query(Room).all()
    assignments = db.query(TeachingAssignment).all()

    # Gather legacy unavailability + generic constraints
    unavail_list = []
    legacy_unavail = db.query(FacultyUnavailability).all()
    for u in legacy_unavail:
        unavail_list.append(SolverUnavailability(faculty_id=u.faculty_id, day=u.day, slot=u.slot))

    generic_constraints = db.query(TimetableConstraint).filter(TimetableConstraint.is_active == True).all()
    soft_constraints = []

    for c in generic_constraints:
        payload = c.payload
        if c.priority == "hard" and c.constraint_type == "faculty_unavailability":
            unavail_list.append(SolverUnavailability(
                faculty_id=payload.get("faculty_id"),
                day=int(payload.get("day", 0)),
                slot=int(payload.get("slot", 0))
            ))
        elif c.priority == "soft":
            soft_constraints.append(SolverSoftConstraint(
                type=c.constraint_type,
                payload=payload
            ))

    # Gather institutional fixed courses and shared courses
    institutional_db = db.query(InstitutionalCourse).all()
    shared_db = db.query(SharedCourse).all()

    solver_institutional = [
        SolverInstitutionalCourse(
            course_name=ic.course_name,
            course_code=ic.course_code,
            year=ic.year,
            divisions=ic.divisions,
            day=ic.day,
            start_slot=ic.start_slot,
            duration_slots=ic.duration_slots,
            faculty_id=ic.faculty_id,
            room_id=ic.room_id
        ) for ic in institutional_db
    ]

    solver_shared = [
        SolverSharedCourse(
            id=sc.id,
            course_name=sc.course_name,
            course_code=sc.course_code,
            year=sc.year,
            divisions=sc.divisions,
            faculty_id=sc.faculty_id,
            room_id=sc.room_id,
            duration_slots=sc.duration_slots,
            weekly_sessions=sc.weekly_sessions,
            session_type=sc.session_type
        ) for sc in shared_db
    ]

    return TimetableGenerationRequest(
        divisions=[SolverDivision(id=d.id, name=d.name, division_code=d.division_code, year=d.year, strength=d.strength) for d in divisions],
        subjects=[
            SolverSubject(
                id=s.id, name=s.name, weekly_lectures=s.weekly_lectures,
                is_lab=s.is_lab, lab_sessions_per_week=s.lab_sessions_per_week,
                lab_block_size=s.lab_block_size
            ) for s in subjects
        ],
        rooms=[SolverRoom(id=r.id, name=r.name, type=r.type, capacity=r.capacity) for r in rooms],
        assignments=[
            SolverAssignment(faculty_id=a.faculty_id, subject_id=a.subject_id, division_id=a.division_id)
            for a in assignments
        ],
        unavailability=unavail_list,
        institutional_courses=solver_institutional,
        shared_courses=solver_shared,
        working_days=config.working_days or 6,
        periods_per_day=config.periods_per_day or 8,
        break_slots=config.break_slots or [],
        max_lectures_per_day_per_faculty=config.max_lectures_per_day_per_faculty,
        time_limit_seconds=config.time_limit_seconds or 30,
        soft_constraints=soft_constraints
    )



@router.get("/validate", response_model=ValidationResponse)
def pre_validate(db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    """Performs Stage 0 pre-solve conflict check against the current DB data."""
    valid, issues, conflicts, suggestions, summary = run_preflight_checks(db)
    return ValidationResponse(
        valid=valid,
        conflicts=conflicts,
        suggestions=suggestions,
        summary=summary,
        issues=issues
    )



@router.post("/generate")
def generate(
    payload: TimetableGenerateRequestBody | None = None,
    db: Session = Depends(get_db),
    current_user: User = Depends(require_timetable_manager),
):

    """
    Stage 2 Dynamic Timetable Generation Endpoint.
    Accepts assignments, time slots, constraints, and combined/joint class groupings in the request body.
    Returns: { status, timetable, conflictingConstraints, message, solve_time_seconds }
    """
    if payload and payload.assignments:
        # ✅ ADDED FOR DEBUGGING: Print what Flutter sent
        print("\n=== BACKEND RECEIVED CONSTRAINTS ===")
        for c in payload.constraints:
            # FastAPI parses this as a dict, so we can print it directly
            print(c)
        print("===================================\n")

        effective_working_days = payload.working_days
        if not effective_working_days:
            config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
            if config and config.day_names:
                effective_working_days = config.day_names
            else:
                effective_working_days = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

        # Persist faculty's chosen working days and schedule config to DB
        config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
        if not config:
            config = ScheduleConfig(id="default")
            db.add(config)
        if effective_working_days:
            config.working_days = len(effective_working_days)
            config.day_names = effective_working_days
        if payload.schedule_config and isinstance(payload.schedule_config, dict):
            for k, v in payload.schedule_config.items():
                if hasattr(config, k) and v is not None and k != "id":
                    setattr(config, k, v)
        db.commit()

        _retire_auto_rooms(db)
        db_rooms = db.query(Room).filter(Room.is_active == True).all()
        rooms_payload = [
            {
                "id": r.id,
                "name": r.name,
                "type": r.type.value if hasattr(r.type, "value") else str(r.type),
                "capacity": r.capacity,
            }
            for r in db_rooms
        ]

        # Merge active DB fixed/lock constraints into constraints_raw
        existing_lock_keys = set()
        for c in payload.constraints:
            c_days = c.get("days") or []
            c_slots = c.get("slotNumbers") or c.get("slot_numbers") or []
            c_classes = c.get("classNames") or c.get("class_names") or []
            for d in c_days:
                for s in c_slots:
                    for cl in c_classes:
                        try:
                            existing_lock_keys.add((str(cl).strip().upper(), str(d).strip().title(), int(s)))
                        except Exception:
                            pass

        # Locks come ONLY from the request (the lock screen's current state); saved DB rows are never re-added,
        # otherwise removed or outdated locks would silently come back.
        db_fixed_cons = []

        day_names_list = effective_working_days or ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        day_int_to_name = {idx: d for idx, d in enumerate(["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"])}

        merged_constraints = list(payload.constraints)
        for dbc in db_fixed_cons:
            p = dbc.payload or {}
            params = p.get("params", {})
            raw_day = p.get("day_name") or p.get("day") or params.get("day_name") or params.get("day")
            if isinstance(raw_day, int) and raw_day in day_int_to_name:
                day_name = day_int_to_name[raw_day]
            elif isinstance(raw_day, str) and raw_day.strip().title() in day_names_list:
                day_name = raw_day.strip().title()
            else:
                m = re.search(r"Locked (.*?) on (\w+) Slot (\d+) for (.*)", dbc.description)
                if m:
                    day_name = m.group(2).title()
                else:
                    continue

            raw_slot = p.get("slot_number") or p.get("slot") or params.get("slot") or (params.get("slots") or [None])[0]
            if raw_slot is None:
                m = re.search(r"Locked (.*?) on (\w+) Slot (\d+) for (.*)", dbc.description)
                raw_slot = int(m.group(3)) if m else None
            if raw_slot is None:
                continue
            slot_num = int(raw_slot)

            sub_name = p.get("subject_name") or p.get("subject") or ""
            cls_name = p.get("class_name") or p.get("className") or ""
            fac_name = p.get("faculty_name") or p.get("faculty") or ""

            if not sub_name or not cls_name:
                m = re.search(r"Locked (.*?) on (\w+) Slot (\d+) for (.*)", dbc.description)
                if m:
                    sub_name = sub_name or m.group(1).strip()
                    cls_name = cls_name or m.group(4).strip()

            if not cls_name or not sub_name:
                continue

            lock_key = (cls_name.strip().upper(), day_name.strip().title(), slot_num)
            if lock_key not in existing_lock_keys:
                existing_lock_keys.add(lock_key)
                merged_constraints.append({
                    "id": f"db_lock_{dbc.id}",
                    "category": f"Fixed Slot | Locked ({sub_name})",
                    "intent": "fixed",
                    "facultyNames": [fac_name] if fac_name else [],
                    "subjectNames": [sub_name],
                    "classNames": [cls_name],
                    "days": [day_name],
                    "slotNumbers": [slot_num],
                })

        solver_result = solve_from_dicts(
            assignments_raw=payload.assignments,
            constraints_raw=merged_constraints,
            combined_groups=payload.combined_groups,
            time_slots_raw=payload.time_slots,
            working_days=effective_working_days,
            time_limit_seconds=min(120, max(payload.time_limit_seconds or 0, 80)),   # compact, gap-free timetables need search time
            lecture_duration_minutes=payload.lecture_duration_minutes,
            lab_duration_minutes=payload.lab_duration_minutes,
            rooms=rooms_payload,
            class_strengths={d.name: d.strength for d in db.query(Division).all() if d.name and d.strength},
        )

        # Auto-persist optimal/feasible timetable to database for immediate live reflection
        if solver_result.status in ("OPTIMAL", "FEASIBLE") and solver_result.timetable:
            try:
                publish_timetable(
                    payload={
                        "timetable": solver_result.timetable,
                        "working_days": effective_working_days,
                        "schedule_config": payload.schedule_config,
                        "assignments": payload.assignments,
                    },
                    db=db,
                    current_user=current_user
                )
            except Exception as e:
                print(f"[Auto-Publish Warning]: {e}")

        return TimetableGenerateResponseBody(
            status=solver_result.status,
            timetable=solver_result.timetable,
            conflictingConstraints=solver_result.conflicts,
            message=solver_result.message,
            solve_time_seconds=solver_result.solve_time_seconds,
        )

    # DB-first fallback: use the staged solver pipeline
    return _run_staged_generate(db)


def _run_staged_generate(db: Session, locked_hints: list[dict] | None = None) -> dict:
    """
    Internal helper — runs the 4-stage solver pipeline from DB data,
    persists results into TimetableEntry + GenerationRun, and returns
    a JSON-serialisable dict suitable as a FastAPI response.
    """
    solver = StagedTimetableSolver(db=db, locked_hint_entries=locked_hints)
    result = solver.solve()

    batch_id = str(uuid.uuid4())
    now = datetime.now(timezone.utc)

    # Build config snapshot for the generation history record
    config_dict = {
        "working_days": solver.working_days,
        "periods_per_day": solver.periods_per_day,
        "break_slots": solver.break_slots,
    }

    stage_log = "\n".join(
        f"{sp.stage_name}: {sp.status} ({sp.total_placed} placed, {sp.solve_time_seconds}s)"
        for sp in result.stage_progress
    )

    if result.status not in ("OPTIMAL", "FEASIBLE"):
        logger.warning(
            "Staged solver status was %s (%s). Executing resilient unified CP-SAT fallback...",
            result.status,
            result.message,
        )
        assignments_raw = []
        for a in db.query(TeachingAssignment).all():
            assignments_raw.append({
                "faculty": a.faculty.full_name if a.faculty else "Faculty",
                "faculty_id": a.faculty_id,
                "subject": a.subject.name if a.subject else "Subject",
                "subject_id": a.subject_id,
                "className": a.division.name if a.division else "Class",
                "division_id": a.division_id,
                "type": a.session_type or "Theory",
                "batch": a.batch_name or "-",
                "weeklyHours": a.weekly_count or 1,
            })

        config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
        day_names = (
            config.day_names
            if config and config.day_names
            else ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        )

        time_slots_raw = []
        if config and config.periods_per_day:
            b_slots = config.get_break_slots()
            l_slot = config.get_lunch_slot()
            for p in range(1, config.periods_per_day + 1):
                time_slots_raw.append({
                    "slot_number": p,
                    "is_break": p in b_slots,
                    "is_lunch": p == l_slot,
                })

        unified_res = solve_from_dicts(
            assignments_raw=assignments_raw,
            constraints_raw=[],
            working_days=day_names,
            time_slots_raw=time_slots_raw if time_slots_raw else None,
            time_limit_seconds=30,
        )

        if unified_res.status in ("OPTIMAL", "FEASIBLE") and unified_res.timetable:
            try:
                publish_timetable(
                    payload={
                        "timetable": unified_res.timetable,
                        "working_days": day_names,
                        "assignments": assignments_raw,
                    },
                    db=db,
                    current_user=None,
                )
            except Exception as e:
                logger.warning("Auto-publish unified fallback notice: %s", e)

            return {
                "batch_id": batch_id,
                "status": unified_res.status,
                "total_entries": sum(len(slots) for slots in unified_res.timetable.values()),
                "solve_time_seconds": unified_res.solve_time_seconds,
                "validation_passed": True,
                "message": unified_res.message,
                "timetable": unified_res.timetable,
                "stage_progress": [
                    {"stage": "Stage 1: Fixed Slots", "status": "OPTIMAL", "placed": 0, "time": 0.0},
                    {"stage": "Stage 2: Unified CP-SAT Solver", "status": unified_res.status, "placed": sum(len(slots) for slots in unified_res.timetable.values()), "time": unified_res.solve_time_seconds},
                ],
            }

        db_run = GenerationRun(
            id=batch_id,
            status=result.status,
            solve_time_seconds=result.solve_time_seconds,
            total_entries=0,
            validation_passed=False,
            config_snapshot=config_dict,
            conflicts=result.conflicts,
            suggestions=[],
            solver_log=stage_log[:4000]
        )
        db.add(db_run)
        db.commit()

        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail={
                "status": result.status,
                "message": result.message or "Staged solver failed.",
                "conflicts": result.conflicts,
                "stage_progress": [
                    {"stage": sp.stage_name, "status": sp.status, "placed": sp.total_placed,
                     "time": sp.solve_time_seconds, "conflicts": sp.conflicts}
                    for sp in result.stage_progress
                ]
            }
        )

    # Clear old entries and persist the new timetable
    db.query(TimetableEntry).delete()

    for entry in result.entries:
        db.add(TimetableEntry(
            batch_id=batch_id,
            division_id=entry["division_id"],
            subject_id=entry["subject_id"],
            faculty_id=entry["faculty_id"],
            room_id=entry["room_id"],
            day=entry["day"],
            slot=entry["slot"],
            is_lab_block=entry.get("is_lab_block", False),
            batch_name=entry.get("batch_name"),
            session_type=entry.get("session_type", "lecture"),
            generated_at=now,
        ))

    db_run = GenerationRun(
        id=batch_id,
        status=result.status,
        solve_time_seconds=result.solve_time_seconds,
        total_entries=result.total_entries,
        validation_passed=True,
        config_snapshot=config_dict,
        conflicts=[],
        suggestions=[],
        solver_log=stage_log[:4000]
    )
    db.add(db_run)

    # Notify affected faculty
    affected_faculty_ids = {e["faculty_id"] for e in result.entries}
    for faculty_id in affected_faculty_ids:
        notify(
            db,
            recipient_id=faculty_id,
            title="Timetable updated",
            message="Your timetable has been regenerated. Open Timetable to see your new schedule.",
        )

    db.commit()

    return {
        "batch_id": batch_id,
        "status": result.status,
        "total_entries": result.total_entries,
        "solve_time_seconds": result.solve_time_seconds,
        "validation_passed": True,
        "message": result.message,
        "stage_progress": [
            {"stage": sp.stage_name, "status": sp.status, "placed": sp.total_placed,
             "time": sp.solve_time_seconds}
            for sp in result.stage_progress
        ]
    }


@router.post("/generate-staged")
def generate_staged(
    db: Session = Depends(get_db),
    current_user: User = Depends(require_timetable_manager),
):
    """
    Explicit staged-generation endpoint. Always reads from DB.
    Returns detailed per-stage progress alongside the generated timetable.
    """
    return _run_staged_generate(db)


# ---------------------------------------------------------------------------
# Published Timetable — read/write view endpoints for Flutter / Web
# ---------------------------------------------------------------------------

@router.post("/publish")
def publish_timetable(
    payload: dict = Body(...),
    db: Session = Depends(get_db),
    current_user: User | None = Depends(get_optional_current_user),
):
    """
    Publishes and permanently persists a solved timetable into MySQL/SQLite (TimetableEntry and GenerationRun tables).
    Also stores all imported Divisions, AcademicClasses, Subjects, and TeachingAssignments from Excel.
    Once published:
    1. It shows on the public/faculty timetable views.
    2. It populates each faculty member's homepage Dashboard 'Today's Schedule' automatically.
    3. It populates the SLI module for assessment creation and student roster.
    """
    timetable_data = payload.get("timetable", {})
    if not timetable_data:
        raise HTTPException(status_code=400, detail="No timetable data provided to publish.")

    batch_id = str(uuid.uuid4())
    now = datetime.now(timezone.utc)

    # 1. Config & Days mapping — store faculty's chosen working days
    config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
    if not config:
        config = ScheduleConfig(id="default")
        db.add(config)

    working_days_input = payload.get("working_days")
    if working_days_input and isinstance(working_days_input, list):
        config.working_days = len(working_days_input)
        config.day_names = working_days_input

    schedule_cfg_input = payload.get("schedule_config")
    if schedule_cfg_input and isinstance(schedule_cfg_input, dict):
        for k, v in schedule_cfg_input.items():
            if hasattr(config, k) and v is not None and k != "id":
                setattr(config, k, v)
    db.commit()
    db.refresh(config)

    day_names = (
        config.day_names
        if config and config.day_names
        else ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    )
    day_map = {name.lower(): i for i, name in enumerate(day_names)}
    day_map.update({
        "mon": 0, "monday": 0,
        "tue": 1, "tues": 1, "tuesday": 1,
        "wed": 2, "wednesday": 2,
        "thu": 3, "thur": 3, "thurs": 3, "thursday": 3,
        "fri": 4, "friday": 4,
        "sat": 5, "saturday": 5,
        "sun": 6, "sunday": 6,
    })

    dept = db.query(Department).first()
    if not dept:
        dept = Department(department_id=1, department_name="Computer Science & Engineering", department_code="CSE")
        db.add(dept)
        db.flush()
    dept_id = dept.department_id

    sem = db.query(Semester).filter(Semester.status == "ACTIVE").first()
    if not sem:
        sem = db.query(Semester).first()
    if not sem:
        sem = Semester(
            semester_id=1,
            semester_number=1,
            academic_year="2026-27",
            status="ACTIVE",
        )
        db.add(sem)
        db.flush()

    # Cache existing records
    all_existing_users = db.query(User).all()
    user_cache = {u.full_name.lower().strip(): u for u in all_existing_users if u.full_name}
    div_cache = {d.name.lower().strip(): d for d in db.query(Division).all() if d.name}
    div_code_cache = {d.division_code.lower().strip(): d for d in db.query(Division).all() if d.division_code}
    sub_cache = {s.name.lower().strip(): s for s in db.query(Subject).all() if s.name}
    room_cache = {r.name.lower().strip(): r for r in db.query(Room).all() if r.name}

    # 2. Process and store imported assignments from Excel
    assignments_input = payload.get("assignments", [])
    if isinstance(assignments_input, list):
        for a in assignments_input:
            if not isinstance(a, dict):
                continue
            a_fac = str(a.get("facultyName") or a.get("faculty_name") or "").strip()
            a_sub_name = str(a.get("subjectName") or a.get("subject_name") or "").strip()
            a_sub_code = str(a.get("subjectCode") or a.get("subject_code") or "").strip()
            a_class = str(a.get("className") or a.get("class_name") or "").strip()
            a_type = str(a.get("type", "Theory")).lower()
            a_hours = int(a.get("weeklyHours") or a.get("weekly_hours") or 3)
            a_batch = str(a.get("batch") or "All")
            a_joint = a.get("joint_group_id")

            if not a_class or not a_sub_name:
                continue
            if a.get("manual") or a.get("isManual"):
                continue                      # temporary (hand-added) subjects are never stored

            # Ensure Division
            div = div_cache.get(a_class.lower()) or div_code_cache.get(a_class.lower())
            if not div:
                year = 1
                c_low = a_class.lower()
                if "sy" in c_low or "second" in c_low or "2" in c_low: year = 2
                elif "ty" in c_low or "third" in c_low or "3" in c_low: year = 3
                elif "btech" in c_low or "final" in c_low or "be" in c_low or "4" in c_low: year = 4
                div_code = "A"
                if "-" in a_class:
                    cand = a_class.split("-")[-1].strip().upper()
                    if cand in ("A", "B", "C", "D", "E"):
                        div_code = cand
                div = Division(id=str(uuid.uuid4()), name=a_class, division_code=div_code, year=year)
                db.add(div)
                db.flush()
                div_cache[a_class.lower()] = div
                div_code_cache[div.division_code.lower()] = div

            # Ensure AcademicClass for SLI
            ac = db.query(AcademicClass).filter(AcademicClass.division_id == div.id).first()
            if not ac:
                ac = db.query(AcademicClass).filter(
                    AcademicClass.year_level == div.year,
                    AcademicClass.division == div.division_code,
                ).first()
            if not ac:
                ac = AcademicClass(
                    department_id=dept_id,
                    year_level=div.year,
                    division=div.division_code,
                    division_id=div.id,
                    academic_year="2026-27",
                )
                db.add(ac)
                db.flush()
            elif not ac.division_id:
                ac.division_id = div.id
                db.flush()

            # Ensure Subject
            sub = sub_cache.get(a_sub_name.lower())
            if not sub and a_sub_code:
                sub = db.query(Subject).filter(Subject.code == a_sub_code).first()
            if not sub:
                sub = Subject(
                    id=str(uuid.uuid4()),
                    name=a_sub_name,
                    code=a_sub_code or a_sub_name[:10].upper(),
                    weekly_lectures=a_hours,
                    is_lab=(a_type == "lab"),
                    sli_department_id=dept_id,
                )
                db.add(sub)
                db.flush()
                sub_cache[a_sub_name.lower()] = sub
            elif a_sub_code and sub.code != a_sub_code:
                sub.code = a_sub_code
                db.flush()

            # Match Faculty User
            fac_user = _match_or_create_faculty_user(a_fac, user_cache, all_existing_users, db)

            # Upsert TeachingAssignment
            ta = db.query(TeachingAssignment).filter(
                TeachingAssignment.faculty_id == fac_user.id,
                TeachingAssignment.subject_id == sub.id,
                TeachingAssignment.division_id == div.id,
            ).first()
            if not ta:
                ta = TeachingAssignment(
                    id=str(uuid.uuid4()),
                    faculty_id=fac_user.id,
                    subject_id=sub.id,
                    division_id=div.id,
                    session_type=a_type,
                    weekly_count=a_hours,
                    batch_name=a_batch,
                    joint_group_id=a_joint,
                )
                db.add(ta)
                db.flush()

    # Clear old timetable entries
    db.query(TimetableEntry).delete()

    total_saved = 0
    enrolled_class_subjects: set[tuple[int, str, int]] = set()

    # 3. Store timetable grid entries
    for class_name, slot_dict in timetable_data.items():
        if not isinstance(slot_dict, dict):
            continue
        c_clean = class_name.strip()
        div = div_cache.get(c_clean.lower()) or div_code_cache.get(c_clean.lower())
        if not div:
            year = 1
            c_low = c_clean.lower()
            if "sy" in c_low or "second" in c_low or "2" in c_low: year = 2
            elif "ty" in c_low or "third" in c_low or "3" in c_low: year = 3
            elif "btech" in c_low or "final" in c_low or "be" in c_low or "4" in c_low: year = 4
            div_code = "A"
            if "-" in c_clean:
                cand = c_clean.split("-")[-1].strip().upper()
                if cand in ("A", "B", "C", "D", "E"):
                    div_code = cand
            div = Division(id=str(uuid.uuid4()), name=c_clean, division_code=div_code, year=year)
            db.add(div)
            db.flush()
            div_cache[c_clean.lower()] = div

        for slot_key, cell_data in slot_dict.items():
            if not isinstance(cell_data, list) or not cell_data:
                continue
            subj_name = str(cell_data[0]).strip()
            if not subj_name or subj_name in ("-", "Free", "Break", "BREAK"):
                continue

            fac_name = str(cell_data[1]).strip() if len(cell_data) > 1 else ""
            room_name = str(cell_data[2]).strip() if len(cell_data) > 2 else ""
            batch_name = str(cell_data[3]).strip() if len(cell_data) > 3 else "All"

            parts = slot_key.split("_")
            if len(parts) != 2:
                continue
            raw_day = parts[0].lower().strip()
            raw_slot_num = int(parts[1]) if parts[1].isdigit() else 1
            day_idx = day_map.get(raw_day, 0)
            slot_idx = max(0, raw_slot_num - 1)

            # Split parallel tracks/batches so each gets its own clean canonical subject, room, and faculty
            sub_parts = [p.strip() for p in subj_name.replace(" / ", " | ").split(" | ") if p.strip()]
            fac_parts = [p.strip() for p in fac_name.replace(" / ", " | ").split(" | ") if p.strip()]
            rm_parts = [p.strip() for p in room_name.replace(" / ", " | ").split(" | ") if p.strip()]
            bat_parts = [p.strip() for p in batch_name.replace(" / ", " | ").split(" | ") if p.strip()]

            max_tracks = max(len(sub_parts), len(rm_parts), len(fac_parts), len(bat_parts), 1)
            for trk_idx in range(max_tracks):
                cur_subj = sub_parts[trk_idx] if trk_idx < len(sub_parts) else sub_parts[0]
                cur_fac = fac_parts[trk_idx] if trk_idx < len(fac_parts) else (fac_parts[0] if fac_parts else "")
                cur_rm = rm_parts[trk_idx] if trk_idx < len(rm_parts) else (rm_parts[0] if rm_parts else "")
                cur_bat = bat_parts[trk_idx] if trk_idx < len(bat_parts) else (bat_parts[0] if bat_parts else "All")

                clean_sub_name = cur_subj.strip()
                sub = sub_cache.get(clean_sub_name.lower())
                if not sub:
                    sub = db.query(Subject).filter(
                        (Subject.name.ilike(clean_sub_name)) | (Subject.code.ilike(clean_sub_name))
                    ).first()
                if not sub:
                    sub = Subject(id=str(uuid.uuid4()), name=clean_sub_name, code=clean_sub_name[:10].upper(), sli_department_id=dept_id)
                    db.add(sub)
                    db.flush()
                sub_cache[clean_sub_name.lower()] = sub

                co_teachers = [t.strip() for t in re.split(r"\s+&\s+", cur_fac) if t.strip()] or [cur_fac]
                fac_users = [_match_or_create_faculty_user(t, user_cache, all_existing_users, db) for t in co_teachers]
                fac_user = fac_users[0]

                clean_rm_name = cur_rm.strip()
                room = room_cache.get(clean_rm_name.lower()) if clean_rm_name else None
                if not room:
                    # Distinct room names stay distinct rooms. (Previously an unknown name was mapped onto
                    # the FIRST room of that type, which silently merged rooms and created double-bookings.)
                    is_lab_room = "lab" in clean_sub_name.lower() or "lab" in clean_rm_name.lower()
                    target_room_name = clean_rm_name if clean_rm_name else ("Lab 1" if is_lab_room else "Classroom 1")
                    room = next((r for r in db.query(Room).all() if _room_key(r.name) == _room_key(target_room_name)), None)
                    if not room:
                        # a name the engine invented because the real rooms ran out: keep it for the stored grid,
                        # but INACTIVE, so it never shows up in the room list or feeds the next generation
                        room = Room(
                            id=str(uuid.uuid4()),
                            name=target_room_name,
                            type=RoomType.LAB if is_lab_room else RoomType.LECTURE,
                            capacity=60,
                            is_active=False,
                        )
                        db.add(room)
                        db.flush()
                    room_cache[target_room_name.lower().strip()] = room

                is_lab = "lab" in clean_sub_name.lower() or "practical" in clean_sub_name.lower()

                for fu in fac_users:          # co-taught lab: one stored row per teacher, same room/batch
                    db.add(TimetableEntry(
                        id=str(uuid.uuid4()),
                        batch_id=batch_id,
                        division_id=div.id,
                        subject_id=sub.id,
                        faculty_id=fu.id,
                        room_id=room.id,
                        day=day_idx,
                        slot=slot_idx,
                        is_lab_block=is_lab,
                        batch_name=cur_bat,
                        session_type="lab" if is_lab else "lecture",
                        generated_at=now,
                    ))
                    total_saved += 1

            # Ensure TeachingAssignment exists for faculty
            ta = db.query(TeachingAssignment).filter(
                TeachingAssignment.faculty_id == fac_user.id,
                TeachingAssignment.subject_id == sub.id,
                TeachingAssignment.division_id == div.id,
            ).first()
            if not ta:
                ta = TeachingAssignment(
                    id=str(uuid.uuid4()),
                    faculty_id=fac_user.id,
                    subject_id=sub.id,
                    division_id=div.id,
                    session_type="lab" if is_lab else "theory",
                    weekly_count=1,
                    duration_slots=2 if is_lab else 1,
                    batch_name=batch_name if batch_name != "All" else None,
                )
                db.add(ta)

            # Ensure AcademicClass exists for SLI
            ac = db.query(AcademicClass).filter(AcademicClass.division_id == div.id).first()
            if not ac:
                ac = db.query(AcademicClass).filter(
                    AcademicClass.year_level == div.year,
                    AcademicClass.division == div.division_code,
                ).first()
            if not ac:
                ac = AcademicClass(
                    department_id=dept_id,
                    year_level=div.year,
                    division=div.division_code,
                    division_id=div.id,
                    academic_year="2026-27",
                )
                db.add(ac)
                db.flush()
            elif not ac.division_id:
                ac.division_id = div.id
                db.flush()

            # Ensure student enrollments exist so SLI assessments and roster work
            if ac and sem:
                key = (ac.class_id, sub.id, sem.semester_id)
                if key not in enrolled_class_subjects:
                    enrolled_class_subjects.add(key)
                    existing_student_ids = {
                        row[0]
                        for row in db.query(Enrollment.student_id)
                        .filter(
                            Enrollment.class_id == ac.class_id,
                            Enrollment.subject_id == sub.id,
                            Enrollment.semester_id == sem.semester_id,
                        )
                        .all()
                    }
                    students = (
                        db.query(Student.student_id)
                        .filter(
                            Student.current_year == div.year,
                            Student.division == div.division_code,
                        )
                        .all()
                    )
                    for (stu_id,) in students:
                        if stu_id not in existing_student_ids:
                            enr = Enrollment(
                                student_id=stu_id,
                                class_id=ac.class_id,
                                subject_id=sub.id,
                                semester_id=sem.semester_id,
                            )
                            db.add(enr)
                            existing_student_ids.add(stu_id)

    db_run = GenerationRun(
        id=batch_id,
        status="OPTIMAL",
        solve_time_seconds=1.0,
        total_entries=total_saved,
        validation_passed=True,
        generated_at=now,
        config_snapshot={
            "working_days": len(day_names),
            "day_names": day_names,
            "periods_per_day": config.periods_per_day if config else 8,
            "published_at": now.isoformat(),
            "published_timetable": timetable_data,
        },
        conflicts=[],
        suggestions=[],
        solver_log="Published via UI",
    )
    db.add(db_run)
    db.commit()

    return {
        "status": "published",
        "message": f"Successfully published timetable with {total_saved} scheduled sessions!",
        "batch_id": batch_id,
        "total_entries": total_saved,
    }


@router.get("/published")
def get_published_timetable(
    view_type: str = "class",
    target: str | None = None,
    db: Session = Depends(get_db),
    _: User | None = Depends(get_optional_current_user),
):
    """
    Returns the latest generated timetable in a grid-friendly format.

    Query params:
        view_type: "class" | "faculty" | "room"
        target:    Division name (for class), faculty id (for faculty),
                   room id (for room).  If omitted, returns all.

    Response shape (matches Flutter's TimetableEntryModel parser):
        { "TE-A": { "Monday_1": ["DBMS", "Dr. Smith", "Room 301", "All"], ... }, ... }
    """
    config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
    day_names = (config.day_names if config and config.day_names
                 else ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"])

    # Find the latest batch_id
    latest_run = (
        db.query(GenerationRun)
        .filter(GenerationRun.status.in_(["OPTIMAL", "FEASIBLE"]))
        .order_by(GenerationRun.generated_at.desc())
        .first()
    )
    if not latest_run:
        return {}  # No timetable has been generated yet

    # If the generation run saved the exact published timetable dictionary in config_snapshot,
    # return the exact generated timetable snapshot for class views:
    snapshot_tt = (latest_run.config_snapshot or {}).get("published_timetable")
    if view_type == "class" and snapshot_tt and isinstance(snapshot_tt, dict):
        if target:
            for k, v in snapshot_tt.items():
                if k.lower() == target.lower():
                    return {k: v}
            return {}
        return snapshot_tt

    query = db.query(TimetableEntry).filter(TimetableEntry.batch_id == latest_run.id)

    # Apply target filter
    if view_type == "class" and target:
        div = db.query(Division).filter(
            (Division.name == target) | (Division.division_code == target)
        ).first()
        if div:
            query = query.filter(TimetableEntry.division_id == div.id)
        else:
            return {}
    elif view_type == "faculty" and target:
        query = query.filter(TimetableEntry.faculty_id == target)
    elif view_type == "room" and target:
        query = query.filter(TimetableEntry.room_id == target)

    entries = query.all()

    # Build name caches
    div_cache: dict[str, str] = {}
    sub_cache: dict[str, str] = {}
    fac_cache: dict[str, str] = {}
    room_cache: dict[str, str] = {}

    slot_entries: dict[str, dict[str, list[tuple[str, str, str, str]]]] = defaultdict(lambda: defaultdict(list))

    for e in entries:
        # Lazily populate caches
        if e.division_id not in div_cache:
            d = db.get(Division, e.division_id)
            div_cache[e.division_id] = d.name if d else e.division_id
        if e.subject_id not in sub_cache:
            s = db.get(Subject, e.subject_id)
            sub_cache[e.subject_id] = s.name if s else e.subject_id
        if e.faculty_id not in fac_cache:
            f = db.get(User, e.faculty_id)
            fac_cache[e.faculty_id] = f.full_name if f else e.faculty_id
        if e.room_id not in room_cache:
            r = db.get(Room, e.room_id)
            room_cache[e.room_id] = r.name if r else e.room_id

        day_name = day_names[e.day] if 0 <= e.day < len(day_names) else f"Day_{e.day}"
        slot_key = f"{day_name}_{e.slot + 1}"  # 1-indexed for display

        if view_type == "class":
            group_key = div_cache[e.division_id]
            c1 = sub_cache[e.subject_id]
            c2 = fac_cache[e.faculty_id]
            c3 = room_cache[e.room_id]
            c4 = e.batch_name or "All"
        elif view_type == "faculty":
            group_key = fac_cache[e.faculty_id]
            c1 = sub_cache[e.subject_id]
            c2 = div_cache[e.division_id]
            c3 = room_cache[e.room_id]
            c4 = e.batch_name or "All"
        else:
            group_key = room_cache[e.room_id]
            c1 = sub_cache[e.subject_id]
            c2 = fac_cache[e.faculty_id]
            c3 = div_cache[e.division_id]
            c4 = e.batch_name or "All"

        slot_entries[group_key][slot_key].append((c1, c2, c3, c4))

    grid: dict[str, dict[str, list[str]]] = defaultdict(dict)
    for group_key, slots in slot_entries.items():
        for slot_key, items in slots.items():
            if not items:
                continue
            if view_type == "class":
                # co-taught session (one stored row per teacher): same subject/room/batch -> "A & B"
                merged: dict[tuple, list] = {}
                for it in items:
                    k = (it[0], it[2], it[3])
                    if k in merged:
                        if it[1] not in merged[k][1].split(" & "):
                            merged[k][1] += " & " + it[1]
                    else:
                        merged[k] = list(it)
                items = [tuple(v) for v in merged.values()]
            if len(items) == 1:
                grid[group_key][slot_key] = list(items[0])
            else:
                grid[group_key][slot_key] = [
                    " | ".join(it[0] for it in items),
                    " | ".join(it[1] for it in items),
                    " | ".join(it[2] for it in items if it[2]),
                    " | ".join(it[3] for it in items if it[3] and it[3] != "All"),
                ]

    return dict(grid)


# ---------------------------------------------------------------------------
# Generation History / Logs API
# ---------------------------------------------------------------------------

@router.get("/audit")
def audit_published_timetable(db: Session = Depends(get_db), _: User = Depends(require_timetable_manager)):
    """
    Independent conflict audit of the timetable CURRENTLY STORED in the database.
    Re-derives faculty / room double-booking and break violations from the raw rows, sharing no
    code with the solver. `conflict_free` is true only when zero violations are found.
    """
    from app.services.timetable_audit import audit_entries

    rows = db.query(TimetableEntry).all()
    cfg = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
    breaks = cfg.get_break_slots() if cfg else []
    div = {d.id: d.name for d in db.query(Division).all()}
    sub = {s.id: s.name for s in db.query(Subject).all()}
    fac = {u.id: u.full_name for u in db.query(User).all()}
    room = {r.id: r.name for r in db.query(Room).all()}
    ok, violations = audit_entries(
        [{"division": div.get(r.division_id, r.division_id), "subject": sub.get(r.subject_id, r.subject_id),
          "faculty": fac.get(r.faculty_id, r.faculty_id), "room": room.get(r.room_id, r.room_id),
          "day": r.day, "slot": r.slot, "batch": r.batch_name or ""} for r in rows],
        break_slots=breaks,
    )
    return {"conflict_free": ok, "entries_checked": len(rows), "violations": violations[:200]}


@router.get("/history", response_model=list[GenerationRunOut])
def get_generation_history(db: Session = Depends(get_db), _: User = Depends(require_timetable_manager)):
    """Retrieves all past generation runs."""
    return db.query(GenerationRun).order_by(GenerationRun.generated_at.desc()).all()


# ---------------------------------------------------------------------------
# Seeding / Upload / Deletion APIs
# ---------------------------------------------------------------------------

@router.post("/seed-sample-data")
def seed_sample_data(
    db: Session = Depends(get_db),
    current_user: User = Depends(require_timetable_manager),
):
    unique = uuid.uuid4().hex[:6]

    # Clear config and seed standard one
    db.query(ScheduleConfig).delete()
    config = ScheduleConfig(
        id="default",
        working_days=5,
        day_names=["Tue", "Wed", "Thur", "Fri", "Sat"], # Match Flutter Day Scheme
        periods_per_day=8,
        period_duration_minutes=60,
        start_time="09:00",
        break_slots=[2, 5],
        break_labels={"2": "Short Break", "5": "Lunch Break"},
        college_name=settings.COLLEGE_NAME
    )
    db.add(config)

    division_a = Division(name=f"Sample-A-{unique}", year=2, division_code="A", strength=60)
    division_b = Division(name=f"Sample-B-{unique}", year=2, division_code="B", strength=55)
    db.add_all([division_a, division_b])

    daa = Subject(name=f"DAA ({unique})", code="CS301", weekly_lectures=3)
    os_subject = Subject(name=f"Operating Systems ({unique})", code="CS302", weekly_lectures=3)
    dbms = Subject(
        name=f"DBMS ({unique})", code="CS303",
        weekly_lectures=2, is_lab=True, lab_sessions_per_week=1, lab_block_size=2,
    )
    maths = Subject(name=f"Engineering Maths ({unique})", code="MA301", weekly_lectures=4)
    db.add_all([daa, os_subject, dbms, maths])

    room_301 = Room(name=f"Room 301-{unique}", type="lecture", capacity=70)
    room_302 = Room(name=f"Room 302-{unique}", type="lecture", capacity=70)
    lab_1 = Room(name=f"Lab 1-{unique}", type="lab", capacity=70)
    db.add_all([room_301, room_302, lab_1])

    db.flush()

    for subject in (daa, os_subject, dbms, maths):
        db.add(TeachingAssignment(faculty_id=current_user.id, subject_id=subject.id, division_id=division_a.id))
        db.add(TeachingAssignment(faculty_id=current_user.id, subject_id=subject.id, division_id=division_b.id))

    db.commit()

    return {
        "status": "seeded",
        "divisions_created": 2,
        "subjects_created": 4,
        "rooms_created": 3,
        "assignments_created": 8,
        "message": f"Sample data created (tagged '{unique}') with default 5-day config and breaks.",
    }


@router.post("/clear-all")
def clear_all(
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager),
):
    db.query(TimetableEntry).delete()
    db.query(FacultyUnavailability).delete()
    db.query(TimetableConstraint).delete()
    db.query(GenerationRun).delete()
    db.query(TeachingAssignment).delete()
    db.query(Division).delete()
    db.query(Subject).delete()
    db.query(Room).delete()
    db.query(ScheduleConfig).delete()
    db.commit()
    return {"message": "All setup data, constraints, and timetable entries cleared successfully."}


def _ensure_placeholder_entities(db: Session, course_name: str, course_code: str | None, faculty_id: str | None, room_id: str | None):
    # 1. Subject
    subject = db.query(Subject).filter(Subject.name == course_name).first()
    if not subject:
        subject = Subject(id=str(uuid.uuid4()), name=course_name, code=course_code or "FIXED")
        db.add(subject)
        db.flush()
    
    # 2. Faculty
    if not faculty_id:
        faculty = db.query(User).first()
        if not faculty:
            # Create a default guest placeholder user
            faculty = User(
                id=str(uuid.uuid4()), 
                email="placeholder@enosis.edu", 
                full_name="Staff / Guest", 
                hashed_password="",
                role="faculty"
            )
            db.add(faculty)
            db.flush()
        faculty_id = faculty.id
        
    # 3. Room
    if not room_id:
        room = db.query(Room).filter(Room.name == "TBA Classroom").first()
        if not room:
            room = Room(id=str(uuid.uuid4()), name="TBA Classroom", type="lecture", capacity=100)
            db.add(room)
            db.flush()
        room_id = room.id
        
    return subject.id, faculty_id, room_id


@router.post("/upload-excel")
async def upload_excel(
    file: UploadFile = File(...),
    db: Session = Depends(get_db),
    current_user: User = Depends(require_timetable_manager),
):
    filename = file.filename or ""
    content = await file.read()

    # Clear previous database state
    db.query(TimetableEntry).delete()
    db.query(FacultyUnavailability).delete()
    db.query(TimetableConstraint).delete()
    db.query(TeachingAssignment).delete()
    db.query(InstitutionalCourse).delete()
    db.query(SharedCourse).delete()
    db.query(Division).delete()
    db.query(Subject).delete()
    db.query(Room).delete()
    db.query(ScheduleConfig).delete()
    db.flush()

    # Seed Default config alongside Excel upload
    config = ScheduleConfig(
        id="default",
        working_days=6,
        day_names=["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"],
        periods_per_day=8,
        period_duration_minutes=60,
        lecture_duration_minutes=60,
        lab_duration_minutes=120,
        tutorial_duration_minutes=60,
        start_time="09:00"
    )
    db.add(config)

    created_divisions = []
    created_subjects = []
    created_rooms = []
    created_assignments = []
    created_fixed = []
    created_shared = []

    errors = []

    if filename.lower().endswith(".xlsx"):
        try:
            import openpyxl
        except ImportError:
            raise HTTPException(
                status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
                detail="Excel parser (openpyxl) is not installed in the environment. Please upload CSV or install openpyxl."
            )
        try:
            wb = openpyxl.load_workbook(io.BytesIO(content), data_only=True)
        except Exception as e:
            raise HTTPException(status_code=400, detail=f"Failed to parse Excel file: {str(e)}")

        # 1. Parse Divisions
        if "Divisions" in wb.sheetnames:
            ws = wb["Divisions"]
            headers = [cell.value for cell in next(ws.iter_rows(min_row=1, max_row=1)) if cell.value]
            for row_idx, row in enumerate(ws.iter_rows(min_row=2, values_only=True), start=2):
                if not row or not any(row):
                    continue
                row_dict = dict(zip(headers, row))
                try:
                    div = Division(
                        id=str(uuid.uuid4()),
                        name=str(row_dict.get("name", "")).strip(),
                        year=int(row_dict.get("year", 1)),
                        division_code=str(row_dict.get("division_code", "A")).strip(),
                        strength=int(row_dict.get("strength", 60)),
                    )
                    db.add(div)
                    created_divisions.append(div)
                except Exception as e:
                    errors.append(f"Divisions Sheet Row {row_idx}: {str(e)}")

        # 2. Parse Subjects
        if "Subjects" in wb.sheetnames:
            ws = wb["Subjects"]
            headers = [cell.value for cell in next(ws.iter_rows(min_row=1, max_row=1)) if cell.value]
            for row_idx, row in enumerate(ws.iter_rows(min_row=2, values_only=True), start=2):
                if not row or not any(row):
                    continue
                row_dict = dict(zip(headers, row))
                try:
                    sub = Subject(
                        id=str(uuid.uuid4()),
                        name=str(row_dict.get("name", "")).strip(),
                        code=str(row_dict.get("code", "")).strip(),
                        weekly_lectures=int(row_dict.get("weekly_lectures", 3)),
                        is_lab=bool(row_dict.get("is_lab", False)),
                        lab_sessions_per_week=int(row_dict.get("lab_sessions_per_week", 0)),
                        lab_block_size=int(row_dict.get("lab_block_size", 2)),
                    )
                    db.add(sub)
                    created_subjects.append(sub)
                except Exception as e:
                    errors.append(f"Subjects Sheet Row {row_idx}: {str(e)}")

        # 3. Parse Rooms
        if "Rooms" in wb.sheetnames:
            ws = wb["Rooms"]
            headers = [cell.value for cell in next(ws.iter_rows(min_row=1, max_row=1)) if cell.value]
            for row_idx, row in enumerate(ws.iter_rows(min_row=2, values_only=True), start=2):
                if not row or not any(row):
                    continue
                row_dict = dict(zip(headers, row))
                try:
                    r_name = str(row_dict.get("name", "")).strip()
                    if not r_name:
                        continue
                    r_type = str(row_dict.get("type", "lecture")).strip().lower()
                    r_cap = int(row_dict.get("capacity", 60))
                    existing_room = db.query(Room).filter(Room.name.ilike(r_name)).first()
                    if existing_room:
                        existing_room.type = r_type
                        existing_room.capacity = r_cap
                        created_rooms.append(existing_room)
                    else:
                        room = Room(
                            id=str(uuid.uuid4()),
                            name=r_name,
                            type=r_type,
                            capacity=r_cap,
                        )
                        db.add(room)
                        created_rooms.append(room)
                except Exception as e:
                    errors.append(f"Rooms Sheet Row {row_idx}: {str(e)}")

        # Flush to generate IDs
        db.flush()

        # Maps for quick lookups
        div_by_name = {d.name.upper(): d.id for d in created_divisions}
        sub_by_code = {s.code.upper(): s.id for s in created_subjects}
        room_by_name = {r.name.upper(): r.id for r in created_rooms}
        faculty_by_email = {u.email.lower(): u.id for u in db.query(User).all()}

        # 4. Parse Assignments
        if "Assignments" in wb.sheetnames:
            ws = wb["Assignments"]
            headers = [cell.value for cell in next(ws.iter_rows(min_row=1, max_row=1)) if cell.value]
            for row_idx, row in enumerate(ws.iter_rows(min_row=2, values_only=True), start=2):
                if not row or not any(row):
                    continue
                row_dict = dict(zip(headers, row))
                try:
                    fac_email = str(row_dict.get("faculty_email", "")).strip().lower()
                    sub_code = str(row_dict.get("subject_code", "")).strip().upper()
                    div_name = str(row_dict.get("division_name", "")).strip().upper()

                    fac_id = faculty_by_email.get(fac_email)
                    sub_id = sub_by_code.get(sub_code)
                    div_id = div_by_name.get(div_name)

                    if not fac_id:
                        errors.append(f"Assignments Row {row_idx}: Faculty email '{fac_email}' not found.")
                        continue
                    if not sub_id:
                        errors.append(f"Assignments Row {row_idx}: Subject code '{sub_code}' not found.")
                        continue
                    if not div_id:
                        errors.append(f"Assignments Row {row_idx}: Division name '{div_name}' not found.")
                        continue

                    assignment = TeachingAssignment(
                        id=str(uuid.uuid4()),
                        faculty_id=fac_id,
                        subject_id=sub_id,
                        division_id=div_id,
                    )
                    db.add(assignment)
                    created_assignments.append(assignment)
                except Exception as e:
                    errors.append(f"Assignments Row {row_idx}: {str(e)}")

        # 5. Parse Fixed Courses
        if "FixedCourses" in wb.sheetnames:
            ws = wb["FixedCourses"]
            headers = [cell.value for cell in next(ws.iter_rows(min_row=1, max_row=1)) if cell.value]
            for row_idx, row in enumerate(ws.iter_rows(min_row=2, values_only=True), start=2):
                if not row or not any(row):
                    continue
                row_dict = dict(zip(headers, row))
                try:
                    divisions_str = str(row_dict.get("divisions", ""))
                    div_list = [d.strip() for d in divisions_str.split(",") if d.strip()]

                    fac_email = str(row_dict.get("faculty_email", "")).strip().lower() if row_dict.get("faculty_email") else None
                    rm_name = str(row_dict.get("room_name", "")).strip().upper() if row_dict.get("room_name") else None

                    fac_id = faculty_by_email.get(fac_email) if fac_email else None
                    rm_id = room_by_name.get(rm_name) if rm_name else None

                    if fac_email and not fac_id:
                        errors.append(f"FixedCourses Row {row_idx}: Faculty email '{fac_email}' not found.")
                        continue
                    if rm_name and not rm_id:
                        errors.append(f"FixedCourses Row {row_idx}: Room '{rm_name}' not found.")
                        continue

                    course = InstitutionalCourse(
                        id=str(uuid.uuid4()),
                        course_name=str(row_dict.get("course_name", "")).strip(),
                        course_code=str(row_dict.get("course_code", "")) or None,
                        year=int(row_dict.get("year", 1)),
                        divisions=div_list,
                        day=int(row_dict.get("day", 0)),
                        start_slot=int(row_dict.get("start_slot", 0)),
                        duration_slots=int(row_dict.get("duration_slots", 1)),
                        faculty_id=fac_id,
                        room_id=rm_id
                    )
                    
                    # Ensure placeholder entities if they are Null so timetable foreign keys pass
                    resolved_sub, resolved_fac, resolved_room = _ensure_placeholder_entities(
                        db, course.course_name, course.course_code, course.faculty_id, course.room_id
                    )
                    course.faculty_id = resolved_fac
                    course.room_id = resolved_room

                    db.add(course)
                    created_fixed.append(course)
                except Exception as e:
                    errors.append(f"FixedCourses Row {row_idx}: {str(e)}")

        # 6. Parse Shared Courses
        if "SharedCourses" in wb.sheetnames:
            ws = wb["SharedCourses"]
            headers = [cell.value for cell in next(ws.iter_rows(min_row=1, max_row=1)) if cell.value]
            for row_idx, row in enumerate(ws.iter_rows(min_row=2, values_only=True), start=2):
                if not row or not any(row):
                    continue
                row_dict = dict(zip(headers, row))
                try:
                    divisions_str = str(row_dict.get("divisions", ""))
                    div_list = [d.strip() for d in divisions_str.split(",") if d.strip()]

                    fac_email = str(row_dict.get("faculty_email", "")).strip().lower()
                    rm_name = str(row_dict.get("room_name", "")).strip().upper() if row_dict.get("room_name") else None

                    fac_id = faculty_by_email.get(fac_email)
                    rm_id = room_by_name.get(rm_name) if rm_name else None

                    if not fac_id:
                        errors.append(f"SharedCourses Row {row_idx}: Faculty email '{fac_email}' not found.")
                        continue
                    if rm_name and not rm_id:
                        errors.append(f"SharedCourses Row {row_idx}: Room '{rm_name}' not found.")
                        continue

                    course = SharedCourse(
                        id=str(uuid.uuid4()),
                        course_name=str(row_dict.get("course_name", "")).strip(),
                        course_code=str(row_dict.get("course_code", "")) or None,
                        year=int(row_dict.get("year", 1)),
                        divisions=div_list,
                        faculty_id=fac_id,
                        room_id=rm_id,
                        duration_slots=int(row_dict.get("duration_slots", 1)),
                        weekly_sessions=int(row_dict.get("weekly_sessions", 1)),
                        session_type=str(row_dict.get("session_type", "lecture")).strip().lower()
                    )
                    
                    # Ensure placeholder subject exists so we can map it
                    resolved_sub, _, _ = _ensure_placeholder_entities(
                        db, course.course_name, course.course_code, course.faculty_id, course.room_id
                    )

                    db.add(course)
                    created_shared.append(course)
                except Exception as e:
                    errors.append(f"SharedCourses Row {row_idx}: {str(e)}")

        if errors:
            db.rollback()
            raise HTTPException(status_code=400, detail={"message": "Validation errors found in Excel sheets.", "errors": errors})

    elif filename.lower().endswith(".csv"):
        # Legacy CSV parser for backwards compatibility
        text = content.decode("utf-8")
        reader = csv.DictReader(io.StringIO(text))
        for row_dict in reader:
            if "name" in row_dict:
                sub = Subject(
                    id=str(uuid.uuid4()),
                    name=row_dict["name"].strip(),
                    code=row_dict.get("code", "").strip(),
                    weekly_lectures=int(row_dict.get("weekly_lectures", 3)),
                    is_lab=row_dict.get("is_lab", "").lower() in ("true", "1", "yes"),
                    lab_sessions_per_week=int(row_dict.get("lab_sessions_per_week", 0)),
                    lab_block_size=int(row_dict.get("lab_block_size", 1)),
                )
                db.add(sub)
                created_subjects.append(sub)
    else:
        raise HTTPException(status_code=400, detail="Only .xlsx and .csv files are supported.")

    db.commit()

    return {
        "message": "Excel configuration uploaded and parsed successfully.",
        "divisions_created": len(created_divisions),
        "subjects_created": len(created_subjects),
        "rooms_created": len(created_rooms),
        "assignments_created": len(created_assignments),
        "fixed_courses_created": len(created_fixed),
        "shared_courses_created": len(created_shared)
    }


# ---------------------------------------------------------------------------
# Read-only viewing — this is what Android actually calls.
# ---------------------------------------------------------------------------

def _to_entry_out(entry: TimetableEntry) -> TimetableEntryOut:
    return TimetableEntryOut(
        id=entry.id,
        batch_id=entry.batch_id,
        day=entry.day,
        slot=entry.slot,
        is_lab_block=entry.is_lab_block,
        division_name=entry.division.name,
        division_year=entry.division.year,
        division_code=entry.division.division_code,
        subject_name=entry.subject.name,
        faculty_name=entry.faculty.full_name,
        room_name=entry.room.name,
        generated_at=entry.generated_at,
    )


@router.get("/me", response_model=list[TimetableEntryOut])
def my_timetable(db: Session = Depends(get_db), current_user: User = Depends(get_current_user)):
    entries = db.query(TimetableEntry).filter(TimetableEntry.faculty_id == current_user.id).all()
    return [_to_entry_out(e) for e in entries]


@router.get("/division/{division_id}", response_model=list[TimetableEntryOut])
def division_timetable(division_id: str, db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    if division_id == "all":
        entries = db.query(TimetableEntry).all()
        return [_to_entry_out(e) for e in entries]

    division = db.query(Division).filter(Division.id == division_id).first()
    if division is None:
        raise HTTPException(status_code=404, detail="Division not found")

    entries = db.query(TimetableEntry).filter(TimetableEntry.division_id == division_id).all()
    return [_to_entry_out(e) for e in entries]


@router.get("/year/{year}", response_model=list[TimetableEntryOut])
def year_timetable(year: int, db: Session = Depends(get_db), _: User = Depends(get_current_user)):
    division_ids = [d.id for d in db.query(Division).filter(Division.year == year).all()]
    if not division_ids:
        return []

    entries = db.query(TimetableEntry).filter(TimetableEntry.division_id.in_(division_ids)).all()
    return [_to_entry_out(e) for e in entries]


# ---------------------------------------------------------------------------
# PDF and Excel Timetable Export Endpoints
# ---------------------------------------------------------------------------

def _resolve_export_grid_data(payload: dict[str, Any], db: Session):
    config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
    days = payload.get("days")
    if not days or len(days) == 0:
        if config and config.day_names:
            days = config.day_names
        elif config and config.working_days:
            all_days = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
            days = all_days[:config.working_days]
        else:
            days = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

    _wk = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    days = sorted(days, key=lambda d: _wk.index(str(d).strip().lower()) if str(d).strip().lower() in _wk else 99)

    time_slots = payload.get("time_slots")
    if not time_slots or len(time_slots) == 0:
        periods = config.periods_per_day if config and config.periods_per_day else 8
        time_slots = []
        start_hour = 9
        for p in range(1, periods + 1):
            s_h = start_hour + (p - 1)
            e_h = s_h + 1
            s_ampm = "AM" if s_h < 12 else "PM"
            e_ampm = "AM" if e_h < 12 else "PM"
            s12 = s_h if s_h <= 12 else (s_h - 12)
            e12 = e_h if e_h <= 12 else (e_h - 12)
            time_slots.append({
                "slot_number": p,
                "lecture_number": p,
                "start_time": f"{s12:02d}:00 {s_ampm}",
                "end_time": f"{e12:02d}:00 {e_ampm}",
                "is_break": False,
                "label": f"Slot {p}"
            })

    multi_grid_data = payload.get("multi_grid_data") or payload.get("timetables")
    grid_data = payload.get("grid_data") or {}
    all_classes_requested = payload.get("all_classes", False) or payload.get("view_title") == "All Classes"

    if (not multi_grid_data or len(multi_grid_data) == 0) and all_classes_requested:
        # Build multi_grid_data for all classes from DB
        multi_grid_data = {}
        day_names_map = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
        latest_run = db.query(GenerationRun).order_by(GenerationRun.generated_at.desc()).first()
        batch_id = latest_run.id if latest_run else None

        all_divs = db.query(Division).all()
        for div in all_divs:
            q = db.query(TimetableEntry).filter(TimetableEntry.division_id == div.id)
            if batch_id:
                q = q.filter(TimetableEntry.batch_id == batch_id)
            div_entries = q.all()
            if div_entries:
                c_grid = {}
                for e in div_entries:
                    d_name = day_names_map[e.day] if 0 <= e.day < len(day_names_map) else "Monday"
                    s_name = e.subject.name if e.subject else "Course"
                    f_name = e.faculty.full_name if e.faculty else ""
                    r_name = e.room.name if e.room else ""
                    k = f"{d_name}_{e.slot}"
                    c_grid[k] = [s_name, f_name, r_name]
                multi_grid_data[div.name or div.division_code] = c_grid

    if (not grid_data or len(grid_data) == 0) and (not multi_grid_data or len(multi_grid_data) == 0):
        target = (payload.get("target") or "").strip()
        view_type = payload.get("view_type", "class")

        query = db.query(TimetableEntry)
        if target and target.lower() not in ("all", ""):
            if view_type in ("class", "division"):
                divs = db.query(Division).filter((Division.division_code == target) | (Division.name == target)).all()
                if divs:
                    query = query.filter(TimetableEntry.division_id.in_([d.id for d in divs]))
            elif view_type == "faculty":
                users = db.query(User).filter(User.full_name.ilike(f"%{target}%")).all()
                if users:
                    query = query.filter(TimetableEntry.faculty_id.in_([u.id for u in users]))
            elif view_type == "room":
                rooms = db.query(Room).filter(Room.name.ilike(f"%{target}%")).all()
                if rooms:
                    query = query.filter(TimetableEntry.room_id.in_([r.id for r in rooms]))

        latest_run = db.query(GenerationRun).order_by(GenerationRun.generated_at.desc()).first()
        if latest_run:
            query = query.filter(TimetableEntry.batch_id == latest_run.id)

        entries = query.all()
        day_names_map = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
        for e in entries:
            d_name = day_names_map[e.day] if 0 <= e.day < len(day_names_map) else "Monday"
            subj_name = e.subject.name if e.subject else "Course"
            fac_name = e.faculty.full_name if e.faculty else ""
            room_name = e.room.name if e.room else ""
            key = f"{d_name}_{e.slot}"
            grid_data[key] = [subj_name, fac_name, room_name]

    return days, time_slots, grid_data, multi_grid_data


@router.post("/export/excel")
def export_excel_timetable(payload: dict[str, Any], db: Session = Depends(get_db)):
    """Exports specified timetable grid or all classes to Excel binary file."""
    config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
    college = config.college_name if config else settings.COLLEGE_NAME
    dept = config.department_name if config else "Computer Science & Engineering"
    year = config.academic_year if config else "2026-2027"
    sem = config.semester if config else "Odd"

    view_title = payload.get("view_title", "Department Timetable")
    days, time_slots, grid_data, multi_grid_data = _resolve_export_grid_data(payload, db)

    try:
        excel_bytes = generate_timetable_excel(
            college_name=college,
            department_name=dept,
            academic_year=year,
            semester=sem,
            view_title=view_title,
            days=days,
            time_slots=time_slots,
            grid_data=grid_data,
            multi_grid_data=multi_grid_data
        )
    except Exception as err:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail=f"Failed to generate Excel timetable: {err}"
        )

    return Response(
        content=excel_bytes,
        media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        headers={"Content-Disposition": f"attachment; filename=Timetable_{view_title.replace(' ', '_')}.xlsx"}
    )


@router.post("/move")
def smart_move_endpoint(payload: dict[str, Any] = Body(...)):
    """
    Drag-and-drop on a finished timetable. Moves the whole block (a 2-period lab stays together), moves combined /
    parallel lectures with their classes, swaps the displaced lecture into the freed period and relocates any other
    lecture that would double-book a teacher or room. Locked slots are never moved. On failure nothing is changed.

    payload: timetable{class:{Day_n:[subject,faculty,room,batch]}}, class_name, source_key, target_key,
             working_days, time_slots, locks[{classNames,days,slotNumbers,subjectNames}], rooms[{name,type}]
    """
    from app.services.timetable_move import smart_move
    return smart_move(
        payload.get("timetable") or {}, str(payload.get("class_name") or ""), str(payload.get("source_key") or ""),
        str(payload.get("target_key") or ""), list(payload.get("working_days") or []),
        list(payload.get("time_slots") or []), list(payload.get("locks") or []), list(payload.get("rooms") or []))


@router.post("/import/pdf")
async def import_timetable_pdf(file: UploadFile = File(...), context: str = Form("{}"),
                               _: User = Depends(require_timetable_manager)):
    """
    Upload a finished timetable as a PDF (ENOSIS PDF or the department table layout) so that it can be shown on the
    generated-timetable screen and edited like a generated one. Nothing is saved here.

    form fields: file (PDF), context = JSON {working_days, time_slots, assignments[{subjectName, facultyName, className,
    type, jointGroupId}], rooms[{name}], classes[]}.
    Returns {ok, format, timetable, class_teachers, warnings, unmatched{subjects,faculty,rooms,classes}, clashes[],
    classes[], missing_classes[]}.
    """
    import json as _json
    from app.services.timetable_pdf_import import import_pdf
    data = await file.read()
    if not data[:5] == b"%PDF-":
        return {"ok": False, "error": "Please upload a PDF file.", "timetable": {}}
    if len(data) > 25 * 1024 * 1024:
        return {"ok": False, "error": "The PDF is larger than 25 MB.", "timetable": {}}
    try:
        ctx = _json.loads(context or "{}")
    except ValueError:
        ctx = {}
    try:
        return import_pdf(
            data, days=list(ctx.get("working_days") or []), time_slots=list(ctx.get("time_slots") or []),
            assignments=list(ctx.get("assignments") or []), rooms=list(ctx.get("rooms") or []),
            classes=list(ctx.get("classes") or []))
    except Exception as e:                                   # a damaged / unusual PDF must never crash the server
        logging.getLogger(__name__).exception("timetable pdf import failed")
        return {"ok": False, "error": f"The PDF could not be read ({type(e).__name__}).", "timetable": {}}


@router.post("/fill-empty")
def fill_empty_endpoint(payload: dict[str, Any] = Body(...)):
    """
    Post-generation: fill the empty periods of one class with the chosen subjects, alternately, without clashes.
    payload: timetable, class_name, subjects[{subject, faculty, lectures, room?}], working_days, time_slots, locks, rooms
    """
    from app.services.timetable_fill import fill_empty_slots
    return fill_empty_slots(
        payload.get("timetable") or {}, str(payload.get("class_name") or ""), list(payload.get("subjects") or []),
        list(payload.get("working_days") or []), list(payload.get("time_slots") or []),
        list(payload.get("locks") or []), list(payload.get("rooms") or []))


def _division_by_name(db: Session, name: str) -> Division:
    name = (name or "").strip()
    div = db.query(Division).filter(func.lower(Division.name) == name.lower()).first()
    if div:
        return div
    c_low = name.lower()
    year = 1
    if "sy" in c_low or "second" in c_low or "2" in c_low: year = 2
    elif "ty" in c_low or "third" in c_low or "3" in c_low: year = 3
    elif "btech" in c_low or "final" in c_low or "be" in c_low or "4" in c_low: year = 4
    code = "A"
    if "-" in name:
        cand = name.split("-")[-1].strip().upper()
        if cand in ("A", "B", "C", "D", "E"):
            code = cand
    div = Division(id=str(uuid.uuid4()), name=name, division_code=code, year=year)
    db.add(div)
    db.flush()
    return div


def _subject_by_name(db: Session, name: str, code: str, hours: int, is_lab: bool) -> Subject:
    sub = db.query(Subject).filter(func.lower(Subject.name) == name.strip().lower()).first()
    if sub:
        if code and sub.code != code and not db.query(Subject).filter(Subject.code == code, Subject.id != sub.id).first():
            sub.code = code
        return sub
    dept = db.query(Department).first()
    if not dept:
        dept = Department(department_id=1, department_name="Computer Science & Engineering", department_code="CSE")
        db.add(dept)
        db.flush()
    code = code or name[:10].upper()
    if db.query(Subject).filter(Subject.code == code).first():
        code = f"{code[:8]}{uuid.uuid4().hex[:2]}".upper()
    sub = Subject(id=str(uuid.uuid4()), name=name.strip(), code=code, weekly_lectures=hours, is_lab=is_lab,
                  sli_department_id=dept.department_id)
    db.add(sub)
    db.flush()
    return sub


def _find_assignments(db: Session, o: dict) -> list:
    """Stored workload rows that match a row of the workbench exactly (faculty, subject, division, type, batch)."""
    q = (db.query(TeachingAssignment).join(Subject, TeachingAssignment.subject_id == Subject.id)
         .join(User, TeachingAssignment.faculty_id == User.id).join(Division, TeachingAssignment.division_id == Division.id))
    q = q.filter(func.lower(Subject.name) == str(o.get("subjectName") or "").strip().lower(),
                 func.lower(Division.name) == str(o.get("className") or "").strip().lower())
    out = []
    want_fac = str(o.get("facultyName") or "").strip().lower()
    want_type = str(o.get("type") or "Theory").strip().lower()
    want_batch = str(o.get("batch") or "").strip().lower()
    for ta in q.all():
        if want_fac and (ta.faculty.full_name or "").strip().lower() != want_fac:
            continue
        if (ta.session_type or "theory").lower() != want_type:
            continue
        if want_batch and want_batch not in ("-", "all") and (ta.batch_name or "").strip().lower() != want_batch:
            continue
        out.append(ta)
    return out


@router.post("/workload/save")
def save_workload_row(payload: dict = Body(...), db: Session = Depends(get_db),
                      _: User = Depends(require_timetable_manager)):
    """
    Create a workload row, or edit exactly one existing row (`original`), by NAMES (faculty, subject, class).
    Only that row changes: other rows that share the subject / teacher / class are untouched.
    payload: assignment{facultyName, subjectName, subjectCode, className, type, batch, weeklyHours, jointGroupId, blockSize,
             parallelBatches}, original{...same keys...}?
    """
    a = payload.get("assignment") or {}
    name = str(a.get("subjectName") or "").strip()
    cls = str(a.get("className") or "").strip()
    if not name or not cls:
        raise HTTPException(status_code=400, detail="Subject name and class are required.")
    typ = "lab" if str(a.get("type") or "Theory").lower() == "lab" else "theory"
    hours = max(1, int(a.get("weeklyHours") or 1))
    batch = str(a.get("batch") or ("Batch 1" if typ == "lab" else "-")).strip() or "-"
    block = int(a.get("blockSize") or 1)
    if typ == "theory" and block > 1 and batch in ("-", "All", ""):
        batch = f"Block {block}"
    joint = str(a.get("jointGroupId") or a.get("joint_group_id") or "").strip()
    if typ == "lab" and a.get("parallelBatches"):
        joint = "PARALLEL_BATCHES"
    all_users = db.query(User).all()
    user_cache = {u.full_name.lower().strip(): u for u in all_users if u.full_name}
    fac = _match_or_create_faculty_user(str(a.get("facultyName") or ""), user_cache, all_users, db)
    sub = _subject_by_name(db, name, str(a.get("subjectCode") or ""), hours, typ == "lab")
    div = _division_by_name(db, cls)
    original = payload.get("original")
    ta = None
    if isinstance(original, dict) and original:
        found = _find_assignments(db, original)
        ta = found[0] if found else None
    if ta is None:
        dup = _find_assignments(db, {**a, "type": typ, "batch": batch})
        ta = dup[0] if dup else None
    created = ta is None
    if created:
        ta = TeachingAssignment(id=str(uuid.uuid4()))
        db.add(ta)
    ta.faculty_id, ta.subject_id, ta.division_id = fac.id, sub.id, div.id
    ta.session_type, ta.weekly_count, ta.duration_slots, ta.batch_name = typ, hours, 1, batch
    ta.joint_group_id = joint or None
    db.commit()
    return {"status": "created" if created else "updated", "id": ta.id}


@router.post("/workload/delete")
def delete_workload_row(payload: dict = Body(...), db: Session = Depends(get_db),
                        _: User = Depends(require_timetable_manager)):
    """Delete exactly the stored rows that match one workbench row. Subjects, teachers and classes stay."""
    rows = _find_assignments(db, payload)
    for ta in rows:
        db.delete(ta)
    db.commit()
    return {"status": "deleted", "count": len(rows)}


@router.post("/export/pdf")
def export_pdf_timetable(payload: dict[str, Any], db: Session = Depends(get_db)):
    """
    Printable PDF: ONE landscape A4 page per class (or faculty / room), subject-coloured blocks,
    merged lab blocks, stacked parallel/combined cells, and a user-editable heading, class
    teachers and signature block. Everything printed comes from `payload` (the faculty edits it in
    the preview dialog); ScheduleConfig / settings only provide the defaults.

    payload: view_title, view_type, target, all_classes, days, time_slots, grid_data,
             multi_grid_data, header{institute, institute_sub, department, academic_year, semester, title},
             class_teachers{class: name}, signatures[{label, name}], classes[list to include]
    """
    from collections import OrderedDict
    from app.services.timetable_pdf import render_pdf

    config = db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()
    hdr_in = payload.get("header") or {}
    dept = hdr_in.get("department") or (config.department_name if config and config.department_name else "")
    year = hdr_in.get("academic_year") or (config.academic_year if config and config.academic_year else "")
    sem = hdr_in.get("semester") or (config.semester if config and config.semester else "")
    header = {
        "institute": hdr_in.get("institute") or (config.college_name if config and config.college_name else settings.COLLEGE_NAME),
        "institute_sub": hdr_in.get("institute_sub", ""),
        "department": hdr_in.get("department_line") or (f"Department of {dept}" if dept else ""),
        "title": hdr_in.get("title") or " ".join(x for x in (
            "Time Table", f"A.Y. {year}" if year else "", f"({sem})" if sem else "") if x),
    }

    view_title = payload.get("view_title", "Department Timetable")
    view_type = payload.get("view_type") or "class"
    days, time_slots, grid_data, multi_grid_data = _resolve_export_grid_data(payload, db)

    views: "OrderedDict[str, dict]" = OrderedDict()
    wanted = payload.get("classes")
    if multi_grid_data:
        for name in sorted(multi_grid_data, key=lambda n: str(n).lower()):
            if not wanted or name in wanted:
                views[name] = multi_grid_data[name]
    elif grid_data:
        views[payload.get("target") or view_title] = grid_data

    try:
        pdf_bytes = render_pdf(
            views=views, days=days, time_slots=time_slots, header=header,
            class_teachers=payload.get("class_teachers") or {},
            signatures=payload.get("signatures") if payload.get("signatures") is not None else [{"label": "Head of Department", "name": ""}],
            view_type=view_type if view_type in ("class", "faculty", "room") else "class",
            all_grids_for_combined=multi_grid_data or None,
        )
    except Exception as err:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail=f"Failed to generate PDF timetable: {err}"
        )

    safe = re.sub(r"[^A-Za-z0-9_-]+", "_", view_title).strip("_") or "Timetable"
    return Response(
        content=pdf_bytes,
        media_type="application/pdf",
        headers={"Content-Disposition": f"attachment; filename=Timetable_{safe}.pdf"}
    )


@router.post("/ai-advisor")
def timetable_ai_advisor(
    payload: dict[str, Any],
    db: Session = Depends(get_db),
    _: User = Depends(require_timetable_manager)
):
    """
    Groq AI Timetable Schedule Advisor.
    Audits the current course assignments, division loads, and locked slots,
    and returns tailored optimization recommendations to eliminate empty slots
    and properly structure Open Electives (OE) and Departmental (MDM) courses.
    """
    assignments = payload.get("assignments", [])
    locked_slots = payload.get("locked_slots", [])
    divisions = payload.get("divisions", [])
    working_days = payload.get("working_days") or ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday"]
    periods_per_day = int(payload.get("periods_per_day") or 8)

    # 1. Algorithmic Analytics
    div_stats: dict[str, dict[str, Any]] = {}
    oe_subjects: list[str] = []
    mdm_subjects: list[str] = []

    for a in assignments:
        cls = a.get("className") or a.get("class_name") or ""
        sub = a.get("subjectName") or a.get("subject_name") or ""
        hrs = int(a.get("weeklyHours") or a.get("weekly_hours") or 3)
        stype = (a.get("type") or "Theory").lower()

        if "open elective" in sub.lower() or " oe" in sub.lower() or "institute" in sub.lower():
            if sub not in oe_subjects: oe_subjects.append(sub)
        elif "mdm" in sub.lower() or "minor" in sub.lower() or "elective" in sub.lower():
            if sub not in mdm_subjects: mdm_subjects.append(sub)

        if cls:
            if cls not in div_stats:
                div_stats[cls] = {"theory_hours": 0, "lab_hours": 0, "subjects": []}
            if stype == "lab":
                div_stats[cls]["lab_hours"] += hrs
            else:
                div_stats[cls]["theory_hours"] += hrs
            if sub not in div_stats[cls]["subjects"]:
                div_stats[cls]["subjects"].append(sub)

    total_capacity_per_div = len(working_days) * periods_per_day

    heuristic_suggestions = []
    if oe_subjects:
        heuristic_suggestions.append(f"🔒 **Institute Open Electives ({', '.join(oe_subjects[:2])})**: Recommended to lock to Friday Periods 3 & 4 so all departments share the same synchronized slot.")
    if mdm_subjects:
        heuristic_suggestions.append(f"🔒 **Departmental MDM Electives ({', '.join(mdm_subjects[:2])})**: Lock to Thursday Periods 5 & 6 across Year 3/4 divisions.")

    for cls, stat in div_stats.items():
        tot_hrs = stat["theory_hours"] + stat["lab_hours"]
        if tot_hrs < (total_capacity_per_div * 0.5):
            heuristic_suggestions.append(f"⚠️ **{cls}**: Total scheduled workload ({tot_hrs} hrs) is under-allocated for a {len(working_days)}-day week. Add remaining tutorials/self-study blocks.")
        elif tot_hrs > total_capacity_per_div:
            heuristic_suggestions.append(f"🚨 **{cls}**: Total workload ({tot_hrs} hrs) exceeds available periods ({total_capacity_per_div} hrs). Review weekly hours.")

    if not heuristic_suggestions:
        heuristic_suggestions.append("✅ Schedule workload is well-balanced across all divisions with zero detected over-allocations.")

    # 2. Groq LLM Generation
    ai_analysis = None
    if settings.GROQ_API_KEY:
        try:
            from groq import Groq
            client = Groq(api_key=settings.GROQ_API_KEY, timeout=15)
            prompt = f"""You are the ENOSIS Academic Timetable AI Advisor.
Audit the following timetable structure:
- Working Days: {working_days} ({periods_per_day} periods/day)
- Divisions & Workloads: {div_stats}
- Currently Locked Slots: {len(locked_slots)}
- Open Electives (OE): {oe_subjects}
- Departmental Electives (MDM): {mdm_subjects}

Provide 3 to 4 concise, high-value bullet points with recommendations for the coordinator:
1. Ideal slots to lock Open Electives (OE) and MDM courses.
2. How to prevent excessive free/empty periods on any day.
3. Lab batch synchronization advice.
Keep advice practical, professional, and under 150 words. Plain text with markdown bullets."""

            resp = client.chat.completions.create(
                model=settings.GROQ_MODEL or "openai/gpt-oss-20b",
                messages=[{"role": "user", "content": prompt}],
                temperature=0.3,
            )
            ai_analysis = resp.choices[0].message.content.strip()
        except Exception as e:
            print(f"[AI Advisor Note]: {e}")

    return {
        "status": "success",
        "ai_recommendations": ai_analysis or "\n\n".join(heuristic_suggestions),
        "heuristic_suggestions": heuristic_suggestions,
        "division_workload_audit": div_stats,
        "detected_open_electives": oe_subjects,
        "detected_mdm_electives": mdm_subjects,
    }


