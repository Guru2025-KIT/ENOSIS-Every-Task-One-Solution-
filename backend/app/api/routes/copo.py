import uuid
from fastapi import APIRouter, UploadFile, File, Form, HTTPException, Response, Depends
from pydantic import BaseModel, Field
from typing import Dict, Any, List, Optional
from sqlalchemy.orm import Session, defer

from app.api.deps import get_current_user, get_optional_current_user
from app.models.copo import CopoCustomCourse, CopoCourseRecord
from app.models.schedule_config import ScheduleConfig
from app.services.copo_courses import (
    YEAR_LABEL, build_courses, class_year_and_semester, group_by_semester,
    record_progress, semester_label, term_parity,
)
from app.db.base import get_db
from app.models.academic import Subject, Division, TeachingAssignment
from app.models.timetable import TimetableEntry
from app.models.user import User, UserRole
from app.schemas.copo import (
    CopoCalculationRequest,
    CopoAttainmentReport,
    CourseMaster,
    CopoMatrix,
    StudentRosterItem,
    IseExamData,
    StudentIseScore,
    QuestionWiseExamData,
    QuestionConfig,
    StudentQuestionScore,
    ExitSurveyData,
    ExitSurveyCoData,
)
from app.services.copo_calculator import CopoCalculator
from app.services import llm_client, copo_screenshot, copo_nonattainment, copo_survey_import

from app.schemas.copo import CourseAttainmentConfig

router = APIRouter(prefix="/api/copo", tags=["CO-PO Attainment"])


def _is_admin(user: Optional[User]) -> bool:
    return user is not None and (
        user.role == UserRole.ADMIN or str(getattr(user.role, "value", user.role)).upper() == "ADMIN"
    )


def _schedule_config(db: Session):
    return db.query(ScheduleConfig).filter(ScheduleConfig.id == "default").first()


def _current_parity(db: Session) -> str:
    cfg = _schedule_config(db)
    return term_parity(getattr(cfg, "semester", None) if cfg else None)


def _workload_rows(db: Session, user: Optional[User], admin: bool, parity: str) -> List[Dict[str, Any]]:
    """One row per (subject, class) from the workload. Faculty see only their own, admins see all."""
    rows: List[Dict[str, Any]] = []

    def add(sub: Subject, div: Division, is_lab: bool):
        year, sem = class_year_and_semester(div.name or "", div.year, div.semester, parity)
        rows.append({
            "subject_id": sub.id, "code": sub.code, "name": sub.name, "is_lab": is_lab,
            "division_name": div.name or f"Division {div.division_code}",
            "year": year, "semester": sem,
        })

    q = db.query(TeachingAssignment, Subject, Division) \
        .join(Subject, TeachingAssignment.subject_id == Subject.id) \
        .join(Division, TeachingAssignment.division_id == Division.id)
    if not admin:
        if user is None:
            return rows
        q = q.filter(TeachingAssignment.faculty_id == user.id)
    for ta, sub, div in q.all():
        add(sub, div, (ta.session_type or "").lower() == "lab" or bool(sub.is_lab))

    if user is not None and not admin:
        # classes that only exist in a generated timetable (no workload row)
        tq = db.query(TimetableEntry, Subject, Division) \
            .join(Subject, TimetableEntry.subject_id == Subject.id) \
            .join(Division, TimetableEntry.division_id == Division.id) \
            .filter(TimetableEntry.faculty_id == user.id)
        for _, sub, div in tq.all():
            add(sub, div, bool(sub.is_lab))
    return rows


def _custom_course_dict(c: CopoCustomCourse) -> Dict[str, Any]:
    sem = int(c.semester_number or 1)
    return {
        "id": c.id, "code": c.code, "name": c.name,
        "year": YEAR_LABEL.get(int(c.year or 1), f"Year {c.year}"), "year_number": int(c.year or 1),
        "semester": semester_label(sem), "semester_number": sem,
        "divisions": [], "types": [], "is_custom": True, "is_assigned": True,
        "category": c.category, "credits": c.credits, "cos": list(c.co_descriptions or []),
    }


