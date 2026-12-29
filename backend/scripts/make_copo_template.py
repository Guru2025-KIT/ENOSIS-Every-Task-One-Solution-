"""Rebuild app/services/templates/copo_attainment_template.xlsx from the faculty's original attainment workbook.

    python scripts/make_copo_template.py "DBETheory-CO-24-25_Attainment_9.xlsx"

The result keeps every style / fixed text of the original and none of its student, college or faculty data.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from app.services.copo_template import TEMPLATE_PATH, make_stripped_template  # noqa: E402

if __name__ == "__main__":
    make_stripped_template(sys.argv[1], str(TEMPLATE_PATH))
    print("written", TEMPLATE_PATH)
