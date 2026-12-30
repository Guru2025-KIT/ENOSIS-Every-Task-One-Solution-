# Base image with Python pre-installed
FROM python:3.12-slim

WORKDIR /app

# OPTIONAL - exact PDF for the Defaulter Letters module. With LibreOffice the PDF is a pixel copy of the
# Word layout. Without it the app still works and uses its simpler built-in PDF renderer.
# RUN apt-get update && apt-get install -y --no-install-recommends libreoffice-writer fonts-noto-core \
#     && rm -rf /var/lib/apt/lists/*

# OPTIONAL - text recognition (OCR) for the CO-PO picture import. Without it the picture is read by the AI model only.
# RUN apt-get update && apt-get install -y --no-install-recommends tesseract-ocr \
#     && rm -rf /var/lib/apt/lists/*

# Install dependencies first (separate layer) so Docker caches this step
# and doesn't reinstall everything just because we changed one .py file.
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# Now copy the actual application code
COPY ./app ./app

EXPOSE 8000

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--reload"]
