"""Defaulter Letters Generator: template (designer / upload), Excel mapping, preview, consolidated export."""
import json
import logging
from typing import Any, Dict, List, Optional

from fastapi import APIRouter, Depends, File, Form, HTTPException, Response, UploadFile
from pydantic import BaseModel, Field
from sqlalchemy.orm import Session

from app.api.deps import get_current_user
from app.db.base import get_db
from app.models.defaulter import DefaulterTemplate
from app.models.user import User
from app.services import defaulter_letters as dl

log = logging.getLogger(__name__)
router = APIRouter(prefix="/api/defaulter-letters", tags=["Defaulter Letters"])

DOCX_MIME = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"


def _bad(message: str, status: int = 400) -> HTTPException:
    return HTTPException(status_code=status, detail=message)


def _current(db: Session, user: User):
    """(docx bytes, source, design, filename) of the faculty's template, or the built-in starter."""
    row = db.query(DefaulterTemplate).filter(DefaulterTemplate.faculty_id == user.id).first()
    if row is not None:
        return row.docx, row.source, row.design, row.filename
    return dl.build_template_docx(None), "default", dl.clean_design(None), None


def _info_for(docx: bytes, source: str, design: Optional[dict], filename: Optional[str],
              check_fit: bool = False) -> Dict[str, Any]:
    info = dl.analyze_template(docx)
    warnings = list(info["warnings"])
    fits = dl.letters_fit_one_page(docx) if check_fit else None
    if fits is False:
        warnings.append("A letter made from this template runs onto a second page. Shorten the text, reduce the "
                        "font size or the blank lines so each letter fits one page.")
    try:
        blank = dl.describe_letter(docx, None)
    except Exception:
        blank = {"header": [], "blocks": []}
        warnings.append("The preview could not draw this Word file, but the letters can still be generated.")
    return {
        "source": source,                       # default | designer | upload
        "filename": filename,
        "design": design if source != "upload" else None,
        "default_design": dl.clean_design(None),
        "fields": info["fields"],
        "extra_fields": info["extra_fields"],
        "warnings": warnings,
        "fits_one_page": fits,
        "blank": blank,
    }


def _template_info(db: Session, user: User) -> Dict[str, Any]:
    docx, source, design, filename = _current(db, user)
    return _info_for(docx, source, design, filename)


def _save(db: Session, user: User, docx: bytes, source: str, design: Optional[dict], filename: Optional[str]):
    row = db.query(DefaulterTemplate).filter(DefaulterTemplate.faculty_id == user.id).first()
    if row is None:
        row = DefaulterTemplate(faculty_id=user.id, docx=docx, source=source, design=design, filename=filename)
        db.add(row)
    else:
        row.docx, row.source, row.design, row.filename = docx, source, design, filename
    db.commit()


@router.get("/template")
def get_template(db: Session = Depends(get_db), user: User = Depends(get_current_user)):
    try:
        return _template_info(db, user)
    except ValueError as exc:
        raise _bad(str(exc))
    except Exception:
        log.exception("defaulter template read failed")
        raise _bad("The saved letter template could not be read. Use 'Start again' to restore the starter letter.", 500)


@router.put("/template/design")
def save_design(design: Dict[str, Any], db: Session = Depends(get_db), user: User = Depends(get_current_user)):
    """Builds a template from the designer form and keeps it for this faculty member."""
    try:
        clean = dl.clean_design(design)
        docx = dl.build_template_docx(clean)
        dl.analyze_template(docx)
        info = _info_for(docx, "designer", clean, None)
    except ValueError as exc:
        raise _bad(str(exc), 422)
    except Exception:
        log.exception("defaulter design failed")
        raise _bad("The letter could not be built from these details. Check the logo and the text and try again.", 422)
    _save(db, user, docx, "designer", clean, None)
    return info


@router.post("/template/upload")
async def upload_template(
    file: UploadFile = File(...), db: Session = Depends(get_db), user: User = Depends(get_current_user)
):
    name = file.filename or "template.docx"
    if not name.lower().endswith(".docx"):
        raise _bad("Upload the letter as a Word .docx file (a .doc file must be saved again as .docx).", 415)
    data = await file.read()
    try:
        info = _info_for(data, "upload", None, name, check_fit=True)  # everything is checked BEFORE it is saved
    except ValueError as exc:
        raise _bad(str(exc), 422)
    except Exception:
        log.exception("defaulter template upload failed")
        raise _bad("This Word file could not be read. Open it in Word, choose Save As > Word Document (.docx) "
                   "and upload that copy.", 422)
    _save(db, user, data, "upload", None, name)
    return info


