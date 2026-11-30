# Build from the repo root so the SQL files are available for demo resets:
#   docker build -f Frontend/Dockerfile .
FROM python:3.12-slim

WORKDIR /app

COPY Frontend/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY Frontend/app.py Frontend/demo_reset.py Frontend/frontend.html Frontend/frontend_app.js Frontend/frontend_styles.css ./
COPY database/schema.sql database/seed.sql database/triggers.sql ./database/

ENV PORT=5001
EXPOSE 5001

CMD ["sh", "-c", "gunicorn --bind 0.0.0.0:${PORT} --workers 2 --timeout 120 app:app"]
