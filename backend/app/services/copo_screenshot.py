"""
Reads a course screenshot / photo of the syllabus page (Course Outcomes table + CO-PO matrix) and turns it
into the data the CO-PO workbench needs.

Order of work: 1) OCR (Tesseract, when installed) - accepted only when it found every CO statement and a
complete matrix row for every CO; 2) otherwise the AI vision model (Groq first, Gemini optional);
3) if the AI is not available but OCR found the CO statements, those are returned with a warning so the
faculty can type the rest. Whichever way it was read, the result is reviewed and edited by the faculty.

The image itself is never changed: the app stores the original bytes and shows them next to the result so
the faculty can check every value before accepting it.
"""
from __future__ import annotations

import io
import re
import shutil
import subprocess
from typing import Any, Dict, List, Optional, Tuple

from app.services import llm_client as gemini

PO_COLUMNS = [f"PO{i}" for i in range(1, 13)] + ["PSO1", "PSO2"]
MAX_COS = 10
ALLOWED_MIME = {"image/png", "image/jpeg", "image/webp"}
MAX_BYTES = 8 * 1024 * 1024

_PROMPT = """You are reading a photo/screenshot of a university course syllabus page.
Extract ONLY what is printed. Do not invent anything. Return one JSON object:
{
  "course_code": "<code or empty>",
  "course_title": "<title or empty>",
  "course_outcomes": [ {"co": "CO1", "statement": "<the outcome text exactly as printed, without the CO number>", "bloom": "<e.g. L2 or empty>"} ],
  "matrix": [ {"co": "CO1", "values": {"PO1": 2, "PO2": 0, ... "PSO1": 0, "PSO2": 0}} ]
}
Rules:
- Combine the PO table and the PSO table into one row per CO, using the column headings as keys
  (PO1..PO12, PSO1, PSO2, PSO3 ...). A column the page does not show must be left out of "values".
- A dash, blank or "-" means 0. Values are only 0, 1, 2 or 3.
- Keep CO statements word for word (same spelling, same capitalisation).
"""


def _norm_co(v: Any) -> Optional[int]:
    m = re.search(r"(\d+)", str(v or ""))
    return int(m.group(1)) if m else None


def _norm_col(name: Any) -> Optional[str]:
    s = re.sub(r"[^A-Za-z0-9]", "", str(name or "")).upper()
    m = re.fullmatch(r"(PSO|PO)0*(\d+)", s)
    return f"{m.group(1)}{int(m.group(2))}" if m else None


def _value(v: Any) -> int:
    if isinstance(v, (int, float)):
        return int(v) if v in (0, 1, 2, 3) else 0
    t = str(v or "").strip()
    return int(t) if t in ("0", "1", "2", "3") else 0


def normalise(raw: Any) -> Dict[str, Any]:
    """Model answer -> {course_code, course_title, cos:[{co,statement,bloom}], matrix:[[14 ints]...], warnings}."""
    if not isinstance(raw, dict):
        raise gemini.LlmError("The AI answer could not be understood. Try again.")
    warnings: List[str] = []
    outcomes: Dict[int, Dict[str, str]] = {}
    for item in raw.get("course_outcomes") or []:
        if not isinstance(item, dict):
            continue
        n = _norm_co(item.get("co"))
        text = re.sub(r"^\s*CO\s*\d+\s*[:.\-]?\s*", "", str(item.get("statement") or ""), flags=re.I).strip()
        if n and n not in outcomes:
            outcomes[n] = {"statement": text, "bloom": str(item.get("bloom") or "").strip()}
    rows: Dict[int, List[int]] = {}
    extra_cols = set()
    for item in raw.get("matrix") or []:
        if not isinstance(item, dict):
            continue
        n = _norm_co(item.get("co"))
        if not n:
            continue
        vals = [0] * len(PO_COLUMNS)
        for k, v in (item.get("values") or {}).items():
            col = _norm_col(k)
            if col in PO_COLUMNS:
                vals[PO_COLUMNS.index(col)] = _value(v)
            elif col:
                extra_cols.add(col)
        rows[n] = vals
    count = max(list(outcomes) + list(rows) + [0])
    if count == 0:
        raise gemini.LlmError(
            "No Course Outcomes or CO-PO matrix could be found in this picture. Use a clearer picture, or type them in."
        )
    if count > MAX_COS:
        warnings.append(f"The page shows {count} COs; only the first {MAX_COS} are used.")
        count = MAX_COS
    cos = []
    for i in range(1, count + 1):
        o = outcomes.get(i)
        if o is None or not o["statement"]:
            warnings.append(f"CO{i}: the statement was not found. Type it in.")
        cos.append({"co": f"CO{i}", "statement": o["statement"] if o else "", "bloom": o["bloom"] if o else ""})
    matrix = []
    for i in range(1, count + 1):
        if i not in rows:
            warnings.append(f"CO{i}: no row was found in the matrix. Fill it in.")
        matrix.append(rows.get(i, [0] * len(PO_COLUMNS)))
    if extra_cols:
        warnings.append(
            f"The page has columns {', '.join(sorted(extra_cols))} that the matrix does not have; they were left out."
        )
    return {
        "course_code": str(raw.get("course_code") or "").strip(),
        "course_title": str(raw.get("course_title") or "").strip(),
        "cos": cos,
        "matrix": matrix,
        "po_columns": PO_COLUMNS,
        "warnings": warnings,
    }


def sniff_mime(data: bytes, declared: str = "") -> str:
    """The real image type from the file's first bytes (the upload header is often just 'octet-stream')."""
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return "image/png"
    if data[:3] == b"\xff\xd8\xff":
        return "image/jpeg"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "image/webp"
    return declared


