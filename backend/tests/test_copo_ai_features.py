"""CO-PO AI helpers: screenshot reader and non-attainment analysis (Gemini is mocked - no network)."""
import io
import json
import uuid

import openpyxl
import pytest
from fastapi.testclient import TestClient

from app.core.config import settings
from app.core.security import create_access_token, hash_password
from app.db.base import SessionLocal
from app.main import app
from app.models.user import User, UserRole
from app.schemas.copo import QuestionConfig
from app.services import copo_nonattainment as na
from app.services import copo_screenshot as shot
from app.services import llm_client as gemini
from tests.test_copo_validation_and_charts import _request

client = TestClient(app)


def _auth():
    db = SessionLocal()
    u = User(email=f"{uuid.uuid4().hex[:8]}@t.test", full_name="Fac", hashed_password=hash_password("x12345678"),
             role=UserRole.FACULTY)
    db.add(u); db.commit(); db.refresh(u)
    h = {"Authorization": f"Bearer {create_access_token(u.id)}"}
    db.close()
    return h


@pytest.fixture
def key(monkeypatch):
    monkeypatch.setattr(settings, "GROQ_API_KEY", "test-key")
    monkeypatch.setattr(settings, "GEMINI_API_KEY", "")


# ─── screenshot reader ──────────────────────────────────────────────────────

MODEL_ANSWER = {
    "course_code": "UCEPC0501", "course_title": "Water Supply Engineering",
    "course_outcomes": [
        {"co": "CO1", "statement": "CO1 Explain the different water demands.", "bloom": "L2"},
        {"co": "CO2", "statement": "Identify the requirements of water abstraction.", "bloom": "L3"},
        {"co": "CO3", "statement": "Explain the mechanism of processes.", "bloom": "L5"},
        {"co": "CO4", "statement": "Design the water abstraction.", "bloom": "L6"},
    ],
    "matrix": [
        {"co": "CO1", "values": {"PO1": 2, "PO2": 0, "PO3": 1, "PO11": "-", "PSO1": "-", "PSO2": "-"}},
        {"co": "CO2", "values": {"PO1": "2", "PO2": 0}},
        {"co": "CO3", "values": {"PO1": 0}},
        {"co": "CO4", "values": {"PO1": 2, "PO4": 2, "PSO2": 1, "PSO3": 3}},
    ],
}


def test_model_answer_becomes_cos_and_a_14_column_matrix():
    out = shot.normalise(MODEL_ANSWER)
    assert [c["co"] for c in out["cos"]] == ["CO1", "CO2", "CO3", "CO4"]
    assert out["cos"][0]["statement"] == "Explain the different water demands."   # "CO1" prefix removed
    assert all(len(r) == 14 for r in out["matrix"]) and len(out["matrix"]) == 4
    assert out["matrix"][0][:3] == [2, 0, 1] and out["matrix"][1][0] == 2
    assert out["matrix"][3][3] == 2 and out["matrix"][3][13] == 1                  # PO4 and PSO2
    assert any("PSO3" in w for w in out["warnings"])


def test_missing_rows_are_reported_not_invented():
    out = shot.normalise({"course_outcomes": [{"co": "CO1", "statement": "x"}, {"co": "CO2", "statement": ""}], "matrix": []})
    assert out["matrix"] == [[0] * 14, [0] * 14]
    assert any("CO2" in w and "statement" in w for w in out["warnings"])
    with pytest.raises(gemini.LlmError):
        shot.normalise({"course_outcomes": [], "matrix": []})


def test_screenshot_endpoint(monkeypatch, key):
    h = _auth()
    monkeypatch.setattr(gemini, "generate", lambda *a, **k: (json.dumps(MODEL_ANSWER), []))
    png = b"\x89PNG\r\n\x1a\n" + b"0" * 50
    r = client.post("/api/copo/parse-screenshot", headers=h, files={"file": ("a.png", png, "image/png")})
    assert r.status_code == 200 and len(r.json()["cos"]) == 4
    again = client.post("/api/copo/parse-screenshot", headers=h,      # the app sends 'octet-stream': type is read from the bytes
                        files={"file": ("a.png", png, "application/octet-stream")})
    assert again.status_code == 200
    bad = client.post("/api/copo/parse-screenshot", headers=h, files={"file": ("a.txt", b"x", "text/plain")})
    assert bad.status_code == 422


