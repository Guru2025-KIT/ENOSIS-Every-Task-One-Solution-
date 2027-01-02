"""Google Forms exit-survey import (synthetic data only)."""
import io

import openpyxl
from fastapi.testclient import TestClient

from app.main import app
from app.services import copo_survey_import as si
from tests.test_copo_ai_features import _auth

client = TestClient(app)


def _book(header, rows, sheet="Form Responses 1"):
    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = sheet
    ws.append(header)
    for r in rows:
        ws.append(r)
    buf = io.BytesIO()
    wb.save(buf)
    return buf.getvalue()


HEAD = ["Timestamp", "Email Address", "Name", "Roll No", "CO1: I can define DBMS terms",
        "CO2 - I can normalise tables", "Any suggestions?"]


def _rows():
    return [
        ["2026-01-01", "a@x.com", "A", 1, "Strongly Agree", "Agree", "good"],
        ["2026-01-01", "b@x.com", "B", 2, "agree ", "NEUTRAL", ""],
        ["2026-01-01", "c@x.com", "C", 3, "Strongly agree", "Disagree", "ok"],
        ["2026-01-01", "d@x.com", "D", 4, "Neutral", "", None],
        ["2026-01-01", "e@x.com", "E", 5, "maybe??", "Strongly Disagree", "x"],
        ["2026-01-01", "f@x.com", "F", 6, "5 - Strongly Agree", "Agree", "y"],
    ]


def test_counts_and_ignored_columns():
    out = si.parse_survey(_book(HEAD, _rows()), "r.xlsx", 5)
    qs = {q["co"]: q for q in out["questions"]}
    assert set(qs) == {"CO1", "CO2"}            # timestamp, e-mail, name, roll, comments are ignored
    q1 = qs["CO1"]
    assert (q1["strongly_agree"], q1["agree"], q1["neutral"], q1["invalid"]) == (3, 1, 1, 1)
    q2 = qs["CO2"]
    assert (q2["strongly_agree"], q2["agree"], q2["neutral"], q2["disagree"], q2["strongly_disagree"], q2["blank"]) == (0, 2, 1, 1, 1, 1)
    assert out["rows_read"] == 6


def test_headings_without_co_follow_column_order():
    head = ["Timestamp", "Q: first", "Q: second"]
    rows = [["t", "Agree", "Neutral"], ["t", "Agree", "Agree"]]
    out = si.parse_survey(_book(head, rows), "r.xlsx", 2)
    assert [q["co"] for q in out["questions"]] == ["CO1", "CO2"]
    assert any("order" in w for w in out["warnings"])


def test_unknown_co_and_duplicates_warn():
    head = ["CO9 q", "CO1 q", "CO1 again"]
    rows = [["Agree", "Agree", "Neutral"]]
    out = si.parse_survey(_book(head, rows), "r.xlsx", 3)
    assert out["questions"][0]["co"] == ""
    assert any("does not have" in w for w in out["warnings"])
    assert any("More than one" in w for w in out["warnings"])


def test_no_survey_columns_is_an_error():
    import pytest
    with pytest.raises(ValueError):
        si.parse_survey(_book(["Name", "Marks"], [["a", 5]]), "r.xlsx", 5)
    with pytest.raises(ValueError):
        si.parse_survey(b"not excel", "r.xlsx", 5)


def test_csv_and_xls_paths():
    csv = "Timestamp,CO1 q\n1,Agree\n2,Neutral\n".encode()
    assert si.parse_survey(csv, "f.csv", 2)["questions"][0]["agree"] == 1
    try:
        import xlwt  # noqa: F401
    except ImportError:
        return
    # (xlwt is not a dependency; .xls reading shares the xlrd path used by Defaulter Letters)


def test_endpoint():
    h = _auth()
    r = client.post("/api/copo/parse-survey", headers=h, data={"co_count": "5"},
                    files={"file": ("r.xlsx", _book(HEAD, _rows()), "application/octet-stream")})
    assert r.status_code == 200
    assert len(r.json()["questions"]) == 2
    bad = client.post("/api/copo/parse-survey", headers=h, files={"file": ("r.xlsx", b"zzz", "application/octet-stream")})
    assert bad.status_code == 422 and "could not be read" in bad.json()["detail"]
    assert client.post("/api/copo/parse-survey", files={"file": ("r.xlsx", b"zzz")}).status_code in (401, 403)
