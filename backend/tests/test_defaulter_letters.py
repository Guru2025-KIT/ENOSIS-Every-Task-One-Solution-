"""Defaulter Letters Generator: mapping, template designer/upload, consolidated Word + PDF."""
import io
import json
import uuid

import pdfplumber
import pytest
from docx import Document
from fastapi.testclient import TestClient
from openpyxl import Workbook

from app.core.security import create_access_token, hash_password
from app.db.base import SessionLocal
from app.main import app
from app.models.user import User, UserRole
from app.services import defaulter_letters as dl

client = TestClient(app)


def _auth():
    db = SessionLocal()
    u = User(email=f"{uuid.uuid4().hex[:8]}@t.test", full_name="Fac", hashed_password=hash_password("x12345678"),
             role=UserRole.FACULTY)
    db.add(u); db.commit(); db.refresh(u)
    h = {"Authorization": f"Bearer {create_access_token(u.id)}"}
    db.close()
    return h


def _xlsx(headers, rows, junk_rows=1):
    wb = Workbook()
    ws = wb.active
    for _ in range(junk_rows):
        ws.append([None] * len(headers))
    ws.append(headers)
    for r in rows:
        ws.append(r)
    out = io.BytesIO()
    wb.save(out)
    return out.getvalue()


HEAD = ["First Name", "Middle Name", "Last Name", "Address", "Mobile No", "Student Name", "Group", "Total Attendance (%)"]
ROWS = [
    ["ASHA", "RAMESH", "KALE", "Plot 4, Main Road, ,VILLAGE- Pune (M Corp.)", 9822244053.0, "Asha Kale", "G", 59.04],
    ["VIJAY", "SUNIL", "MORE", "Lane 2, Lane 2, Sangli", 9850123452.0, "Vijay More", "G", 91.5],
    ["NEHA", "ANIL", "DESAI", "", 12345.0, "Neha Desai", "G", 40],
]


# ─── Excel mapping ──────────────────────────────────────────────────────────

def test_columns_are_mapped_automatically_and_names_are_composed():
    rows, _ = dl.read_table(_xlsx(HEAD, ROWS), "s.xlsx")
    res = dl.build_rows(rows)
    assert res["ok"]
    m = res["mapping"]
    assert m["student_name"] == dl.JOIN_FML and m["parent_name"] == dl.JOIN_ML
    assert m["address"] == "Address" and m["mobile"] == "Mobile No" and m["attendance"] == "Total Attendance (%)"
    first = res["rows"][0]
    assert first["student_name"] == "Asha Ramesh Kale"          # First Middle Last
    assert first["parent_name"] == "Ramesh Kale"                 # Middle + Last
    assert first["mobile"] == "9822244053"                       # no ".0"
    assert first["address"] == "Plot 4, Main Road, Pune (M Corp.)"  # ERP clutter removed
    assert res["rows"][1]["address"] == "Lane 2, Sangli"        # address typed twice


def test_only_students_below_the_minimum_are_selected_unless_all_are_asked_for():
    rows, _ = dl.read_table(_xlsx(HEAD, ROWS), "s.xlsx")
    res = dl.build_rows(rows, min_attendance=75)
    assert [r["included"] for r in res["rows"]] == [True, False, True]
    assert dl.build_rows(rows, include_all=True)["counts"]["included"] == 3
    assert dl.build_rows(rows, min_attendance=50)["counts"]["included"] == 1      # only 40%


def test_warnings_flag_missing_and_odd_values():
    rows, _ = dl.read_table(_xlsx(HEAD, ROWS), "s.xlsx")
    w = dl.build_rows(rows)["rows"][2]["warnings"]
    assert "Address is missing" in w and "Mobile number looks too short" in w


def test_manual_mapping_overrides_the_automatic_one_and_is_validated():
    rows, _ = dl.read_table(_xlsx(HEAD, ROWS), "s.xlsx")
    res = dl.build_rows(rows, {"student_name": "Student Name", "parent_name": "Last Name"})
    assert res["rows"][0]["student_name"] == "Asha Kale" and res["rows"][0]["parent_name"] == "Kale"
    bad = dl.build_rows(rows, {"address": "No Such Column"})
    assert not bad["ok"] and "No Such Column" in bad["problems"][0]
    # parent column present -> it wins over Middle + Last
    h2 = HEAD + ["Parent Name"]
    r2 = [r + ["RAMESH GANESH KALE"] for r in ROWS]
    rows2, _ = dl.read_table(_xlsx(h2, r2), "s.xlsx")
    res2 = dl.build_rows(rows2)
    assert res2["mapping"]["parent_name"] == "Parent Name" and res2["rows"][0]["parent_name"] == "Ramesh Ganesh Kale"


