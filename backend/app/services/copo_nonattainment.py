"""
CO non-attainment analysis (NBA / OBE / CQI).

For every Course Outcome that is not attained the module produces: reasons (each marked as backed by the
marks data or as an assumption to verify), supporting evidence, corrective actions, preventive measures,
responsible person, timeline, expected measurable outcome and the POs/PSOs that are affected.

Two layers:
1. ``data_analysis``  - rules over the numbers the faculty already entered. Always available, never invents
   anything: every reason carries the figures it is based on.
2. ``analyse``        - when an AI key is set (Groq first, Gemini as fallback), the AI (a) searches the web for the college/department
   POs and PSOs and (b) writes the analysis from the same facts. If the AI is not available or fails,
   the data-based analysis is returned and clearly labelled.

The attainment itself is never recalculated here; it is taken from the report as it is.
"""
from __future__ import annotations

import json
import math
from typing import Any, Dict, List, Optional

from pydantic import BaseModel, Field

from app.services import llm_client as gemini

PO_NAMES = [f"PO{i}" for i in range(1, 13)] + ["PSO1", "PSO2"]

# Standard NBA graduate attributes (used only when the institution's own list cannot be found).
STANDARD_POS = [
    "PO1 Engineering knowledge", "PO2 Problem analysis", "PO3 Design/development of solutions",
    "PO4 Conduct investigations of complex problems", "PO5 Modern tool usage",
    "PO6 The engineer and society", "PO7 Environment and sustainability", "PO8 Ethics",
    "PO9 Individual and team work", "PO10 Communication", "PO11 Project management and finance",
    "PO12 Life-long learning",
]

ATTAINED_WORDS = ("attained",)


class AnalysisRequest(BaseModel):
    institution: Dict[str, str] = Field(default_factory=dict)   # college, department, academic_year, course_code ...
    target: float = 2.0
    pass_mark_percent: float = 50.0
    strength: int = 0
    bands: Dict[str, float] = Field(default_factory=dict)       # l3, l2, l1 minimum % of students
    co_rows: List[Dict[str, Any]] = Field(default_factory=list)
    exams: Dict[str, Any] = Field(default_factory=dict)
    matrix: List[List[int]] = Field(default_factory=list)
    po_attainments: List[Dict[str, Any]] = Field(default_factory=list)


def _f(v: Any, nd: int = 2) -> str:
    try:
        return f"{float(v):.{nd}f}"
    except (TypeError, ValueError):
        return "-"


def _not_attained(row: Dict[str, Any]) -> bool:
    return str(row.get("remark", "")).strip().lower().startswith("not")


# ───────────────────────────── 1. facts + data analysis ─────────────────────

def co_facts(req: AnalysisRequest, row: Dict[str, Any]) -> Dict[str, Any]:
    """Every number that can explain why one CO is not attained."""
    co = row.get("co")
    exam_levels: Dict[str, Any] = {}
    for key, name in (("ise1_level", "ISE1"), ("ise2_level", "ISE2"), ("mse_level", "MSE"), ("ese_level", "ESE")):
        if row.get(key) is not None:
            exam_levels[name] = row[key]
    questions: List[Dict[str, Any]] = []
    for ex in ("MSE", "ESE"):
        for q in (req.exams.get(ex, {}) or {}).get("questions", []) or []:
            if q.get("co") == co:
                questions.append({**q, "exam": ex})
    ise_info = {}
    for ex in ("ISE1", "ISE2"):
        e = req.exams.get(ex) or {}
        if e.get("conducted", True) and co in (e.get("cos") or []):
            ise_info[ex] = {"passed_pct": e.get("passed_pct"), "attempted_pct": e.get("attempted_pct"),
                            "level": e.get("level")}
    return {
        "co": co,
        "statement": row.get("statement", ""),
        "final": row.get("final"),
        "direct": row.get("direct"),
        "indirect": row.get("indirect"),
        "survey_collected": row.get("survey_collected", True),
        "target": req.target,
        "gap": round(float(row.get("final") or 0) - req.target, 2),
        "exam_levels": exam_levels,
        "exams_used": row.get("exams_used", []),
        "questions": questions,
        "ise": ise_info,
    }