def test_screenshot_endpoint_without_key_explains(monkeypatch):
    monkeypatch.setattr(settings, "GEMINI_API_KEY", "")
    monkeypatch.setattr(settings, "GROQ_API_KEY", "")
    monkeypatch.setattr(shot, "ocr_available", lambda: False)
    r = client.post("/api/copo/parse-screenshot", headers=_auth(), files={"file": ("a.png", b"x", "image/png")})
    assert r.status_code == 503 and "GROQ_API_KEY" in r.json()["detail"]
    assert client.get("/api/copo/ai-status", headers=_auth()).json()["configured"] is False


# ─── non-attainment analysis ────────────────────────────────────────────────

def _analysis_request():
    return na.AnalysisRequest(
        institution={"college": "Test College", "department": "Civil", "academic_year": "2025-2026",
                     "course_code": "CE101", "course_name": "Water"},
        target=2.0, pass_mark_percent=50, strength=60, bands={"l3": 81, "l2": 61, "l1": 40},
        co_rows=[
            {"co": "CO1", "statement": "Explain demand", "final": 1.4, "direct": 1.5, "indirect": 0.8,
             "survey_collected": True, "remark": "Not Attained", "ise1_level": 1, "mse_level": 1.0,
             "exams_used": ["ISE1", "MSE"]},
            {"co": "CO2", "statement": "Identify", "final": 2.6, "direct": 2.6, "indirect": 2.6,
             "survey_collected": True, "remark": "Attained", "exams_used": ["MSE"]},
            {"co": "CO3", "statement": "Explain", "final": 0, "remark": "No data"},
        ],
        exams={
            "ISE1": {"conducted": True, "cos": ["CO1"], "passed_pct": 45.0, "attempted_pct": 98.0, "level": 1},
            "MSE": {"conducted": True, "questions": [
                {"id": "Q1", "co": "CO1", "max": 10, "attempted_pct": 60.0, "passed_pct": 30.0, "level": 0},
                {"id": "Q2", "co": "CO2", "max": 10, "attempted_pct": 95.0, "passed_pct": 90.0, "level": 3}]},
        },
        matrix=[[2, 0, 1] + [0] * 11, [3] + [0] * 13, [0] * 14],
        po_attainments=[{"po": "PO1", "attainment": 1.9}],
    )


def test_data_analysis_covers_only_not_attained_cos_and_quotes_the_numbers():
    out = na.data_analysis(_analysis_request())
    assert out["generated_by"] == "data"
    assert [i["co"] for i in out["items"]] == ["CO1"]
    it = out["items"][0]
    blob = json.dumps(it)
    assert "Q1" in blob and "30.0% passed" in blob and "60.0% attempted" in blob     # evidence from the data
    assert any(r["basis"] == "assumption" for r in it["reasons"])                      # assumptions are labelled
    assert all(a["responsible"] and a["timeline"] and a["measurable_outcome"] for a in it["corrective_actions"])
    assert [p["po"] for p in it["affected_pos"]] == ["PO1", "PO3"] and "1.90" in it["affected_pos"][0]["impact"]
    assert any("CO3" in n for n in out["notes"])                                        # no-data CO is mentioned


def test_everything_attained_needs_no_plan():
    req = _analysis_request()
    req.co_rows = [r for r in req.co_rows if r["co"] == "CO2"]
    out = na.analyse(req)
    assert out["items"] == [] and "No corrective action" in " ".join(out["notes"])


def test_without_a_key_the_data_plan_is_returned_and_labelled(monkeypatch):
    monkeypatch.setattr(settings, "GEMINI_API_KEY", "")
    monkeypatch.setattr(settings, "GROQ_API_KEY", "")
    out = na.analyse(_analysis_request())
    assert out["generated_by"] == "data" and any("not set up" in n for n in out["notes"])