# ───────────────────────────── OCR (first attempt) ─────────────────────────────

_DASHES = {"-", "–", "—", "_", "−", "~", "|", ".", "‐"}


def ocr_available() -> bool:
    return shutil.which("tesseract") is not None


def _ocr_text(data: bytes) -> str:
    from PIL import Image, ImageOps

    img = Image.open(io.BytesIO(data))
    img = ImageOps.exif_transpose(img).convert("L")
    scale = 3 if max(img.size) < 1800 else 1
    if scale > 1:
        img = img.resize((img.width * scale, img.height * scale), Image.LANCZOS)
    img = ImageOps.autocontrast(img)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    proc = subprocess.run(
        ["tesseract", "stdin", "stdout", "--psm", "6", "-l", "eng"],
        input=buf.getvalue(), capture_output=True, timeout=60,
    )
    if proc.returncode != 0:
        raise RuntimeError("tesseract failed")
    return proc.stdout.decode("utf-8", errors="replace")


def _cells(tokens: List[str]) -> Optional[List[int]]:
    out: List[int] = []
    for t in tokens:
        t = t.strip()
        if t in _DASHES:
            out.append(0)
        elif t in ("0", "1", "2", "3"):
            out.append(int(t))
        else:
            return None  # a letter / digit 5 / noise: the row is not trustworthy
    return out


def ocr_extract(data: bytes) -> Tuple[Optional[Dict[str, Any]], bool]:
    """-> (raw answer in the same shape as the AI's, confident). raw is None when nothing useful was read.
    'confident' means every CO has a statement and a full matrix row, so the AI is not needed."""
    if not ocr_available():
        return None, False
    try:
        text = _ocr_text(data)
    except Exception:
        return None, False
    statements: Dict[int, str] = {}
    po_rows: Dict[int, List[int]] = {}
    pso_rows: Dict[int, List[int]] = {}
    merged: Dict[int, List[int]] = {}
    for line in text.splitlines():
        line = line.strip()
        g = re.fullmatch(r"\|?\s*C[O0]\s*([1-9])([0-3\-–—_\s]{11,20})", line, re.I)
        m = re.match(r"^\|?\s*C[O0]\s*[-.:]?\s*(\d{1,2})(?:\s+(.*))?$", line, re.I)
        if g and not (m and m.group(2) and len(m.group(2).split()) <= 1):
            run = re.sub(r"\s+", "", g.group(2))
            if 11 <= len(run) <= 14:
                merged[int(g.group(1))] = _cells(list(run))  # glued by Tesseract: one character per cell
                continue
        if not m:
            continue
        body = m.group(2) or ""
        n, rest = int(m.group(1)), body.strip(" |:.-")
        tokens = [t for t in re.split(r"[\s|]+", body) if t]
        cells = _cells(tokens) if tokens else None
        if cells is not None and len(tokens) == 1 and len(tokens[0]) > 1:
            cells = None  # one long token: handled as a merged run below
        if cells is not None and 2 <= len(cells) <= 14:
            if len(cells) >= 11:
                po_rows.setdefault(n, cells)
            elif len(cells) == 2:
                pso_rows.setdefault(n, cells)
        elif len(rest) >= 12 and n not in statements:
            statements[n] = rest
    if merged and len({len(v) for v in merged.values()}) == 1:  # glued rows are trusted only if all rows agree
        for n, cells in merged.items():
            po_rows.setdefault(n, cells)
    if not statements and not po_rows:
        return None, False
    outcomes = [{"co": f"CO{n}", "statement": t, "bloom": ""} for n, t in sorted(statements.items())]
    matrix = []
    for n, cells in sorted(po_rows.items()):
        values = {PO_COLUMNS[i]: v for i, v in enumerate(cells[:12])}
        if len(cells) >= 13:
            values["PSO1"] = cells[12]
        if len(cells) >= 14:
            values["PSO2"] = cells[13]
        if len(cells) <= 12 and n in pso_rows:
            values["PSO1"], values["PSO2"] = pso_rows[n]
        matrix.append({"co": f"CO{n}", "values": values})
    raw = {"course_outcomes": outcomes, "matrix": matrix}
    nums = sorted(set(statements) | set(po_rows))
    confident = bool(nums) and nums == list(range(1, len(nums) + 1)) \
        and all(n in statements and n in po_rows for n in nums) \
        and all(len(po_rows[n]) >= 13 or n in pso_rows for n in nums)  # a PSO value must never be guessed as 0
    return raw, confident


def read_screenshot(data: bytes, mime: str) -> Dict[str, Any]:
    mime = sniff_mime(data, mime)
    if mime not in ALLOWED_MIME:
        raise gemini.LlmError("Upload a PNG, JPG or WEBP picture.")
    if not data:
        raise gemini.LlmError("The picture is empty.")
    if len(data) > MAX_BYTES:
        raise gemini.LlmError("The picture is too large (limit 8 MB).")
    raw, confident = ocr_extract(data)
    if raw is not None and confident:
        out = normalise(raw)
        out["method"] = "ocr"
        return out
    # OCR could not read the whole page reliably -> AI fallback
    try:
        text, _ = gemini.generate(_PROMPT, image=(data, mime), json_mode=True, temperature=0.0)
        out = normalise(gemini.extract_json(text))
        out["method"] = "ai"
        return out
    except gemini.LlmError as exc:
        if raw is not None and raw.get("course_outcomes"):
            out = normalise(raw)
            out["method"] = "ocr-partial"
            out["warnings"].insert(0, "Only part of the picture could be read automatically. Please complete and check "
                                      "the values below.")
            return out
        raise