def _weak_questions(facts: Dict[str, Any]) -> List[Dict[str, Any]]:
    return sorted([q for q in facts["questions"] if (q.get("level") or 0) <= 1],
                  key=lambda q: float(q.get("passed_pct") or 0))


def _low_attempt(facts: Dict[str, Any]) -> List[Dict[str, Any]]:
    return [q for q in facts["questions"] if float(q.get("attempted_pct") or 100) < 75]


def _affected_pos(req: AnalysisRequest, co_index: int, co: str) -> List[Dict[str, Any]]:
    out: List[Dict[str, Any]] = []
    if co_index >= len(req.matrix):
        return out
    att = {str(p.get("po")): p.get("attainment") for p in req.po_attainments}
    for j, v in enumerate(req.matrix[co_index][:len(PO_NAMES)]):
        if v and v > 0:
            po = PO_NAMES[j]
            a = att.get(po)
            now = f" (this course gives {po} an attainment of {_f(a)})" if a is not None else ""
            out.append({
                "po": po, "correlation": int(v),
                "impact": f"{po} is mapped to {co} with strength {int(v)}/3, so low {co} attainment pulls {po} down{now}.",
                "measure": f"Raising {co} to the target lifts {po}; track {po} again after the next cycle.",
            })
    return out


def data_item(req: AnalysisRequest, row: Dict[str, Any], co_index: int) -> Dict[str, Any]:
    f = co_facts(req, row)
    co, tgt, pm = f["co"], req.target, req.pass_mark_percent
    l2 = req.bands.get("l2")
    goal_pass = f"at least {l2:g}%" if l2 else "a clear majority"
    reasons: List[Dict[str, str]] = []
    actions: List[Dict[str, str]] = []

    final_txt = f"final attainment {_f(f['final'])} against the target {_f(tgt)} (short by {_f(abs(f['gap']))})"
    # R1: exam level
    lows = {k: v for k, v in f["exam_levels"].items() if float(v) < tgt}
    if lows:
        worst = min(lows, key=lambda k: float(lows[k]))
        reasons.append({
            "text": f"Students performed below the target in {', '.join(lows)}; the weakest assessment is {worst}.",
            "basis": "evidence",
            "evidence": "Attainment levels: " + ", ".join(f"{k} = {_f(v)}" for k, v in f["exam_levels"].items())
                        + f"; {final_txt}.",
        })
    # R2: weak questions
    weak = _weak_questions(f)
    if weak:
        names = ", ".join(f"{q['exam']} {q['id']} ({_f(q.get('passed_pct'), 1)}% passed)" for q in weak[:5])
        reasons.append({
            "text": f"Many students could not reach the pass mark ({pm:g}% of the marks) in the questions testing {co}.",
            "basis": "evidence", "evidence": f"Weak questions: {names}.",
        })
        ids = ", ".join(f"{q['exam']} {q['id']}" for q in weak[:5])
        actions.append({
            "action": f"Hold remedial sessions on the topics tested by {ids}, with worked examples and a short practice test.",
            "responsible": "Course faculty", "timeline": "Weeks 1-3 of the next cycle, before ISE-1",
            "measurable_outcome": f"{goal_pass} of students score at least {pm:g}% in the re-test on these topics.",
        })
    # R3: low attempts
    low = _low_attempt(f)
    if low:
        names = ", ".join(f"{q['exam']} {q['id']} ({_f(q.get('attempted_pct'), 1)}% attempted)" for q in low[:5])
        reasons.append({
            "text": f"A large share of students did not attempt some {co} questions (possible fear of the topic, or optional questions).",
            "basis": "evidence", "evidence": f"Low attempt rate: {names}.",
        })
        actions.append({
            "action": f"Give graded practice on {co} questions in tutorials and ask for every CO to be covered by compulsory questions in the paper.",
            "responsible": "Course faculty and Academic coordinator", "timeline": "Before MSE of the next cycle",
            "measurable_outcome": "At least 85% of students attempt every question that tests this CO.",
        })
    # R4: survey
    if f["survey_collected"] and f["indirect"] is not None and f["direct"] is not None \
            and float(f["indirect"]) + 0.5 <= float(f["direct"]):
        reasons.append({
            "text": "Students themselves rate their learning of this outcome lower than the exam results show.",
            "basis": "evidence",
            "evidence": f"Indirect (exit survey) {_f(f['indirect'])} vs direct (exams) {_f(f['direct'])}.",
        })
        actions.append({
            "action": f"Collect a short mid-course feedback on {co}, clear doubts in a dedicated session and share the outcome statement at the start of each unit.",
            "responsible": "Course faculty", "timeline": "Mid-semester of the next cycle",
            "measurable_outcome": f"Exit-survey score for {co} of at least {_f(tgt)}.",
        })
    # R5: thin assessment
    if len(f["exams_used"]) <= 1:
        reasons.append({
            "text": f"{co} was assessed through only one assessment tool, so a single weak paper decides its result.",
            "basis": "evidence", "evidence": f"Assessments used for {co}: {', '.join(f['exams_used']) or 'none'}.",
        })
        actions.append({
            "action": f"Assess {co} in at least two tools (for example an ISE and a question in MSE/ESE).",
            "responsible": "Course faculty", "timeline": "When the next cycle's assessment plan is made",
            "measurable_outcome": f"{co} is mapped to at least two assessments.",
        })
    if not reasons:
        reasons.append({
            "text": "The marks show the outcome is close to, but below, the target; no single weak exam or question stands out.",
            "basis": "evidence", "evidence": final_txt + ".",
        })
    # assumptions (never presented as findings)
    reasons.append({
        "text": "Teaching pace, prerequisite knowledge or lack of practice may also have contributed. These cannot be seen in the marks.",
        "basis": "assumption", "evidence": "Not measurable from the entered data - confirm with the class before acting.",
    })
    actions.append({
        "action": f"Review the teaching plan of the units that map to {co}: add practice problems, a prerequisite revision and one active-learning task.",
        "responsible": "Course faculty with the Head of Department", "timeline": "Before the semester starts",
        "measurable_outcome": f"Final attainment of {co} of at least {_f(tgt)} in the next cycle.",
    })
    preventive = [
        f"Check {co} after every unit test and act within a week if fewer than {goal_pass} of students pass.",
        "Keep a CO-wise question bank and a paper blueprint so every CO is tested with enough marks.",
        "Tell students the CO statements and their Bloom level at the start of the course.",
    ]
    return {
        "co": co, "statement": f["statement"], "final": f["final"], "target": tgt, "gap": f["gap"],
        "reasons": reasons, "corrective_actions": actions, "preventive_measures": preventive,
        "affected_pos": _affected_pos(req, co_index, co),
        "expected_outcome": f"{co} final attainment of at least {_f(tgt)} (now {_f(f['final'])}) in the next academic cycle.",
    }