def test_ai_plan_is_merged_and_searched_pos_are_shown(monkeypatch, key):
    calls = []

    def fake(prompt, **kw):
        calls.append(kw)
        if kw.get("search"):
            return "PO1: Engineering knowledge ...\nPSO1: Design water systems", [{"title": "Dept", "url": "https://x.example"}]
        ai = {"summary": "CO1 is weak.", "pos_psos": [{"id": "PO1", "text": "Engineering knowledge"}],
              "items": [{"co": "CO1",
                         "reasons": [{"text": "Q1 pass rate is 30%", "basis": "evidence", "evidence": "Q1 30.0% passed"},
                                     {"text": "Maybe pace", "basis": "assumption", "evidence": "unverified"}],
                         "corrective_actions": [{"action": "Remedial class", "responsible": "Course faculty",
                                                 "timeline": "Weeks 1-3", "measurable_outcome": "70% pass"}],
                         "preventive_measures": ["Unit tests"],
                         "affected_pos": [{"po": "PO1", "impact": "lower", "measure": "fix CO1"}, {"po": "PO99", "impact": "x"}],
                         "expected_outcome": "CO1 >= 2.0"}]}
        return json.dumps(ai), []

    monkeypatch.setattr(gemini, "generate", fake)
    out = na.analyse(_analysis_request())
    assert out["generated_by"] == "ai" and out["sources"][0]["url"] == "https://x.example"
    it = out["items"][0]
    assert it["corrective_actions"][0]["action"] == "Remedial class"
    assert [p["po"] for p in it["affected_pos"]] == ["PO1"]                 # invented PO99 dropped
    assert it["affected_pos"][0]["correlation"] == 2                          # the strength comes from the matrix
    assert it["final"] == 1.4                                                 # numbers always from the data
    assert out["pos_psos"]["found"][0]["id"] == "PO1"
    assert calls[0].get("search") is True and calls[1].get("json_mode") is True
    # the AI never receives student names (the payload has only aggregates)
    assert out["institution"]["college"] == "Test College"


def test_ai_failure_falls_back_to_the_data_plan(monkeypatch, key):
    def boom(*a, **k):
        raise gemini.LlmError("quota")
    monkeypatch.setattr(gemini, "generate", boom)
    out = na.analyse(_analysis_request())
    assert out["generated_by"] == "data" and out["items"] and any("quota" in n for n in out["notes"])


def test_analysis_endpoint_and_excel_action_plan_sheet(monkeypatch):
    monkeypatch.setattr(settings, "GEMINI_API_KEY", "")
    monkeypatch.setattr(settings, "GROQ_API_KEY", "")
    h = _auth()
    body = _analysis_request().model_dump()
    r = client.post("/api/copo/nonattainment-analysis", headers=h, json=body)
    assert r.status_code == 200 and r.json()["items"][0]["co"] == "CO1"
    assert client.post("/api/copo/nonattainment-analysis", headers=h, json={"co_rows": []}).status_code == 422
    # the plan travels with the Excel export and appears on its own sheet
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10),
          QuestionConfig(question_id="Q2", co_tag="CO2", max_marks=10)]
    req = _request(qs).model_dump()
    req["action_plan"] = r.json()
    x = client.post("/api/copo/export-excel", json=req)
    assert x.status_code == 200, x.text
    wb = openpyxl.load_workbook(io.BytesIO(x.content))
    assert wb.sheetnames[-2:] == ["CO Action Plan", "Rules"]
    ws = wb["CO Action Plan"]
    text = "\n".join(str(c.value) for row in ws.iter_rows() for c in row if c.value)
    assert "Reasons for non-attainment" in text and "Q1" in text and "remedial" in text
    # without a plan the workbook has no such sheet
    del req["action_plan"]
    y = client.post("/api/copo/export-excel", json=req)
    assert "CO Action Plan" not in openpyxl.load_workbook(io.BytesIO(y.content)).sheetnames


# ─── provider order: Groq first, Gemini only as a fallback ──────────────────

def test_groq_is_used_first_and_gemini_only_when_groq_fails(monkeypatch):
    monkeypatch.setattr(settings, "GROQ_API_KEY", "g")
    monkeypatch.setattr(settings, "GEMINI_API_KEY", "m")
    used = []
    monkeypatch.setattr(gemini, "_groq_generate", lambda *a, **k: (used.append("groq"), ("from groq", []))[1])
    monkeypatch.setattr(gemini, "_gemini_generate", lambda *a, **k: (used.append("gemini"), ("from gemini", []))[1])
    assert gemini.generate("hi")[0] == "from groq" and used == ["groq"]

    def failing(*a, **k):
        raise gemini.LlmError("Groq did not answer (rate limit).")
    monkeypatch.setattr(gemini, "_groq_generate", failing)
    assert gemini.generate("hi")[0] == "from gemini"
    monkeypatch.setattr(settings, "GEMINI_API_KEY", "")
    with pytest.raises(gemini.LlmError):
        gemini.generate("hi")
    assert gemini.provider_names() == ["groq"]