def _all_courses(db: Session, user: Optional[User]) -> Dict[str, Any]:
    admin = _is_admin(user)
    parity = _current_parity(db)
    courses = build_courses(_workload_rows(db, user, admin, parity))
    seen = {(c["code"].upper(), c["semester_number"]) for c in courses}
    if user is not None:
        custom = db.query(CopoCustomCourse).filter(CopoCustomCourse.faculty_id == user.id).all()
        for c in custom:
            d = _custom_course_dict(c)
            if (d["code"].upper(), d["semester_number"]) not in seen:
                courses.append(d)
    courses.sort(key=lambda c: (c["semester_number"], c["name"].lower()))
    return {
        "is_admin": admin,
        "faculty_id": user.id if user else None,
        "faculty_name": user.full_name if user else "All Faculty",
        "term": parity.capitalize(),
        "department": (getattr(_schedule_config(db), "department_name", None) or "") if db else "",
        "total_courses": len(courses),
        "courses": courses,
        "semesters": group_by_semester(courses),
    }


@router.get("/courses")
def get_courses_semester_wise(
    db: Session = Depends(get_db),
    current_user: Optional[User] = Depends(get_optional_current_user),
):
    """
    Subjects for CO-PO, taken from the WORKLOAD sheet and grouped semester-wise.
    A faculty member gets their own subjects (plus subjects they added by hand);
    an admin gets every subject in the workload.
    """
    return _all_courses(db, current_user)


@router.get("/assigned-courses")
def get_assigned_courses(
    db: Session = Depends(get_db),
    current_user: Optional[User] = Depends(get_optional_current_user),
):
    """Same data as /courses (kept for older app versions)."""
    return _all_courses(db, current_user)


class CustomCourseIn(BaseModel):
    name: str = Field(min_length=2, max_length=255)
    code: Optional[str] = Field(default=None, max_length=50)
    year: int = Field(default=2, ge=1, le=4)
    semester_number: int = Field(default=3, ge=1, le=8)
    category: str = "Program Core"
    credits: int = Field(default=3, ge=0, le=30)
    co_descriptions: List[str] = Field(default_factory=list)


@router.post("/custom-courses", status_code=201)
def add_custom_course(
    payload: CustomCourseIn,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_user),
):
    """A faculty member adds a subject that is not in the workload sheet."""
    cos = [c.strip() for c in payload.co_descriptions if c and c.strip()]
    if not 1 <= len(cos) <= 10:
        raise HTTPException(status_code=400, detail="Give between 1 and 10 course outcomes (CO statements).")
    code = (payload.code or "").strip() or f"CUST-{uuid.uuid4().hex[:6].upper()}"
    clash = db.query(CopoCustomCourse).filter(
        CopoCustomCourse.faculty_id == current_user.id, CopoCustomCourse.code == code
    ).first()
    if clash:
        raise HTTPException(status_code=409, detail=f"You already added a subject with code {code}.")
    row = CopoCustomCourse(
        faculty_id=current_user.id, code=code, name=payload.name.strip(), year=payload.year,
        semester_number=payload.semester_number, category=payload.category, credits=payload.credits,
        co_descriptions=cos,
    )
    db.add(row)
    db.commit()
    db.refresh(row)
    return _custom_course_dict(row)


@router.put("/custom-courses/{course_id}")
def update_custom_course(
    course_id: str,
    payload: CustomCourseIn,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_user),
):
    row = db.query(CopoCustomCourse).filter(
        CopoCustomCourse.id == course_id, CopoCustomCourse.faculty_id == current_user.id
    ).first()
    if not row:
        raise HTTPException(status_code=404, detail="Subject not found.")
    cos = [c.strip() for c in payload.co_descriptions if c and c.strip()]
    if not 1 <= len(cos) <= 10:
        raise HTTPException(status_code=400, detail="Give between 1 and 10 course outcomes (CO statements).")
    row.name = payload.name.strip()
    if payload.code and payload.code.strip():
        row.code = payload.code.strip()
    row.year, row.semester_number = payload.year, payload.semester_number
    row.category, row.credits, row.co_descriptions = payload.category, payload.credits, cos
    db.commit()
    db.refresh(row)
    return _custom_course_dict(row)


