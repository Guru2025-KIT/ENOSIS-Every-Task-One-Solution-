import io
from decimal import Decimal, ROUND_HALF_UP


def round_half_up(value: float, places: int = 2) -> float:
    """Round like Excel (half away from zero on the 15-digit decimal value)."""
    q = Decimal(1).scaleb(-places)
    return float(Decimal(f"{float(value):.15g}").quantize(q, rounding=ROUND_HALF_UP))


import csv
import openpyxl
from typing import Dict, List, Optional, Tuple, Any
from app.schemas.copo import (
    CopoCalculationRequest,
    CopoAttainmentReport,
    ExamKpiStats,
    QuestionStatItem,
    CoAttainmentBreakdown,
    PoAttainmentItem,
    IseExamData,
    QuestionWiseExamData,
    ExitSurveyData,
    CourseMaster,
    CopoMatrix,
    QuestionConfig,
)

PO_COLUMN_NAMES = [
    "PO1", "PO2", "PO3", "PO4", "PO5", "PO6",
    "PO7", "PO8", "PO9", "PO10", "PO11", "PO12",
    "PSO1", "PSO2"
]

class CopoCalculator:
    """
    Implements the exact 8-stage DBE CO-PO Attainment Workbook calculations:
    1. Master Sheet (5 COs, 14 PO/PSO Matrix, Target level)
    2. Roll Call student count
    3. ISE 1 & ISE 2 (out of 10, thresholds >=50% and >=55%, 40/60/80 level bucketing)
    4. MSE & ESE (question-wise max marks, CO tags, per-question level, average per CO)
    5. Direct Attainment = average of exams testing each CO
    6. Indirect Attainment = course exit survey weighted average (1-3 scale)
    7. Final CO Attainment = 0.9 * Direct + 0.1 * Indirect (Attained/Not Attained vs target)
    8. PO & PSO Attainment = correlation-weighted average of final CO attainments

    Everything is dynamic: the number of COs, the weight of each exam and the direct/indirect split come
    from the request. This class is the ONE place the numbers are computed; the Excel export and the
    app use its output.
    """

    @staticmethod
    def map_percentage_to_level(
        percentage: float,
        level3_cutoff: float = 80.0,
        level2_cutoff: float = 60.0,
        level1_cutoff: float = 40.0,
    ) -> Tuple[int, str]:
        """
        Percentage of students who reached the pass mark -> attainment level.
        The cut-offs are the top of the lower band (bands 81-100 / 61-80 / 40-60 -> 80 / 60 / 40):
        3 = more than level3_cutoff %   (81-100)
        2 = more than level2_cutoff %   (61-80)
        1 = level1_cutoff % or more     (40-60)
        0 = below level1_cutoff %
        Using "more than" leaves no gap between bands (60.3% is Level 2), which is how the
        department's own Excel sheet treats such values.
        """
        l3, l2, l1 = int(level3_cutoff), int(level2_cutoff), int(level1_cutoff)
        if percentage > level3_cutoff:
            return 3, f"Level 3: {l3 + 1}-100% students achieved threshold"
        elif percentage > level2_cutoff:
            return 2, f"Level 2: {l2 + 1}-{l3}% students achieved threshold"
        elif percentage >= level1_cutoff:
            return 1, f"Level 1: {l1}-{l2}% students achieved threshold"
        else:
            return 0, f"Level 0: Below {l1}% students achieved threshold"

    @classmethod
    def calculate_single_exam_stats(
        cls,
        scores: List[Optional[float]],
        max_marks: float,
        total_strength: int,
        passing_pct: float = 50.0,
        level3_cutoff: float = 80.0,
        level2_cutoff: float = 60.0,
        level1_cutoff: float = 40.0,
    ) -> ExamKpiStats:
        valid_scores = [s for s in scores if s is not None and s >= 0]
        attempted = len(valid_scores)
        strength = max(total_strength, attempted, 1)
        attempted_pct = round_half_up((attempted * 100.0) / strength, 2)

        # rounded to 10 decimals so 55% of 7 is 3.85 (not 3.8500000000000005) and a mark of 3.85 passes, as in Excel
        thresh_pass = round((passing_pct / 100.0) * max_marks, 10)
        thresh_55 = round(0.55 * max_marks, 10)

        c_pass = sum(1 for s in valid_scores if s >= thresh_pass)
        c55 = sum(1 for s in valid_scores if s >= thresh_55)

        pct_pass = round_half_up((c_pass * 100.0) / attempted, 2) if attempted > 0 else 0.0
        pct_55 = round_half_up((c55 * 100.0) / attempted, 2) if attempted > 0 else 0.0

        level, desc = cls.map_percentage_to_level(
            pct_pass,
            level3_cutoff=level3_cutoff,
            level2_cutoff=level2_cutoff,
            level1_cutoff=level1_cutoff,
        )

        return ExamKpiStats(
            attempted_count=attempted,
            attempted_percentage=attempted_pct,
            scoring_50_count=c_pass,
            scoring_50_percentage=pct_pass,
            scoring_55_count=c55,
            scoring_55_percentage=pct_55,
            attainment_level=level,
            rule_description=desc,
        )

    @staticmethod
    def _co_number(tag: str) -> int:
        digits = "".join(ch for ch in str(tag) if ch.isdigit())
        return int(digits) if digits else 0

    @classmethod
    def resolve_co_ids(cls, req: CopoCalculationRequest) -> List[str]:
        """
        The CO list is dynamic: the master's own list if given, otherwise as many
        COs as the matrix has rows (CO1..COn), never fewer than any CO an exam refers to.
        """
        listed = [c.strip() for c in (req.master.co_ids or []) if str(c).strip()]
        if listed:
            return listed
        n = len(req.matrix.matrix) or 5
        used = [req.ise1.mapped_co, req.ise2.mapped_co, *req.ise1.mapped_cos, *req.ise2.mapped_cos]
        used += [q.co_tag for q in req.mse.questions] + [q.co_tag for q in req.ese.questions]
        used += [r.co_id for r in req.survey.responses]
        n = max([n] + [cls._co_number(t) for t in used if t])
        return [f"CO{i}" for i in range(1, n + 1)]

    @staticmethod
    def exam_weight(master: CourseMaster, exam: str) -> float:
        """Direct attainment is the plain average of the exams, so every exam weighs the same."""
        w = (master.exam_weights or {}).get(exam)
        return 0.0 if (w is not None and float(w) <= 0) else 1.0   # 0 = exam not conducted

    @classmethod
    def _question_exam(
        cls, exam: QuestionWiseExamData, strength: int, pass_pct: float, l3: float, l2: float, l1: float,
    ) -> Tuple[List[QuestionStatItem], Dict[str, float]]:
        """Per-question stats and the per-CO level (average over the CO's questions that have marks)."""
        stats_list: List[QuestionStatItem] = []
        levels: Dict[str, List[int]] = {}
        for q in exam.questions:
            q_scores = [s.scores.get(q.question_id) for s in exam.student_scores]
            stat = cls.calculate_single_exam_stats(q_scores, q.max_marks, strength, pass_pct, l3, l2, l1)
            stats_list.append(QuestionStatItem(
                question_id=q.question_id, co_tag=q.co_tag, max_marks=q.max_marks, stats=stat,
            ))
            if stat.attempted_count > 0 and q.co_tag.strip():   # unattempted or unmapped questions say nothing about a CO
                levels.setdefault(q.co_tag, []).append(stat.attainment_level)
        return stats_list, {co: round_half_up(sum(v) / len(v), 10) for co, v in levels.items() if v}

    @classmethod
    def calculate_report(cls, req: CopoCalculationRequest) -> CopoAttainmentReport:
        strength = max(req.total_strength, 1)
        pass_pct = req.master.passing_threshold_percent
        l3 = req.master.level3_cutoff_percent
        l2 = req.master.level2_cutoff_percent
        l1 = req.master.level1_cutoff_percent
        warnings: List[str] = []

        # Normalize weights
        dw = req.master.direct_weight
        iw = req.master.indirect_weight
        total_w = dw + iw
        if total_w > 0:
            direct_weight = dw / total_w if dw > 1.0 or iw > 1.0 else dw
            indirect_weight = iw / total_w if dw > 1.0 or iw > 1.0 else iw
        else:
            direct_weight, indirect_weight = 0.9, 0.1

        co_list = cls.resolve_co_ids(req)

        # 1/2. ISE 1 & ISE 2 (one mark per student, mapped to one or more COs)
        ise1_stats = cls.calculate_single_exam_stats(
            [s.marks for s in req.ise1.scores], req.ise1.max_marks, strength, pass_pct, l3, l2, l1
        )
        ise2_stats = cls.calculate_single_exam_stats(
            [s.marks for s in req.ise2.scores], req.ise2.max_marks, strength, pass_pct, l3, l2, l1
        )

        # 3/4. MSE & ESE (question-wise)
        mse_q_stats, mse_co_levels = cls._question_exam(req.mse, strength, pass_pct, l3, l2, l1)
        ese_q_stats, ese_co_levels = cls._question_exam(req.ese, strength, pass_pct, l3, l2, l1)

        # 5. Course Exit Survey (Indirect Attainment) per CO - only COs that really have responses
        survey_map: Dict[str, float] = {}
        for resp in req.survey.responses:
            total_resp = resp.strongly_agree_3 + resp.agree_2 + resp.neutral_1
            if total_resp > 0:
                weighted_sum = (resp.strongly_agree_3 * 3) + (resp.agree_2 * 2) + (resp.neutral_1 * 1)
                survey_map[resp.co_id] = round_half_up(weighted_sum / total_resp, 10)

        # 6. Direct (weighted over exams) & Final CO attainment
        weights_used = {e: cls.exam_weight(req.master, e) for e in ("ISE1", "ISE2", "MSE", "ESE")}
        co_breakdowns: List[CoAttainmentBreakdown] = []

        for co in co_list:
            ise1_lvl = (
                ise1_stats.attainment_level
                if (co in req.ise1.mapped_cos or req.ise1.mapped_co == co) and ise1_stats.attempted_count > 0
                else None
            )
            ise2_lvl = (
                ise2_stats.attainment_level
                if (co in req.ise2.mapped_cos or req.ise2.mapped_co == co) and ise2_stats.attempted_count > 0
                else None
            )
            mse_lvl = mse_co_levels.get(co)
            ese_lvl = ese_co_levels.get(co)

            parts = [("ISE1", ise1_lvl), ("ISE2", ise2_lvl), ("MSE", mse_lvl), ("ESE", ese_lvl)]
            parts = [(n, v) for n, v in parts if v is not None and weights_used[n] > 0]
            wsum = sum(weights_used[n] for n, _ in parts)
            has_direct = wsum > 0
            direct = round_half_up(sum(weights_used[n] * v for n, v in parts) / wsum, 10) if has_direct else 0.0

            survey_ok = co in survey_map
            indirect = survey_map.get(co, 0.0)
            if not has_direct:
                final_val = 0.0
                is_att = False
                remark = "No data"
            else:
                if survey_ok:
                    final_val = round_half_up((direct_weight * direct) + (indirect_weight * indirect), 10)
                else:
                    final_val = direct            # no survey collected -> direct only, never a made-up survey score
                is_att = final_val >= req.master.target_attainment
                remark = "Attained" if is_att else "Not Attained"

            co_breakdowns.append(CoAttainmentBreakdown(
                co_id=co,
                ise1_level=ise1_lvl,
                ise2_level=ise2_lvl,
                mse_level=mse_lvl,
                ese_level=ese_lvl,
                direct_attainment=direct,
                indirect_attainment=indirect,
                final_attainment=final_val,
                is_attained=is_att,
                remark=remark,
                survey_collected=survey_ok,
                has_direct_data=has_direct,
                gap=round_half_up(final_val - req.master.target_attainment, 10) if has_direct else 0.0,
                exams_used=[n for n, _ in parts],
            ))
            if not has_direct:
                warnings.append(f"{co}: no exam marks are mapped to this CO yet, so it is left out of the averages.")
            elif not survey_ok:
                warnings.append(f"{co}: no exit-survey responses, final attainment is the direct attainment only.")

        with_data = [b for b in co_breakdowns if b.has_direct_data]
        overall_course = round_half_up(sum(b.final_attainment for b in with_data) / len(with_data), 10) if with_data else 0.0

        # 7. PO & PSO Attainment - matrix rows follow the CO list, columns are PO1..PO12, PSO1, PSO2
        po_items: List[PoAttainmentItem] = []
        matrix_data = req.matrix.matrix
        n_co = max(len(co_list), 1)

        for col_idx, po_name in enumerate(PO_COLUMN_NAMES):
            col_correlations = []
            for row_idx in range(len(co_list)):
                if row_idx < len(matrix_data) and col_idx < len(matrix_data[row_idx]):
                    col_correlations.append(max(0, matrix_data[row_idx][col_idx]))
                else:
                    col_correlations.append(0)

            corr_sum = sum(col_correlations)
            mapped = sum(1 for c in col_correlations if c > 0)      # average of the numbers present, not of all COs
            avg_corr = round_half_up(corr_sum / mapped, 2) if mapped else 0.0

            usable = [(c, b.final_attainment) for c, b in zip(col_correlations, co_breakdowns) if c > 0 and b.has_direct_data]
            usable_sum = sum(c for c, _ in usable)
            po_attainment = round_half_up(sum(c * f for c, f in usable) / usable_sum, 10) if usable_sum > 0 else None

            po_items.append(PoAttainmentItem(
                po_name=po_name,
                correlation_sum=corr_sum,
                average_correlation=avg_corr,
                po_attainment=po_attainment,
            ))

        if not any(any(v > 0 for v in row) for row in matrix_data):
            warnings.append("The CO-PO matrix is empty, so no PO/PSO attainment can be calculated.")

        return CopoAttainmentReport(
            master=req.master,
            matrix=req.matrix,
            total_strength=strength,
            ise1_stats=ise1_stats,
            ise2_stats=ise2_stats,
            mse_question_stats=mse_q_stats,
            ese_question_stats=ese_q_stats,
            mse_co_levels=mse_co_levels,
            ese_co_levels=ese_co_levels,
            co_attainments=co_breakdowns,
            overall_course_attainment=overall_course,
            po_attainments=po_items,
            co_ids=co_list,
            exam_weights_used=weights_used,
            direct_weight_used=round_half_up(direct_weight, 10),
            indirect_weight_used=round_half_up(indirect_weight, 10),
            warnings=warnings,
        )

    # ─── SPREADSHEET PARSING UTILITIES ────────────────────────────────────────

    @classmethod
    def parse_marks_file(
        cls,
        file_bytes: bytes,
        filename: str,
    ) -> List[Dict[str, Any]]:
        """
        Parses an uploaded .xlsx, .xls, or .csv file.
        Automatically locates columns for:
        - Roll No / PRN
        - Name (optional)
        - Marks (for single-mark exams like ISE)
        - Or Question marks (Q1, Q2, etc. for MSE/ESE)
        Returns standardized list of rows.
        """
        rows: List[List[Any]] = []

        if filename.lower().endswith(".csv"):
            text = file_bytes.decode("utf-8", errors="ignore")
            reader = csv.reader(io.StringIO(text))
            rows = [list(r) for r in reader if any(cell.strip() for cell in r)]
        else:
            # Excel workbook
            wb = openpyxl.load_workbook(io.BytesIO(file_bytes), data_only=True)
            sheet = wb.active
            for row in sheet.iter_rows(values_only=True):
                if any(v is not None for v in row):
                    rows.append([str(v).strip() if v is not None else "" for v in row])

        if not rows:
            return []

        # Find header row
        header_row_idx = 0
        roll_col_idx = -1
        name_col_idx = -1
        mark_col_idx = -1
        question_cols: Dict[str, int] = {}

        for idx, row in enumerate(rows[:5]):
            lowered = [str(c).lower().strip() for c in row]
            for c_idx, val in enumerate(lowered):
                if any(k in val for k in ["roll", "rollno", "roll_no", "roll no", "r.no", "prn"]):
                    roll_col_idx = c_idx
                elif any(k in val for k in ["name", "student name", "student_name"]):
                    name_col_idx = c_idx
                elif any(k in val for k in ["marks", "mark", "total", "score", "ise"]):
                    mark_col_idx = c_idx
                elif val.startswith("q") and (len(val) <= 4 or "question" in val):
                    question_cols[row[c_idx].strip()] = c_idx

            if roll_col_idx != -1:
                header_row_idx = idx
                break

        if roll_col_idx == -1:
            # Fallback: assume column 0 or 1 is Roll No
            roll_col_idx = 1 if len(rows[0]) > 1 and rows[0][0].isdigit() else 0
            if len(rows[0]) > 2:
                name_col_idx = 1
                mark_col_idx = 2

        results = []
        for r_idx in range(header_row_idx + 1, len(rows)):
            row = rows[r_idx]
            if roll_col_idx >= len(row):
                continue
            roll = str(row[roll_col_idx]).strip()
            if not roll or roll.lower() in ["roll no", "prn", "sr.no", "total", "average"]:
                continue

            name = str(row[name_col_idx]).strip() if name_col_idx != -1 and name_col_idx < len(row) else ""
            mark_val = None
            if mark_col_idx != -1 and mark_col_idx < len(row):
                raw = str(row[mark_col_idx]).strip()
                try:
                    mark_val = float(raw)
                except ValueError:
                    mark_val = None

            q_scores: Dict[str, Optional[float]] = {}
            for q_name, q_idx in question_cols.items():
                if q_idx < len(row):
                    raw_q = str(row[q_idx]).strip()
                    try:
                        q_scores[q_name] = float(raw_q)
                    except ValueError:
                        q_scores[q_name] = None

            results.append({
                "roll_no": roll,
                "name": name,
                "marks": mark_val,
                "question_scores": q_scores,
            })

        return results
