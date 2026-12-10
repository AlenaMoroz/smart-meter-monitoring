"""E5 and A7: checks of the files of the repository and of the database privileges.

Needs ``WORKFLOWS_DIR``; the repository scan needs the repository mounted at
``REPO_DIR`` (scripts/run-tests.ps1 does that). ``.env`` files are never read.
"""

from __future__ import annotations

import json
import os
import re
from collections.abc import Iterator
from pathlib import Path
from typing import Any

import pytest

from smm_common.settings import env, secret

WORKFLOWS = Path(env("WORKFLOWS_DIR", "/workflows"))
REPO = Path(env("REPO_DIR", "/repo"))
EXPORTED = Path(env("RESULTS_DIR", "/results")) / "exported"
HANDLER = "smm-error-handler"

SECRET_PATTERNS = {
    "Telegram bot token": r"\b\d{6,12}:[A-Za-z0-9_-]{30,}",
    "API key": r"\bsk-(ant-)?[A-Za-z0-9_-]{20,}",
    "JWT": r"\beyJ[\w-]{10,}\.[\w-]{10,}\.[\w-]{10,}",
    "private key": r"-----BEGIN [A-Z ]*PRIVATE KEY-----",
    "credentials in URL": r"://[^/\s:@'\"\[\]{}$<>]+:[^/\s@'\"\[\]{}$<>]{6,}@",
}


def workflow_files() -> list[Path]:
    return sorted(WORKFLOWS.glob("*.json")) + sorted(WORKFLOWS.glob("test/*.json"))


def load(path: Path) -> dict[str, Any]:
    document: dict[str, Any] = json.loads(path.read_text(encoding="utf-8"))
    return document


def check_error_workflow(documents: list[dict[str, Any]]) -> None:
    assert any(d["id"] == HANDLER for d in documents)
    wrong = {
        d["id"]: d.get("settings", {}).get("errorWorkflow")
        for d in documents
        if d["id"] != HANDLER and d.get("settings", {}).get("errorWorkflow") != HANDLER
    }
    assert not wrong, f"workflows without the error handler: {wrong}"
    handler = next(d for d in documents if d["id"] == HANDLER)
    assert not handler.get("settings", {}).get("errorWorkflow"), "the handler must not recurse"


def test_e5_files_use_the_error_handler() -> None:
    documents = [load(path) for path in workflow_files()]
    assert len(documents) == 11, [d["id"] for d in documents]
    assert "smm-telegram-send" in {d["id"] for d in documents}
    check_error_workflow(documents)
    # failed executions are kept whatever the instance default is
    for d in documents:
        assert d["settings"].get("saveDataErrorExecution") == "all", d["id"]


def test_e5_imported_workflows_use_the_error_handler() -> None:
    files = sorted(EXPORTED.glob("*.json"))
    if not files:
        pytest.skip("no export of the instance in the results folder (run-tests.ps1 makes it)")
    documents = []
    for path in files:
        content: Any = json.loads(path.read_text(encoding="utf-8-sig"))
        documents.extend(content if isinstance(content, list) else [content])
    assert {d["id"] for d in documents} == {load(p)["id"] for p in workflow_files()}
    check_error_workflow(documents)


def repository_files() -> Iterator[Path]:
    skipped_dirs = {"test-results", ".git", "__pycache__", "node_modules"}
    for path in REPO.rglob("*"):
        if not path.is_file() or skipped_dirs & set(path.relative_to(REPO).parts):
            continue
        if path.name.startswith(".env") and path.name != ".env.example":
            continue
        if path.suffix.lower() in {".png", ".jpg", ".gif", ".pyc"}:
            continue
        yield path