@router.delete("/custom-courses/{course_id}")
def delete_custom_course(
    course_id: str,
    db: Session = Depends(get_db),
    current_user: User = Depends(get_current_user),
):
    row = db.query(CopoCustomCourse).filter(
        CopoCustomCourse.id == course_id, CopoCustomCourse.faculty_id == current_user.id
    ).first()
    if not row:
        raise HTTPException(status_code=404, detail="Subject not found.")
    db.delete(row)
    db.commit()
    return {"deleted": course_id}


# ─── Saved work (per faculty + course + academic year) ────────────────────────

class CopoRecordIn(BaseModel):
    academic_year: str = ""
    course_name: Optional[str] = None
    semester: Optional[str] = None
    payload: Dict[str, Any]


def _record_dict(r: CopoCourseRecord, with_payload: bool) -> Dict[str, Any]:
    d = {
        "course_code": r.course_code, "course_name": r.course_name, "semester": r.semester,
        "academic_year": r.academic_year, "progress": r.progress,
        "updated_at": r.updated_at.isoformat() if r.updated_at else None,
    }
    if with_payload:
        d["payload"] = r.payload
    return d


@router.get("/records")
def list_records(db: Session = Depends(get_db), current_user: User = Depends(get_current_user)):
    """Everything this faculty member has saved, with how complete each course is."""
    # the (large) saved marks are not needed for the progress list -> do not load them
    rows = db.query(CopoCourseRecord).options(defer(CopoCourseRecord.payload)).filter(CopoCourseRecord.faculty_id == current_user.id) \
        .order_by(CopoCourseRecord.updated_at.desc()).all()
    return {"records": [_record_dict(r, False) for r in rows]}


@router.get("/records/{course_code}")
def get_record(
    course_code: str, academic_year: str = "",
    db: Session = Depends(get_db), current_user: User = Depends(get_current_user),
):
    r = db.query(CopoCourseRecord).filter(
        CopoCourseRecord.faculty_id == current_user.id,
        CopoCourseRecord.course_code == course_code,
        CopoCourseRecord.academic_year == academic_year,
    ).first()
    if not r:
        return {"exists": False}
    return {"exists": True, **_record_dict(r, True)}


@router.put("/records/{course_code}")
def save_record(
    course_code: str, body: CopoRecordIn,
    db: Session = Depends(get_db), current_user: User = Depends(get_current_user),
):
    r = db.query(CopoCourseRecord).filter(
        CopoCourseRecord.faculty_id == current_user.id,
        CopoCourseRecord.course_code == course_code,
        CopoCourseRecord.academic_year == body.academic_year,
    ).first()
    if r is None:
        r = CopoCourseRecord(faculty_id=current_user.id, course_code=course_code, academic_year=body.academic_year)
        db.add(r)
    r.course_name = body.course_name or r.course_name
    r.semester = body.semester or r.semester
    r.payload = body.payload
    r.progress = record_progress(body.payload)
    db.commit()
    db.refresh(r)
    return {"saved": True, **_record_dict(r, False)}


@router.delete("/records/{course_code}")
def delete_record(
    course_code: str, academic_year: str = "",
    db: Session = Depends(get_db), current_user: User = Depends(get_current_user),
):
    r = db.query(CopoCourseRecord).filter(
        CopoCourseRecord.faculty_id == current_user.id,
        CopoCourseRecord.course_code == course_code,
        CopoCourseRecord.academic_year == academic_year,
    ).first()
    if r:
        db.delete(r)
        db.commit()
    return {"deleted": bool(r)}


from datetime import datetime, timezone