def test_sheet_without_headings_and_non_excel_files_are_rejected_clearly():
    with pytest.raises(ValueError):
        dl.build_rows([["a", "b"], [1, 2]])
    with pytest.raises(ValueError):
        dl.read_table(b"not an excel file", "x.xlsx")


def test_csv_works():
    csv_bytes = ("Student Name,Address,Mobile No,Attendance\nAsha Kale,Pune,9822244053,50\n").encode()
    rows, _ = dl.read_table(csv_bytes, "a.csv")
    res = dl.build_rows(rows)
    assert res["ok"] and res["rows"][0]["attendance"] == 50 and res["rows"][0]["parent_name"] == ""


# ─── Template: designer + upload ────────────────────────────────────────────

def _design():
    d = dl.clean_design(None)
    d["header_title"] = "Department of Testing"
    d["paragraphs"] = [p.replace("[शैक्षणिक वर्ष]", "२०२५-२०२६").replace("[शाखा]", "CSE").replace("[वर्ग]", "TY")
                       .replace("[कालावधी]", "जानेवारी") for p in d["paragraphs"]]
    return d


def test_designer_template_contains_every_field_and_marathi_text():
    docx = dl.build_template_docx(_design())
    info = dl.analyze_template(docx)
    assert all(n == 1 for n in info["fields"].values()) and info["warnings"] == []
    text = "\n".join(p.text for p in Document(io.BytesIO(docx)).paragraphs)
    assert "बुक – पोस्ट" in text and "प्रिय पालक" in text


def test_unfilled_bracket_text_is_reported_to_the_faculty():
    info = dl.analyze_template(dl.build_template_docx(None))
    assert any("[" in w for w in info["warnings"])


def test_template_without_student_name_is_warned():
    d = Document()
    d.add_paragraph("Dear parent, attendance is low.")
    out = io.BytesIO(); d.save(out)
    w = dl.analyze_template(out.getvalue())["warnings"]
    assert any("Student Name" in x for x in w) and any("percentage" in x.lower() for x in w)


def test_labels_split_over_several_runs_are_still_replaced():
    d = Document()
    p = d.add_paragraph()
    p.add_run("Dear ").bold = False
    p.add_run("Stu").bold = True
    p.add_run("dent Na").bold = True
    p.add_run("me, you have Perce").bold = False
    p.add_run("ntage% only {{ATTENDANCE}}%")
    out = io.BytesIO(); d.save(out)
    docx = dl.build_consolidated_docx(out.getvalue(), [{"student_name": "Asha Kale", "attendance": 51.5}])
    paras = [p.text for p in Document(io.BytesIO(docx)).paragraphs]
    assert paras[1] == "Dear Asha Kale, you have 51.50% only 51.50%"
    assert "Student Name" in paras[0]      # page 1 stays blank


# ─── Consolidated Word / PDF ────────────────────────────────────────────────

def _letters(n):
    return [{"student_name": f"Student {i}", "parent_name": f"Parent {i}", "address": f"Addr {i}",
             "mobile": f"98222440{i:02d}", "attendance": 50.0 + i} for i in range(n)]


def test_word_file_has_blank_template_first_then_one_letter_per_page():
    docx = dl.build_consolidated_docx(dl.build_template_docx(_design()), _letters(3))
    doc = Document(io.BytesIO(docx))
    text = [p.text for p in doc.paragraphs]
    assert sum("Parents Full Name" in t for t in text) == 1           # only the blank first page
    for i in range(3):
        assert any(f"Student {i}" in t and f"{50 + i:.2f}%" in t for t in text)
    breaks = doc.element.xml.count("w:pageBreakBefore")
    assert breaks == 3                                              # each letter on a new page
    assert "Percentage" not in "".join(text[text.index(next(t for t in text if "Student 0" in t)):])