def test_a7_no_secrets_in_the_repository() -> None:
    assert (REPO / "docker-compose.yml").is_file(), "mount the repository at REPO_DIR"
    known = {
        "METER_DB_PASSWORD": secret("PGPASSWORD"),
        "MQTT_TEST_PASSWORD": secret("MQTT_PASSWORD"),
    }
    findings = []
    for path in repository_files():
        text = path.read_text(encoding="utf-8", errors="replace")
        name = path.relative_to(REPO).as_posix()
        findings += [
            f"{name}: {label}" for label, p in SECRET_PATTERNS.items() if re.search(p, text)
        ]
        findings += [f"{name}: value of {label}" for label, v in known.items() if v in text]
    assert not findings, findings


def test_a7_workflows_hold_no_credential_data_and_read_only_smm_variables() -> None:
    for path in workflow_files():
        text = path.read_text(encoding="utf-8")
        references = re.findall(r"\$env(?:\.|\[\s*\\?['\"])([A-Za-z_][A-Za-z0-9_]*)", text)
        assert len(references) == len(re.findall(r"\$env\b", text)), f"{path.name}: odd $env use"
        assert all(r.startswith("SMM_") for r in references), f"{path.name}: {references}"
        assert "process.env" not in text, path.name
        for node in load(path)["nodes"]:
            for credential in node.get("credentials", {}).values():
                assert set(credential) <= {"id", "name"}, f"{path.name}: {node['name']}"
                assert credential["id"].startswith("smm-"), f"{path.name}: {node['name']}"


def test_a7_n8n_env_holds_no_secret() -> None:
    allowed = {
        "SMM_APP_ENV",
        "SMM_TELEGRAM_CHAT_ID",
        "SMM_ANTHROPIC_BASE_URL",
        "SMM_ANTHROPIC_MODEL",
        "SMM_ALERT_EMAIL_FROM",
        "SMM_ALERT_EMAIL_TO",
        "SMM_N8N_BASE_URL",
        "SMM_GRAFANA_PUBLIC_URL",
    }
    for name in ("n8n.env", "n8n.env.example"):
        text = (REPO / name).read_text(encoding="utf-8")
        keys = {line.split("=")[0] for line in text.splitlines() if "=" in line and line[0] != "#"}
        assert keys <= allowed, f"{name}: unexpected variables {keys - allowed}"
        assert not any(re.search(p, text) for p in SECRET_PATTERNS.values()), name


def test_a7_app_role_cannot_connect_to_the_n8n_database() -> None:
    if not os.environ.get("PGPASSWORD_FILE"):
        pytest.skip("no database settings")
    import psycopg

    # Only the refusal is of interest; nothing is read.
    with pytest.raises(psycopg.OperationalError, match="permission denied for database"):
        psycopg.connect(
            dbname=env("N8N_DB_NAME", "n8n"), password=secret("PGPASSWORD"), connect_timeout=10
        ).close()


OWNER_KEYS = {
    "shared",
    "homeProject",
    "ownedBy",
    "createdBy",
    "updatedBy",
    "creator",
    "owner",
    "project",
    "projectId",
    "tags",
    "versionId",
    "activeVersionId",
    "triggerCount",
    "createdAt",
    "updatedAt",
}
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")


def test_sec3_workflow_files_hold_no_owner_metadata_or_real_addresses() -> None:
    """Exports of an instance carry owner, project and creator data; none may be committed."""
    for path in workflow_files():
        document = load(path)
        assert not OWNER_KEYS & set(document), f"{path.name}: {OWNER_KEYS & set(document)}"
        assert not document.get("pinData"), f"{path.name}: pinned data"
        for address in EMAIL.findall(path.read_text(encoding="utf-8")):
            assert address.endswith((".test", "@example.com")), f"{path.name}: {address}"


def test_sec10_gitignore_covers_secret_and_local_files() -> None:
    lines = {
        line.strip() for line in (REPO / ".gitignore").read_text(encoding="utf-8").splitlines()
    }
    for required in (
        ".env",
        ".env.*",
        "*.env",
        "!.env.example",
        "!n8n.env.example",
        ".mcp.json",
        "test-results/",
        ".test-config-active",
        "*.log",
        "*.bak",
        "*.dump",
    ):
        assert required in lines, f".gitignore lacks {required}"