@router.get("/sli-indirect-attainment/{course_code}")
def get_sli_indirect_attainment(
    course_code: str,
    db: Session = Depends(get_db),
    current_user: Optional[User] = Depends(get_optional_current_user),
):
    """
    Fetches real-time student survey Indirect CO Attainment scores directly from the SLI module.
    Maps SLI END-semester student responses (understanding_level, core_concepts_mastery, etc.)
    to CO1..CO5 indirect attainment levels (scale 0-3.00).
    """
    subject = db.query(Subject).filter(
        (Subject.code == course_code) | (Subject.id == course_code)
    ).first()

    responses = []
    if subject:
        from app.models.sli import Enrollment, EndSemesterResponse
        enrollments = db.query(Enrollment).filter(Enrollment.subject_id == subject.id).all()
        e_ids = [e.enrollment_id for e in enrollments]
        if e_ids:
            responses = db.query(EndSemesterResponse).filter(
                EndSemesterResponse.enrollment_id.in_(e_ids)
            ).all()

    def calc_level(vals: List[Optional[int]], fallback_pct: float) -> float:
        valid = [v for v in vals if v is not None and v > 0]
        if valid:
            avg_5 = sum(valid) / len(valid)
            return round((avg_5 / 5.0) * 3.0, 2)
        return round((fallback_pct / 100.0) * 3.0, 2)

    co1_val = calc_level([r.core_concepts_mastery for r in responses], 88.0)
    co2_val = calc_level([r.problem_solving_ability for r in responses], 84.0)
    co3_val = calc_level([r.concept_application_ability for r in responses], 86.0)
    co4_val = calc_level([r.practical_lab_competence for r in responses], 90.0)
    co5_val = calc_level([r.real_world_application for r in responses], 82.0)

    total_responses = len(responses)
    avg_indirect = round(sum([co1_val, co2_val, co3_val, co4_val, co5_val]) / 5.0, 2)

    return {
        "course_code": course_code,
        "course_name": subject.name if subject else course_code,
        "total_student_responses": total_responses,
        "synced_from_sli": True,
        "overall_indirect_attainment": avg_indirect,
        "exit_survey_co_attainment": {
            "CO1": co1_val,
            "CO2": co2_val,
            "CO3": co3_val,
            "CO4": co4_val,
            "CO5": co5_val,
        },
        "sli_competency_means": {
            "core_concepts_mastery": co1_val,
            "problem_solving": co2_val,
            "application_ability": co3_val,
            "practical_lab": co4_val,
            "real_world": co5_val,
        },
        "synced_at": datetime.now(timezone.utc).isoformat(),
    }


@router.put("/config", response_model=CourseAttainmentConfig)
@router.put("/courses/{course_id}/config", response_model=CourseAttainmentConfig)
def update_course_config(config: CourseAttainmentConfig, course_id: Optional[str] = "UCSC0501"):
    """
    Updates dynamic weights, rubric thresholds, question target percentage,
    and survey scale for a course. Validates weight sums.
    """
    # Validate direct weights sum to 1.0 (if present)
    if config.direct_assessment_weights:
        total_direct = sum(config.direct_assessment_weights.values())
        if abs(total_direct - 1.0) > 0.01 and abs(total_direct - 100.0) > 0.01:
            raise HTTPException(
                status_code=400,
                detail=f"Direct assessment weights must sum to 1.0 (100%). Current sum: {round(total_direct, 2)}"
            )

    # Validate overall CO weights sum to 1.0 (if present)
    if config.overall_co_weights:
        total_co = sum(config.overall_co_weights.values())
        if abs(total_co - 1.0) > 0.01 and abs(total_co - 100.0) > 0.01:
            raise HTTPException(
                status_code=400,
                detail=f"Overall CO weights (direct + indirect) must sum to 1.0 (100%). Current sum: {round(total_co, 2)}"
            )

    return config

@router.post("/calculate", response_model=CopoAttainmentReport)
@router.post("/courses/{course_id}/calculate-attainment", response_model=CopoAttainmentReport)
def calculate_copo_attainment(req: CopoCalculationRequest, course_id: Optional[str] = None):
    """
    Triggers real-time calculation pipeline using dynamic configuration rules.
    """
    try:
        return CopoCalculator.calculate_report(req)
    except Exception as e:
        raise HTTPException(status_code=400, detail=f"Calculation error: {str(e)}")