def data_analysis(req: AnalysisRequest) -> Dict[str, Any]:
    items = [data_item(req, row, i) for i, row in enumerate(req.co_rows) if _not_attained(row)]
    nodata = [r.get("co") for r in req.co_rows if str(r.get("remark", "")).lower().startswith("no data")]
    notes = []
    if nodata:
        notes.append(f"{', '.join(map(str, nodata))} have no marks yet, so they could not be analysed.")
    if not items:
        notes.append("Every Course Outcome with data has reached the target. No corrective action is needed.")
    return {
        "generated_by": "data",
        "model": "",
        "summary": (f"{len(items)} of {len(req.co_rows)} Course Outcomes are below the target of {_f(req.target)}."
                    if items else "All Course Outcomes with data have reached the target."),
        "institution": req.institution,
        "pos_psos": {"found": [], "source_note": ""},
        "sources": [],
        "items": items,
        "notes": notes,
    }


# ───────────────────────────── 2. AI layer ──────────────────────────────────

_PROMPT = """Act as an expert in NBA accreditation, Outcome-Based Education (OBE), and Continuous Quality Improvement (CQI).

Analyze the provided CO attainment report and student performance data to identify the reasons behind non-attainment of Course Outcomes (COs) and recommend practical corrective actions to ensure their attainment in the next academic cycle.

Institutional Details:
- College Name: {college}
- Department: {department}
- Academic Year: {year}

Instructions:
1. Use the official Program Outcomes (POs) and Program Specific Outcomes (PSOs) given below (found by searching the internet; prefer official institutional sources).
2. Analyze the provided CO attainment results and supporting student performance data. Do not recalculate attainment.
3. For every non-attained or partially attained CO, identify the possible root causes by examining student performance, teaching methods, assessment patterns, syllabus coverage, and learning gaps.
4. Support every identified reason with available data. Clearly distinguish evidence-based findings (basis "evidence") from possible assumptions (basis "assumption"). Do not fabricate reasons. Quote the numbers from the data in "evidence".
5. Recommend specific, practical, and measurable corrective actions for each non-attained CO so that it can be attained in the next academic cycle.
6. Suggest preventive measures to avoid recurrence of the same issue.
7. Identify the associated POs and PSOs that may be affected and suggest relevant improvement measures.

Ensure recommendations are specific to each CO, realistic for implementation, and suitable for NBA documentation and Continuous Quality Improvement (CQI). Use roles (for example "Course faculty", "Class coordinator", "HOD"), never personal names. Do not mention student names.

Program Outcomes / PSOs for this department:
{pos}

DATA (JSON). Only the COs in "non_attained" need an item:
{data}

Return ONLY one JSON object:
{{
  "summary": "2-3 sentences",
  "pos_psos": [ {{"id": "PO1", "text": "..."}} ],
  "items": [
    {{
      "co": "CO1",
      "reasons": [ {{"text": "...", "basis": "evidence|assumption", "evidence": "numbers from the data, or why it is an assumption"}} ],
      "corrective_actions": [ {{"action": "...", "responsible": "role", "timeline": "e.g. Weeks 1-3 of next cycle", "measurable_outcome": "..."}} ],
      "preventive_measures": ["..."],
      "affected_pos": [ {{"po": "PO2", "impact": "...", "measure": "..."}} ],
      "expected_outcome": "measurable result for the next cycle"
    }}
  ]
}}"""


