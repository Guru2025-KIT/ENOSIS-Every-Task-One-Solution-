"""Recalculates an .xlsx with LibreOffice so formula results can be read (the tests skip if it is missing)."""
import io
import os
import shutil
import subprocess
import tempfile

import openpyxl
import pytest


def recalculated(xlsx_bytes: bytes):
    soffice = shutil.which("soffice") or shutil.which("libreoffice")
    if not soffice:
        pytest.skip("LibreOffice is not installed, cannot recalculate the workbook")
    with tempfile.TemporaryDirectory() as d:
        src = os.path.join(d, "in.xlsx")
        out = os.path.join(d, "out")
        os.makedirs(out)
        with open(src, "wb") as f:
            f.write(xlsx_bytes)
        subprocess.run([soffice, "--headless", "--convert-to", "xlsx:Calc MS Excel 2007 XML", "--outdir", out, src],
                       check=True, capture_output=True, timeout=120)
        with open(os.path.join(out, "in.xlsx"), "rb") as f:
            return openpyxl.load_workbook(io.BytesIO(f.read()), data_only=True)