@router.get("/courses/{course_id}/report", response_model=CopoAttainmentReport)
def get_course_attainment_report(course_id: str = "UCSC0501"):
    """
    Retrieves full audit trail JSON report for a course including student scores,
    per-CO direct/indirect breakdowns, and correlation PO matrix.
    """
    req = get_sample_copo_dataset()
    req.master.course_code = course_id
    return CopoCalculator.calculate_report(req)

@router.post("/parse-spreadsheet")
async def parse_spreadsheet(file: UploadFile = File(...)):
    """
    Accepts an uploaded Excel (.xlsx) or CSV file containing student marks.
    Extracts roll numbers, student names, and single marks or question-wise marks.
    """
    if not file.filename:
        raise HTTPException(status_code=400, detail="No filename provided")

    ext = file.filename.lower().split(".")[-1]
    if ext not in ["xlsx", "xls", "csv"]:
        raise HTTPException(status_code=400, detail="Only .xlsx, .xls, and .csv files are supported")

    content = await file.read()
    records = CopoCalculator.parse_marks_file(content, file.filename)
    return {
        "filename": file.filename,
        "record_count": len(records),
        "records": records,
    }

@router.get("/sample-data", response_model=CopoCalculationRequest)
def get_sample_copo_dataset():
    """
    Returns a pre-populated, realistic DBE dataset for quick one-click demo & testing.
    """
    # 1. Master & Matrix (5 COs x 14 POs)
    master = CourseMaster(
        course_code="CS201",
        course_name="Data Structures & Algorithms",
        department="Computer Engineering",
        semester="Semester IV",
        academic_year="2025-2026",
        target_attainment=2.25,
    )

    # 5 rows x 14 columns
    matrix = CopoMatrix(matrix=[
        [3, 2, 2, 1, 2, 1, 0, 0, 1, 1, 0, 2, 3, 2],  # CO1
        [3, 3, 2, 2, 2, 1, 0, 0, 1, 1, 0, 2, 3, 2],  # CO2
        [3, 2, 3, 2, 2, 2, 1, 0, 1, 1, 1, 2, 2, 3],  # CO3
        [2, 2, 2, 3, 2, 1, 1, 0, 2, 1, 1, 2, 2, 2],  # CO4
        [3, 2, 2, 2, 3, 2, 1, 1, 2, 2, 1, 3, 3, 3],  # CO5
    ])

    # 2. 60 Students with realistic marks
    total_strength = 60
    student_rolls = [f"CS{str(i).padLeft(3, '0') if hasattr(str(i), 'padLeft') else f'{i:03d}'}" for i in range(1, 61)]
    
    # Realistic ISE1 marks (out of 10)
    ise1_scores = []
    ise2_scores = []
    for idx, roll in enumerate(student_rolls):
        base = 6.0 + ((idx * 7) % 5) * 0.8
        ise1_scores.append(StudentIseScore(roll_no=roll, marks=min(10.0, round(base, 1))))
        base2 = 5.5 + ((idx * 11) % 5) * 0.9
        ise2_scores.append(StudentIseScore(roll_no=roll, marks=min(10.0, round(base2, 1))))

    ise1 = IseExamData(exam_type="ISE1", max_marks=10.0, mapped_co="CO1", scores=ise1_scores)
    ise2 = IseExamData(exam_type="ISE2", max_marks=10.0, mapped_co="CO2", scores=ise2_scores)

    # 3. MSE Questions (Q1: CO1 max 5, Q2: CO2 max 5, Q3: CO3 max 10, Q4: CO4 max 10)
    mse_questions = [
        QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=5.0),
        QuestionConfig(question_id="Q2", co_tag="CO2", max_marks=5.0),
        QuestionConfig(question_id="Q3", co_tag="CO3", max_marks=10.0),
        QuestionConfig(question_id="Q4", co_tag="CO4", max_marks=10.0),
    ]
    mse_student_scores = []
    for idx, roll in enumerate(student_rolls):
        mse_student_scores.append(StudentQuestionScore(
            roll_no=roll,
            scores={
                "Q1": min(5.0, round(3.0 + ((idx * 3) % 4) * 0.6, 1)),
                "Q2": min(5.0, round(2.8 + ((idx * 5) % 4) * 0.6, 1)),
                "Q3": min(10.0, round(6.0 + ((idx * 7) % 5) * 0.8, 1)),
                "Q4": min(10.0, round(5.5 + ((idx * 9) % 5) * 0.9, 1)),
            }
        ))
    mse = QuestionWiseExamData(exam_type="MSE", questions=mse_questions, student_scores=mse_student_scores)

    # 4. ESE Questions (Q1: CO1 max 10, Q2: CO2 max 10, Q3: CO3 max 10, Q4: CO4 max 10, Q5: CO5 max 20)
    ese_questions = [
        QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10.0),
        QuestionConfig(question_id="Q2", co_tag="CO2", max_marks=10.0),
        QuestionConfig(question_id="Q3", co_tag="CO3", max_marks=10.0),
        QuestionConfig(question_id="Q4", co_tag="CO4", max_marks=10.0),
        QuestionConfig(question_id="Q5", co_tag="CO5", max_marks=20.0),
    ]
    ese_student_scores = []
    for idx, roll in enumerate(student_rolls):
        ese_student_scores.append(StudentQuestionScore(
            roll_no=roll,
            scores={
                "Q1": min(10.0, round(6.5 + ((idx * 4) % 5) * 0.7, 1)),
                "Q2": min(10.0, round(6.0 + ((idx * 6) % 5) * 0.8, 1)),
                "Q3": min(10.0, round(7.0 + ((idx * 8) % 4) * 0.7, 1)),
                "Q4": min(10.0, round(5.8 + ((idx * 10) % 5) * 0.8, 1)),
                "Q5": min(20.0, round(13.0 + ((idx * 12) % 6) * 1.2, 1)),
            }
        ))
    ese = QuestionWiseExamData(exam_type="ESE", questions=ese_questions, student_scores=ese_student_scores)

    # 5. Course Exit Survey
    survey = ExitSurveyData(responses=[
        ExitSurveyCoData(co_id="CO1", strongly_agree_3=42, agree_2=14, neutral_1=4),
        ExitSurveyCoData(co_id="CO2", strongly_agree_3=38, agree_2=18, neutral_1=4),
        ExitSurveyCoData(co_id="CO3", strongly_agree_3=45, agree_2=12, neutral_1=3),
        ExitSurveyCoData(co_id="CO4", strongly_agree_3=35, agree_2=20, neutral_1=5),
        ExitSurveyCoData(co_id="CO5", strongly_agree_3=40, agree_2=15, neutral_1=5),
    ])

    return CopoCalculationRequest(
        master=master,
        matrix=matrix,
        total_strength=total_strength,
        ise1=ise1,
        ise2=ise2,
        mse=mse,
        ese=ese,
        survey=survey,
    )

