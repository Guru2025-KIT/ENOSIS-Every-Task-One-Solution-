"""
CO-PO module storage.

* CopoCustomCourse - a subject a faculty member adds by hand (it is not in the workload sheet).
* CopoCourseRecord - everything a faculty member has entered for one course in one academic year
  (matrix, roster, marks, survey, weights) so it can be reopened later from any device.
"""
import uuid
from datetime import datetime, timezone

from sqlalchemy import Column, String, Integer, DateTime, ForeignKey, JSON, UniqueConstraint

from app.db.base import Base


def _now():
    return datetime.now(timezone.utc)


class CopoCustomCourse(Base):
    __tablename__ = "copo_custom_courses"
    __table_args__ = (UniqueConstraint("faculty_id", "code", name="uq_copo_custom_faculty_code"),)

    id = Column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    faculty_id = Column(String(36), ForeignKey("users.id"), nullable=False, index=True)
    code = Column(String(50), nullable=False)
    name = Column(String(255), nullable=False)
    year = Column(Integer, nullable=False, default=2)            # 1-4
    semester_number = Column(Integer, nullable=False, default=3)  # 1-8
    category = Column(String(50), nullable=False, default="Program Core")
    credits = Column(Integer, nullable=False, default=3)
    co_descriptions = Column(JSON, nullable=False, default=list)  # one statement per CO (any number)
    created_at = Column(DateTime(timezone=True), default=_now)


class CopoCourseRecord(Base):
    __tablename__ = "copo_course_records"
    __table_args__ = (
        UniqueConstraint("faculty_id", "course_code", "academic_year", name="uq_copo_record_faculty_course_year"),
    )

    id = Column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    faculty_id = Column(String(36), ForeignKey("users.id"), nullable=False, index=True)
    course_code = Column(String(50), nullable=False, index=True)
    course_name = Column(String(255), nullable=True)
    semester = Column(String(30), nullable=True)
    academic_year = Column(String(20), nullable=False, default="")
    payload = Column(JSON, nullable=False, default=dict)
    progress = Column(Integer, nullable=False, default=0)   # 0-100, how many steps are filled in
    updated_at = Column(DateTime(timezone=True), default=_now, onupdate=_now)
