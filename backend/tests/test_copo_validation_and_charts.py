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


def test_excel_export_is_a_formatted_multi_sheet_workbook():
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10)]
    body = _request(qs).model_dump()
    body["report_header"] = {"collegeName": "Test College", "department": "Dept of X"}
    r = client.post("/api/copo/export-excel", json=body)
    assert r.status_code == 200, r.text
    wb = openpyxl.load_workbook(io.BytesIO(r.content))
    names = wb.sheetnames
    assert names[:2] == ["MASTER", "Roll Call"] and names[-3:] == ["Final CO Attainment", "CO-PO Matrix", "Rules"]
    assert {"ISE 1-A B C", "MSE-A B C", "Direct CO Attainment", "Indirect Course Exit Survey"} <= set(names)
    assert wb["MASTER"]["A1"].value == "Test College"           # header text comes from the request, not code


def test_every_table_cell_has_a_border_and_headers_have_a_fill():
    """The look of the faculty workbook: bordered tables (merged cells too) and a header fill."""
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10)]
    wb = openpyxl.load_workbook(io.BytesIO(client.post("/api/copo/export-excel", json=_request(qs).model_dump()).content))
    # openpyxl does not give styles to merged cells when it reads a file back, so read the XML:
    # every cell of the merged course-detail and CO-statement rows must carry a style (the border)
    import re, zipfile
    z = zipfile.ZipFile(io.BytesIO(client.post("/api/copo/export-excel", json=_request(qs).model_dump()).content))
    wbxml = z.read("xl/workbook.xml").decode()
    idx = [m.group(1) for m in re.finditer(r'<sheet [^>]*name="([^"]+)"', wbxml)].index("MASTER") + 1
    xml = z.read(f"xl/worksheets/sheet{idx}.xml").decode()
    for ref in ("C4", "E4", "C12", "O12"):
        m = re.search(rf'<c r="{ref}"([^>]*)>', xml)
        assert m and 's="' in m.group(1) and 's="0"' not in m.group(1), ref
    for name, cell in (("Final CO Attainment", "B9"), ("Direct CO Attainment", "B7"), ("CO-PO Matrix", "A7")):
        c = wb[name][cell]
        assert c.border.left.style == "thin" and c.border.bottom.style == "thin" and c.font.b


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
    ws = wb["MASTER"]
    assert ws["A1"].value == "ABC Institute" and ws["A2"].value == "Dept of Physics"
    cells = [c.value for row in ws.iter_rows() for c in row if c.value]
    joined = " ".join(str(c) for c in cells)                  # the names sit side by side in one merged line
    assert "Dr. H. O. D." in joined and "Prof. I. Nstructor" in joined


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


def test_excel_shows_maximum_marks_and_rules():
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=12),
          QuestionConfig(question_id="Q2", co_tag="CO2", max_marks=8)]
    body = _request(qs).model_dump()
    wb = openpyxl.load_workbook(io.BytesIO(client.post("/api/copo/export-excel", json=body).content))
    mse = wb["MSE-A B C"]
    maxes = [c.value for row in mse.iter_rows(min_row=10, max_row=10) for c in row if isinstance(c.value, (int, float))]
    assert maxes == [12, 8]
    assert wb["ISE 1-A B C"]["E11"].value == 10
    rules = " ".join(str(c.value) for row in wb["Rules"].iter_rows() for c in row if c.value is not None)
    assert "Pass mark" in rules and "Target attainment" in rules


def test_excel_has_everything_the_faculty_workbook_has():
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=12, text="Define normalization with an example."),
          QuestionConfig(question_id="Q2", co_tag="CO2", max_marks=8)]
    body = _request(qs).model_dump()
    body["co_descriptions"] = ["CO1: Define basic functions of DBMS.", "CO2: Apply normalization."]
    body["roster"] = [{"sr_no": 1, "roll_no": "R1", "name": "Asha Patil", "prn": "2223001104"}]
    body["report_header"] = {"collegeName": "Test College", "expert1": "Expert One", "expert2": "Expert Two",
                             "facultyName": "Fac Ulty", "className": "TYCSE"}
    wb = openpyxl.load_workbook(io.BytesIO(client.post("/api/copo/export-excel", json=body).content))

    def text(name):
        return " | ".join(str(c.value) for row in wb[name].iter_rows() for c in row if c.value not in (None, ""))

    master = text("MASTER")
    assert "Define basic functions of DBMS." in master and "Apply normalization." in master
    assert "TYCSE" in master and "Avg" in master and "Expert One" in master and "Expert Two" in master
    roll = text("Roll Call")
    assert "Asha Patil" in roll and "2223001104" in roll
    mse = text("MSE-A B C")
    assert "Define normalization with an example." in mse
    assert "% of Students attampted" in mse and "Attainment Level" in mse and "Average Attainment" in mse
    assert "student score more than average marks for CO" in text("ISE 1-A B C")
    assert "Strongly Agree (3)" in text("Indirect Course Exit Survey")
    final = text("Final CO Attainment")
    assert "Course Outcome Attainment  =" in final and "Target Attainment =" in final
    assert "Direct Attainment - PO" in text("CO-PO Matrix")


