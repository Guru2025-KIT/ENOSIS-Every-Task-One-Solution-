"""
Defaulter Letters module storage.

One row per faculty member: the Word template their letters are made from.
* source = "designer" -> built from the designer form (``design`` holds the form values)
* source = "upload"   -> the faculty uploaded their own .docx (``design`` is empty)
No row means "use the built-in starter template".
"""
import uuid
from datetime import datetime, timezone

from sqlalchemy import Column, String, DateTime, ForeignKey, JSON, LargeBinary
from sqlalchemy.dialects.mysql import LONGBLOB

from app.db.base import Base


def _now():
    return datetime.now(timezone.utc)


class DefaulterTemplate(Base):
    __tablename__ = "defaulter_templates"

    id = Column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    faculty_id = Column(String(36), ForeignKey("users.id"), nullable=False, unique=True, index=True)
    source = Column(String(20), nullable=False, default="designer")
    filename = Column(String(255), nullable=True)
    design = Column(JSON, nullable=True)
    # LONGBLOB on MySQL: a plain BLOB holds only 64 KB, too small for a Word file with a logo
    docx = Column(LargeBinary().with_variant(LONGBLOB(), "mysql"), nullable=False)
    updated_at = Column(DateTime(timezone=True), default=_now, onupdate=_now)