def _trim(v: Any, n: int = 700) -> str:
    return str(v or "").strip()[:n]


def _clean_item(ai: Dict[str, Any], base: Dict[str, Any]) -> Dict[str, Any]:
    """AI item merged onto the data-based item (the numbers always come from the data)."""
    out = dict(base)
    reasons = []
    for r in ai.get("reasons") or []:
        if isinstance(r, dict) and _trim(r.get("text")):
            basis = "assumption" if str(r.get("basis", "")).lower().startswith("assum") else "evidence"
            reasons.append({"text": _trim(r.get("text")), "basis": basis, "evidence": _trim(r.get("evidence"))})
    actions = []
    for a in ai.get("corrective_actions") or []:
        if isinstance(a, dict) and _trim(a.get("action")):
            actions.append({k: _trim(a.get(k)) for k in ("action", "responsible", "timeline", "measurable_outcome")})
    if reasons:
        out["reasons"] = reasons
    if actions:
        out["corrective_actions"] = actions
    prev = [_trim(p) for p in (ai.get("preventive_measures") or []) if _trim(p)]
    if prev:
        out["preventive_measures"] = prev
    pos = []
    known = {p["po"]: p for p in base.get("affected_pos", [])}
    for p in ai.get("affected_pos") or []:
        if isinstance(p, dict) and p.get("po") in PO_NAMES:
            corr = known.get(p["po"], {}).get("correlation", 0)
            pos.append({"po": p["po"], "correlation": corr, "impact": _trim(p.get("impact")),
                        "measure": _trim(p.get("measure"))})
    if pos:
        out["affected_pos"] = pos
    if _trim(ai.get("expected_outcome")):
        out["expected_outcome"] = _trim(ai.get("expected_outcome"))
    return out