def test_pdf_has_one_page_for_the_template_plus_one_per_student():
    docx = dl.build_consolidated_docx(dl.build_template_docx(_design()), _letters(4))
    pdf, engine = dl.docx_to_pdf(docx)
    assert engine in ("libreoffice", "builtin")
    with pdfplumber.open(io.BytesIO(pdf)) as f:
        assert len(f.pages) == 5
        assert "Student Name" in (f.pages[0].extract_text() or "")
    fb = dl._fallback_pdf(docx)
    with pdfplumber.open(io.BytesIO(fb)) as f:
        assert len(f.pages) == 5


def test_fallback_pdf_renders_without_libreoffice():
    docx = dl.build_consolidated_docx(dl.build_template_docx(_design()), _letters(1))
    assert dl._fallback_pdf(docx).startswith(b"%PDF")


# ─── API ────────────────────────────────────────────────────────────────────

def test_api_full_flow_with_fixed_file_names_and_validation():
    h = _auth()
    # starter template, then designer save
    t = client.get("/api/defaulter-letters/template", headers=h).json()
    assert t["source"] == "default" and t["blank"]["blocks"]
    saved = client.put("/api/defaulter-letters/template/design", json=_design(), headers=h).json()
    assert saved["source"] == "designer" and saved["warnings"] == []
    # parse
    xl = _xlsx(HEAD, ROWS)
    res = client.post("/api/defaulter-letters/parse", headers=h,
                      files={"file": ("s.xlsx", xl)}, data={"min_attendance": "75"}).json()
    assert res["ok"] and res["counts"] == {"total": 3, "included": 2}
    # manual mapping through the API
    m = client.post("/api/defaulter-letters/parse", headers=h, files={"file": ("s.xlsx", xl)},
                    data={"mapping": json.dumps({"student_name": "Student Name"})}).json()
    assert m["rows"][0]["student_name"] == "Asha Kale"
    # preview of one filled letter
    pv = client.post("/api/defaulter-letters/preview", headers=h, json={"row": res["rows"][0]}).json()
    flat = json.dumps(pv, ensure_ascii=False)
    assert "Asha Ramesh Kale" in flat and "59.04" in flat
    # exports: fixed names
    d = client.post("/api/defaulter-letters/export", headers=h, json={"format": "docx", "rows": res["rows"]})
    assert d.status_code == 200 and 'filename="defaulter_letters.docx"' in d.headers["content-disposition"]
    p = client.post("/api/defaulter-letters/export", headers=h, json={"format": "pdf", "rows": res["rows"]})
    assert p.status_code == 200 and 'filename="defaulter_letters.pdf"' in p.headers["content-disposition"]
    with pdfplumber.open(io.BytesIO(p.content)) as f:
        assert len(f.pages) == 1 + 2          # blank template + the two defaulters
    # validation
    none = [dict(r, included=False) for r in res["rows"]]
    assert client.post("/api/defaulter-letters/export", headers=h, json={"format": "pdf", "rows": none}).status_code == 422
    assert client.post("/api/defaulter-letters/export", headers=h, json={"format": "zip", "rows": res["rows"]}).status_code == 422
    assert client.post("/api/defaulter-letters/parse", headers=h, files={"file": ("a.xlsx", b"junk")}).status_code == 422


def test_api_upload_template_download_reset_and_isolation():
    h, other = _auth(), _auth()
    up = client.post("/api/defaulter-letters/template/upload", headers=h,
                     files={"file": ("mine.docx", dl.build_template_docx(_design()))})
    assert up.status_code == 200 and up.json()["source"] == "upload" and up.json()["filename"] == "mine.docx"
    assert client.get("/api/defaulter-letters/template", headers=other).json()["source"] == "default"
    got = client.get("/api/defaulter-letters/template/download", headers=h)
    assert got.status_code == 200 and got.content[:2] == b"PK"
    assert client.post("/api/defaulter-letters/template/upload", headers=h,
                       files={"file": ("old.doc", b"x")}).status_code == 415
    assert client.post("/api/defaulter-letters/template/upload", headers=h,
                       files={"file": ("bad.docx", b"not a zip")}).status_code == 422
    assert client.delete("/api/defaulter-letters/template", headers=h).json()["source"] == "default"


def test_requires_login():
    assert client.get("/api/defaulter-letters/template").status_code in (401, 403)
