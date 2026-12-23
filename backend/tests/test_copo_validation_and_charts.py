import io
import openpyxl
from fastapi.testclient import TestClient

from app.main import app
from app.services.copo_calculator import CopoCalculator
from app.schemas.copo import (
    CourseMaster, CopoMatrix, IseExamData, StudentIseScore, QuestionWiseExamData,
    QuestionConfig, StudentQuestionScore, ExitSurveyData, ExitSurveyCoData,
    CopoCalculationRequest,
)

client = TestClient(app)


def _request(mse_questions, with_survey=True):
    master = CourseMaster(course_code="CS999", course_name="Demo", target_attainment=2.0, co_ids=["CO1", "CO2"])
    matrix = CopoMatrix(matrix=[[3] * 14, [2] * 14])
    roll = [f"R{i}" for i in range(1, 11)]
    ise1 = IseExamData(exam_type="ISE1", max_marks=10, mapped_co="CO1", mapped_cos=["CO1"],
                       scores=[StudentIseScore(roll_no=r, marks=8.0) for r in roll])
    ise2 = IseExamData(exam_type="ISE2", max_marks=10, mapped_co="", mapped_cos=[], scores=[])
    mse = QuestionWiseExamData(
        exam_type="MSE", questions=mse_questions,
        student_scores=[StudentQuestionScore(roll_no=r, scores={q.question_id: 9.0 for q in mse_questions}) for r in roll])
    ese = QuestionWiseExamData(exam_type="ESE", questions=[], student_scores=[])
    survey = ExitSurveyData(responses=[
        ExitSurveyCoData(co_id="CO1", strongly_agree_3=5, agree_2=3, neutral_1=2),
        ExitSurveyCoData(co_id="CO2", strongly_agree_3=4, agree_2=4, neutral_1=2),
    ]) if with_survey else ExitSurveyData(responses=[])
    return CopoCalculationRequest(master=master, matrix=matrix, total_strength=10,
                                  ise1=ise1, ise2=ise2, mse=mse, ese=ese, survey=survey)


def test_unmapped_question_counts_for_no_co():
    qs = [QuestionConfig(question_id="Q1", co_tag="CO2", max_marks=10),
          QuestionConfig(question_id="Q2", co_tag="", max_marks=10)]
    rep = CopoCalculator.calculate_report(_request(qs))
    assert list(rep.mse_co_levels.keys()) == ["CO2"]


def test_mse_cos_are_averaged_per_co():
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10),
          QuestionConfig(question_id="Q2", co_tag="CO1", max_marks=10)]
    rep = CopoCalculator.calculate_report(_request(qs))
    assert "CO1" in rep.mse_co_levels and "CO2" not in rep.mse_co_levels


def test_excel_export_contains_charts():
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10),
          QuestionConfig(question_id="Q2", co_tag="CO2", max_marks=10)]
    body = _request(qs).model_dump()
    r = client.post("/api/copo/export-excel", json=body)
    assert r.status_code == 200, r.text
    wb = openpyxl.load_workbook(io.BytesIO(r.content))
    assert len(wb["Final CO Attainment"]._charts) == 1
    assert len(wb["PO-PSO Attainment"]._charts) == 1


def test_excel_export_is_a_formatted_multi_sheet_workbook():
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10)]
    body = _request(qs).model_dump()
    body["report_header"] = {"collegeName": "Test College", "department": "Dept of X"}
    r = client.post("/api/copo/export-excel", json=body)
    assert r.status_code == 200, r.text
    wb = openpyxl.load_workbook(io.BytesIO(r.content))
    assert wb.sheetnames == ["Summary", "Direct Attainment", "Exam Details", "Exit Survey", "Final CO Attainment",
                             "CO-PO Matrix", "PO-PSO Attainment", "Student Marks"]
    assert wb["Summary"]["A1"].value == "Test College"          # header text comes from the request, not code
    assert wb["Student Marks"].freeze_panes is not None


def test_excel_report_has_no_hardcoded_college_and_uses_the_given_details():
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10)]
    body = _request(qs).model_dump()
    # no details given -> no college text at all
    wb = openpyxl.load_workbook(io.BytesIO(client.post("/api/copo/export-excel", json=body).content))
    texts = " ".join(str(c.value) for ws in wb for row in ws.iter_rows() for c in row if c.value)
    assert "KIT" not in texts.upper().replace("KITS", "") and "Kolhapur" not in texts
    # details given -> printed + signatures
    body["report_header"] = {"collegeName": "ABC Institute", "department": "Dept of Physics",
                             "hodName": "Dr. H. O. D.", "instructorName": "Prof. I. Nstructor"}
    wb = openpyxl.load_workbook(io.BytesIO(client.post("/api/copo/export-excel", json=body).content))
    ws = wb["Summary"]
    assert ws["A1"].value == "ABC Institute" and ws["A2"].value == "Dept of Physics"
    cells = [c.value for row in ws.iter_rows() for c in row if c.value]
    assert "Dr. H. O. D." in cells and "Prof. I. Nstructor" in cells


def test_final_co_chart_has_one_coloured_series_per_co():
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10),
          QuestionConfig(question_id="Q2", co_tag="CO2", max_marks=10)]
    r = client.post("/api/copo/export-excel", json=_request(qs).model_dump())
    wb = openpyxl.load_workbook(io.BytesIO(r.content))
    ch = wb["Final CO Attainment"]._charts[0]
    n_series = len(ch.series)
    assert n_series >= 2   # one bar series per CO (own colour + legend entry)
    colors = {str(s.graphicalProperties.solidFill.srgbClr) for s in ch.series if s.graphicalProperties and s.graphicalProperties.solidFill}
    assert len(colors) == n_series


def test_no_college_specific_text_in_the_copo_module_sources():
    import pathlib, re
    root = pathlib.Path(__file__).resolve().parents[2]
    files = list((root / "frontend/lib/features/copo").rglob("*.dart")) + \
            list((root / "frontend/lib/features/dashboard").rglob("*.dart")) + \
            list((root / "backend/app/services").glob("*copo*.py")) + [root / "backend/app/api/routes/copo.py"]
    bad = []
    for f in files:
        for i, line in enumerate(f.read_text(encoding="utf-8").splitlines(), 1):
            if re.search(r"\bKITS?\b|K\.I\.T|Kolhapur", line):
                bad.append(f"{f.name}:{i}")
    assert not bad, bad


def test_excel_summary_shows_maximum_marks_and_course_total():
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=12),
          QuestionConfig(question_id="Q2", co_tag="CO2", max_marks=8)]
    body = _request(qs).model_dump()
    wb = openpyxl.load_workbook(io.BytesIO(client.post("/api/copo/export-excel", json=body).content))
    texts = " ".join(str(c.value) for row in wb["Summary"].iter_rows() for c in row if c.value)
    assert "Maximum marks:" in texts and "MSE /20" in texts and "ISE 1 /10" in texts
    assert "Course total /" in texts