def test_every_calculated_cell_is_a_live_formula_and_matches_the_app():
    from tests.xl_recalc import recalculated
    from app.services.copo_calculator import CopoCalculator
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10), QuestionConfig(question_id="Q2", co_tag="CO2", max_marks=10)]
    req = _request(qs)
    body = req.model_dump()
    content = client.post("/api/copo/export-excel", json=body).content
    wb_f = openpyxl.load_workbook(io.BytesIO(content))               # formulas as written
    for sheet in ("Final CO Attainment", "MSE-A B C", "ISE 1-A B C", "Direct CO Attainment", "Indirect Course Exit Survey"):
        formulas = [c.value for row in wb_f[sheet].iter_rows() for c in row if isinstance(c.value, str) and c.value.startswith("=")]
        assert formulas, f"{sheet} has no formulas"
    po = [c.value for row in wb_f["CO-PO Matrix"].iter_rows() for c in row if isinstance(c.value, str) and "SUMPRODUCT" in c.value]
    assert po, "PO attainment must be a SUMPRODUCT formula"

    calc = CopoCalculator.calculate_report(req)
    wb = recalculated(content)
    rows = {r[1]: r for r in wb["Final CO Attainment"].iter_rows(values_only=True) if r[1] in ("CO1", "CO2")}
    for b in calc.co_attainments:
        assert abs(rows[b.co_id][4] - b.final_attainment) < 1e-9
    mx = wb["CO-PO Matrix"]
    po_row = [r for r in mx.iter_rows(values_only=True) if r[0] is None and r[1] is not None and isinstance(r[1], (int, float, str)) and r[1] != "PO1"][-1]
    for j, p in enumerate(calc.po_attainments):
        if p.po_attainment is not None:
            assert abs(po_row[1 + j] - p.po_attainment) < 1e-9

    # change a rule inside the workbook: the results follow (pass mark 100% -> nobody passes)
    wb2 = openpyxl.load_workbook(io.BytesIO(content))
    ws = wb2["Rules"]
    for row in ws.iter_rows(min_col=1, max_col=1):
        if str(row[0].value or "").startswith("Pass mark (%"):
            ws.cell(row[0].row, 2).value = 100
    buf = io.BytesIO()
    wb2.save(buf)
    wb3 = recalculated(buf.getvalue())
    ise = wb3["ISE 1-A B C"]
    pct = [r for r in ise.iter_rows(values_only=True) if r[0] and str(r[0]).startswith("No. of Students score more than 100")]
    assert pct, "the label follows the rule cell"
    assert not [c.value for w in wb3 for row in w.iter_rows() for c in row if isinstance(c.value, str) and c.value.startswith("#")]


def test_matrix_average_is_over_the_mapped_cells_only():
    """PSO2 mapped as 3 and 1 with CO3 blank -> average of the numbers present; unmapped column -> 0 (shown as '-')."""
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10)]
    req = _request(qs)
    req.master.co_ids = ["CO1", "CO2", "CO3", "CO4", "CO5"]
    req.matrix.matrix = [[0] * 14 for _ in range(5)]
    for r in range(4):
        req.matrix.matrix[r][13] = 3
    rep = CopoCalculator.calculate_report(req)
    pso2 = [p for p in rep.po_attainments if p.po_name == "PSO2"][0]
    assert pso2.correlation_sum == 12 and pso2.average_correlation == 3.0      # 12 / 4, not 12 / 5
    po1 = [p for p in rep.po_attainments if p.po_name == "PO1"][0]
    assert po1.average_correlation == 0.0


def test_export_looks_like_the_faculty_template():
    """Fonts, sizes, borders, merges and fixed wording come from the faculty workbook (the template), cell for cell."""
    from app.services.copo_template import load_template
    qs = [QuestionConfig(question_id="Q1", co_tag="CO1", max_marks=10)]
    wb = openpyxl.load_workbook(io.BytesIO(client.post("/api/copo/export-excel", json=_request(qs).model_dump()).content))
    tpl = load_template()
    for sheet, cell in (("Direct CO Attainment", "B7"), ("Final CO Attainment", "E9"), ("CO-PO Matrix", "B7"),
                        ("MASTER", "A4"), ("Roll Call", "C6"), ("ISE 1-A B C", "A7"), ("MSE-A B C", "E8")):
        a, b = wb[sheet][cell], tpl[sheet][cell]
        assert (a.font.name, a.font.sz, a.font.b) == (b.font.name, b.font.sz, b.font.b), (sheet, cell)
        assert a.border.left.style == b.border.left.style and a.alignment.horizontal == b.alignment.horizontal, (sheet, cell)
        assert a.value == b.value, (sheet, cell)                 # fixed wording is the template's
    assert wb["Final CO Attainment"].column_dimensions["E"].width == tpl["Final CO Attainment"].column_dimensions["E"].width


def test_template_holds_no_student_college_or_faculty_data():
    import re
    from app.services.copo_template import load_template
    for ws in load_template():
        for row in ws.iter_rows():
            for c in row:
                assert not (isinstance(c.value, str) and re.search(r"K\.?I\.?T|Kolhapur|Jadhav|Pandhare|Powar|UCSC|TYCSE", c.value, re.I)), (ws.title, c.coordinate)
        assert ws.max_row < 40            # one sample row per repeated block, no students
