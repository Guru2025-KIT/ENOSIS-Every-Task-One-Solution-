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