def test_groq_picks_vision_model_for_pictures_and_search_model_for_web(monkeypatch):
    import groq

    seen = []

    class Msg:
        content = '{"ok": 1}'
        executed_tools = [type("T", (), {"search_results": type("S", (), {"results": [
            type("R", (), {"url": "https://a.example", "title": "A"})()]})()})()]

    class Resp:
        choices = [type("C", (), {"message": Msg()})()]

    class Fake:
        def __init__(self, **kw):
            self.chat = type("Ch", (), {"completions": type("Co", (), {"create": staticmethod(
                lambda **k: (seen.append(k), Resp())[1])})()})()

    monkeypatch.setattr(groq, "Groq", Fake)
    monkeypatch.setattr(settings, "GROQ_API_KEY", "g")
    monkeypatch.setattr(settings, "GEMINI_API_KEY", "")
    gemini.generate("read", image=(b"x", "image/png"), json_mode=True)
    assert seen[-1]["model"] == settings.GROQ_VISION_MODEL
    assert seen[-1]["messages"][-1]["content"][1]["type"] == "image_url"
    text, sources = gemini.generate("find POs", search=True)
    assert seen[-1]["model"] == settings.GROQ_SEARCH_MODEL and sources == [{"title": "A", "url": "https://a.example"}]
    gemini.generate("write", json_mode=True)
    assert seen[-1]["model"] == settings.GROQ_MODEL and seen[-1]["response_format"] == {"type": "json_object"}


# ─── OCR first, AI fallback ─────────────────────────────────────────────────

def _syllabus_png(spaced=True):
    from PIL import Image, ImageDraw, ImageFont
    import glob
    fonts = glob.glob("/usr/share/fonts/**/DejaVuSans.ttf", recursive=True)
    if not fonts:
        pytest.skip("no font available to draw the test picture")
    font = ImageFont.truetype(fonts[0], 22)
    lines = ["Course Outcomes",
             "CO1 Define basic functions and features of DBMS",
             "CO2 Apply normalization techniques to remove anomalies",
             "CO1 3 2 - - 1 - - - - - - 2 2 -",
             "CO2 3 3 2 - - - - - - - - 1 3 1"]
    img = Image.new("RGB", (1200, 40 * len(lines) + 20), "white")
    d = ImageDraw.Draw(img)
    for i, line in enumerate(lines):
        d.text((20, 15 + 40 * i), line, fill="black", font=font)
    buf = io.BytesIO()
    img.save(buf, "PNG")
    return buf.getvalue()


def test_ocr_is_used_first_and_ai_is_not_called(monkeypatch, key):
    if not shot.ocr_available():
        pytest.skip("tesseract is not installed")
    called = []
    monkeypatch.setattr(gemini, "generate", lambda *a, **k: called.append(1) or (json.dumps(MODEL_ANSWER), []))
    out = shot.read_screenshot(_syllabus_png(), "image/png")
    assert out["method"] == "ocr" and not called
    assert out["matrix"][0][:12] == [3, 2, 0, 0, 1, 0, 0, 0, 0, 0, 0, 2] and out["matrix"][0][12:] == [2, 0]
    assert out["cos"][1]["statement"].startswith("Apply normalization")


def test_ai_fallback_when_ocr_cannot_read(monkeypatch, key):
    monkeypatch.setattr(gemini, "generate", lambda *a, **k: (json.dumps(MODEL_ANSWER), []))
    png = b"\x89PNG\r\n\x1a\n" + b"0" * 50   # not a readable picture: OCR returns nothing
    out = shot.read_screenshot(png, "image/png")
    assert out["method"] == "ai" and len(out["cos"]) == 4


def test_ocr_partial_result_is_kept_when_ai_is_down(monkeypatch, key):
    if not shot.ocr_available():
        pytest.skip("tesseract is not installed")
    monkeypatch.setattr(shot, "ocr_extract", lambda d: ({"course_outcomes": [{"co": "CO1", "statement": "Define things clearly"}],
                                                          "matrix": []}, False))
    def boom(*a, **k):
        raise gemini.LlmError("down")
    monkeypatch.setattr(gemini, "generate", boom)
    out = shot.read_screenshot(b"\x89PNG\r\n\x1a\n" + b"0" * 50, "image/png")
    assert out["method"] == "ocr-partial" and "Only part" in out["warnings"][0]
    with pytest.raises(gemini.LlmError):
        monkeypatch.setattr(shot, "ocr_extract", lambda d: (None, False))
        shot.read_screenshot(b"\x89PNG\r\n\x1a\n" + b"0" * 50, "image/png")