@router.get("/template/download")
def download_template(db: Session = Depends(get_db), user: User = Depends(get_current_user)):
    docx, _, _, _ = _current(db, user)
    return Response(content=docx, media_type=DOCX_MIME,
                    headers={"Content-Disposition": 'attachment; filename="defaulter_letter_template.docx"'})


@router.delete("/template")
def reset_template(db: Session = Depends(get_db), user: User = Depends(get_current_user)):
    db.query(DefaulterTemplate).filter(DefaulterTemplate.faculty_id == user.id).delete()
    db.commit()
    return _template_info(db, user)


@router.post("/parse")
async def parse_sheet(
    file: UploadFile = File(...),
    mapping: str = Form(""),
    min_attendance: float = Form(75.0),
    include_all: bool = Form(False),
    tidy_address: bool = Form(True),
    user: User = Depends(get_current_user),
):
    """Reads the Excel, maps the columns (automatic unless ``mapping`` is given) and returns the letter rows."""
    data = await file.read()
    manual: Optional[Dict[str, Optional[str]]] = None
    if mapping.strip():
        try:
            manual = json.loads(mapping)
            if not isinstance(manual, dict):
                raise ValueError
        except ValueError:
            raise _bad("The column mapping is not valid.", 422)
    if not (0 < min_attendance <= 100):
        raise _bad("Minimum attendance must be between 1 and 100.", 422)
    try:
        rows, sheet = dl.read_table(data, file.filename or "")
        result = dl.build_rows(rows, manual, min_attendance, include_all, tidy_address)
    except ValueError as exc:
        raise _bad(str(exc), 422)
    result["sheet"] = sheet
    result["field_titles"] = dl.FIELD_TITLES
    result["composed"] = dl.COMPOSED_TITLES
    return result


class LetterRow(BaseModel):
    student_name: str = ""
    parent_name: str = ""
    address: str = ""
    mobile: str = ""
    attendance: Optional[float] = None
    included: bool = True


class PreviewRequest(BaseModel):
    row: Optional[LetterRow] = None
    extras: Dict[str, str] = Field(default_factory=dict)


@router.post("/preview")
def preview(req: PreviewRequest, db: Session = Depends(get_db), user: User = Depends(get_current_user)):
    docx, _, _, _ = _current(db, user)
    try:
        return dl.describe_letter(docx, req.row.model_dump() if req.row else None, req.extras)
    except ValueError as exc:
        raise _bad(str(exc), 422)


class ExportRequest(BaseModel):
    format: str = Field(pattern="^(pdf|docx)$")
    rows: List[LetterRow]
    extras: Dict[str, str] = Field(default_factory=dict)


@router.post("/export")
def export(req: ExportRequest, db: Session = Depends(get_db), user: User = Depends(get_current_user)):
    """One consolidated file: the blank template first, then one letter per student on separate pages."""
    chosen = [r.model_dump() for r in req.rows if r.included]
    if not chosen:
        raise _bad("No students are selected. Tick at least one student before generating.", 422)
    for r in chosen:
        if not r["student_name"].strip():
            raise _bad("A selected row has no student name.", 422)
        if r["attendance"] is None:
            raise _bad(f"{r['student_name']} has no attendance percentage.", 422)
    template, _, _, _ = _current(db, user)
    try:
        missing = dl.missing_extras(template, req.extras)
    except ValueError as exc:
        raise _bad(str(exc), 422)
    if missing:
        raise _bad("Fill in these details before generating: " + ", ".join(missing) + ".", 422)
    try:
        docx = dl.build_consolidated_docx(template, chosen, req.extras)
        if req.format == "docx":
            return Response(content=docx, media_type=DOCX_MIME,
                            headers={"Content-Disposition": 'attachment; filename="defaulter_letters.docx"'})
        pdf, engine = dl.docx_to_pdf(docx)
    except ValueError as exc:
        raise _bad(str(exc), 422)
    headers = {"Content-Disposition": 'attachment; filename="defaulter_letters.pdf"', "X-Pdf-Engine": engine}
    pages = dl.count_pdf_pages(pdf)
    if pages is not None and pages > len(chosen) + 1:
        headers["X-Letter-Pages"] = str(pages)  # some letter ran onto a second page
    return Response(content=pdf, media_type="application/pdf", headers=headers)