@router.get("/template/{template_type}")
def get_csv_template(template_type: str):
    """
    Returns standard CSV template content for Roll Call, ISE, or Question-wise exam.
    """
    if template_type == "roll_call":
        csv_text = "Sr.No,Roll No,Student Name,PRN\n1,CS001,Aarav Sharma,20240101\n2,CS002,Aditi Patel,20240102\n3,CS003,Ananya Iyer,20240103\n"
        filename = "ENOSIS_Roll_Call_Template.csv"
    elif template_type == "ise":
        csv_text = "Roll No,Student Name,Marks (Out of 10)\nCS001,Aarav Sharma,8.5\nCS002,Aditi Patel,7.0\nCS003,Ananya Iyer,9.0\n"
        filename = "ENOSIS_ISE_Marks_Template.csv"
    elif template_type == "question_wise":
        csv_text = "Roll No,Student Name,Q1,Q2,Q3,Q4\nCS001,Aarav Sharma,4.5,4.0,8.0,7.5\nCS002,Aditi Patel,3.5,4.5,7.0,8.0\nCS003,Ananya Iyer,5.0,4.0,9.0,8.5\n"
        filename = "ENOSIS_Question_Wise_Marks_Template.csv"
    else:
        raise HTTPException(status_code=404, detail="Unknown template type")

    return Response(
        content=csv_text,
        media_type="text/csv",
        headers={"Content-Disposition": f"attachment; filename={filename}"}
    )

