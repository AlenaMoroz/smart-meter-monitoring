# Images of the Python side: simulator, mock (Telegram + Anthropic) and tests.
# Build context: scripts/. Everything runs as the unprivileged user "app"
# (docker-compose.yml also drops all capabilities).

FROM python:3.12-slim AS base
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1
RUN groupadd --gid 10001 app && useradd --uid 10001 --gid app --no-create-home app
WORKDIR /app

FROM base AS simulator
RUN pip install paho-mqtt==2.1.0
COPY smm_common ./smm_common
COPY simulator ./simulator
COPY inject.py ./
# the named volume inherits this ownership when it is first created
RUN mkdir /state && chown app:app /state
USER app
CMD ["python", "-m", "simulator"]

FROM base AS mock
COPY mock ./mock
USER app
EXPOSE 8080
CMD ["python", "-m", "mock"]

FROM base AS tests
RUN pip install paho-mqtt==2.1.0 "psycopg[binary]==3.2.9" pytest==8.3.5
COPY pyproject.toml inject.py ./
COPY smm_common ./smm_common
COPY simulator ./simulator
COPY mock ./mock
COPY measure ./measure
COPY tests ./tests
USER app
# Harmless default: unit tests only. Tests that change data are started by
# scripts/run-tests.ps1.
CMD ["python", "-m", "pytest", "tests/test_unit.py"]