def analyse(req: AnalysisRequest) -> Dict[str, Any]:
    """The full analysis: AI when it is set up and working, otherwise the data-based analysis."""
    base = data_analysis(req)
    if not base["items"] or not gemini.is_configured():
        if base["items"]:
            base["notes"].append("The AI helper is not set up, so this plan is built only from your marks (no internet search).")
        return base
    inst = req.institution
    college, dept, year = inst.get("college", ""), inst.get("department", ""), inst.get("academic_year", "")
    notes = list(base["notes"])
    sources: List[Dict[str, str]] = []
    pos_text = ""
    if college and dept:
        try:
            pos_text, sources = gemini.generate(
                f"Find the official Program Outcomes (POs) and Program Specific Outcomes (PSOs) of the {dept} "
                f"department of {college}. Prefer the institution's own website or NBA/SAR documents. "
                f"List each as 'PO1: text', 'PSO1: text'. If the institution's own list cannot be found, say so "
                f"clearly and give the standard NBA POs instead.",
                search=True, temperature=0.0)
        except gemini.LlmError as exc:
            notes.append(f"The internet search for the POs/PSOs failed ({exc}). Standard NBA POs are used.")
    if not pos_text.strip():
        pos_text = "Standard NBA POs (the department's own PSOs were not found):\n" + "\n".join(STANDARD_POS)
        notes.append("The department's own POs/PSOs were not found online; the standard NBA POs are listed. Check them against your department's document.")
    payload = {
        "target_attainment": req.target, "pass_mark_percent_of_max_marks": req.pass_mark_percent,
        "students_in_class": req.strength, "level_bands_percent_of_students": req.bands,
        "course": {k: inst.get(k, "") for k in ("course_code", "course_name", "semester")},
        "non_attained": [co_facts(req, r) for r in req.co_rows if _not_attained(r)],
        "all_cos": [{"co": r.get("co"), "final": r.get("final"), "remark": r.get("remark")} for r in req.co_rows],
        "co_po_matrix_rows_PO1_to_PO12_PSO1_PSO2": {r.get("co"): req.matrix[i] if i < len(req.matrix) else []
                                                    for i, r in enumerate(req.co_rows)},
    }
    prompt = _PROMPT.format(college=college or "(not given)", department=dept or "(not given)",
                            year=year or "(not given)", pos=pos_text[:4500],
                            data=json.dumps(payload, ensure_ascii=False)[:14000])
    try:
        text, _ = gemini.generate(prompt, json_mode=True, temperature=0.2)
        ai = gemini.extract_json(text)
    except gemini.LlmError as exc:
        base["notes"] = notes + [f"The AI could not write the analysis ({exc}). This plan is built from your marks only."]
        base["sources"] = sources
        return base
    if not isinstance(ai, dict):
        base["notes"] = notes + ["The AI answer was not usable. This plan is built from your marks only."]
        return base
    by_co = {str(i.get("co")): i for i in (ai.get("items") or []) if isinstance(i, dict)}
    items = []
    for b in base["items"]:
        a = by_co.get(b["co"])
        items.append(_clean_item(a, b) if a else b)
        if not a:
            notes.append(f"The AI gave no answer for {b['co']}; the data-based plan is shown for it.")
    found = []
    for p in ai.get("pos_psos") or []:
        if isinstance(p, dict) and _trim(p.get("id")) and _trim(p.get("text")):
            found.append({"id": _trim(p["id"], 20), "text": _trim(p["text"], 400)})
    return {
        "generated_by": "ai",
        "model": gemini.active_model(),
        "summary": _trim(ai.get("summary"), 900) or base["summary"],
        "institution": req.institution,
        "pos_psos": {"found": found,
                     "source_note": "Found by Google Search; check against your department's document."
                     if sources else "Standard NBA outcomes (the institution's own list was not found)."},
        "sources": sources,
        "items": items,
        "notes": notes + ["Reasons marked 'assumption' are not proven by the marks; confirm them before acting."],
    }