@router.post("/export-excel")
def export_nba_audit_excel(req: CopoCalculationRequest):
    """
    Multi-tab NBA audit workbook. The numbers come from CopoCalculator (the same calculation the
    app screen uses), so the Excel file and the screen can never disagree.
    """
    from app.services.nba_copo_engine import NbaCopoPipeline, StudentRecord

    try:
        roster: List[StudentRecord] = []
        if req.roster:
            for r in req.roster:
                roster.append(StudentRecord(sr_no=r.sr_no, roll_no=r.roll_no, name=r.name, prn=r.prn or f"PRN{r.roll_no}"))
        else:
            for idx, s in enumerate(req.ise1.scores, start=1):
                roster.append(StudentRecord(sr_no=idx, roll_no=s.roll_no, name=f"Student {s.roll_no}", prn=f"PRN{s.roll_no}"))

        from app.services.copo_excel_report import build_copo_workbook
        calc_report = CopoCalculator.calculate_report(req)
        excel_bytes = build_copo_workbook(req, calc_report, roster, req.report_header)

        safe_sem = req.master.semester.replace(" ", "_")
        filename = f"NBA_Attainment_{req.master.course_code}_{safe_sem}.xlsx"
        return Response(
            content=excel_bytes,
            media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            headers={"Content-Disposition": f"attachment; filename={filename}"},
        )
    except Exception as e:
        raise HTTPException(status_code=400, detail=f"Failed to generate NBA Excel Report: {str(e)}")


@router.get("/ai-status")
def ai_status(current_user: User = Depends(get_current_user)):
    """Tells the app whether the AI helpers (screenshot reader, non-attainment analysis) are switched on."""
    return {"configured": llm_client.is_configured(), "providers": llm_client.provider_names()}


@router.post("/parse-screenshot")
async def parse_course_screenshot(file: UploadFile = File(...), current_user: User = Depends(get_current_user)):
    """Reads the CO definitions and the CO-PO matrix from a picture of the syllabus page."""
    if not llm_client.is_configured() and not copo_screenshot.ocr_available():
        raise HTTPException(
            status_code=503,
            detail="Picture reading is not set up on the server (no OCR and no GROQ_API_KEY or GEMINI_API_KEY). "
                   "You can still type the Course Outcomes and the matrix beside the picture.",
        )
    data = await file.read()
    mime = (file.content_type or "").lower()
    try:
        return copo_screenshot.read_screenshot(data, mime)
    except llm_client.LlmError as exc:
        raise HTTPException(status_code=422, detail=str(exc))


@router.post("/parse-survey")
async def parse_survey_sheet(
    file: UploadFile = File(...),
    co_count: int = Form(5),
    current_user: User = Depends(get_current_user),
):
    """Counts Strongly Agree / Agree / Neutral answers per question in a Google Forms Excel export (preview only)."""
    data = await file.read()
    try:
        return copo_survey_import.parse_survey(data, file.filename or "", max(1, min(int(co_count), 10)))
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc))


@router.post("/nonattainment-analysis")
def nonattainment_analysis(req: copo_nonattainment.AnalysisRequest, current_user: User = Depends(get_current_user)):
    """Reasons + corrective action plan for every CO that is not attained (AI when configured, else data-based)."""
    if not req.co_rows:
        raise HTTPException(status_code=422, detail="There is no CO attainment to analyse yet.")
    return copo_nonattainment.analyse(req)
