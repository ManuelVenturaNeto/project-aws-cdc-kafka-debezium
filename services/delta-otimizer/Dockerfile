FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1 \
    PATH="/app/.venv/bin:$PATH"

RUN pip install --no-cache-dir uv

WORKDIR /app

COPY pyproject.toml uv.lock ./
RUN uv sync --locked --no-dev

COPY main.py ./
COPY src ./src

RUN useradd --create-home --uid 10002 optimizer
USER optimizer

ENTRYPOINT ["python", "main.py"]
