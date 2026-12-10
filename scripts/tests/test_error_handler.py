"""E1 to E4 and A5: the central error handler.

E2 needs ``error_window_min=1``. E1, E3 and the real trigger failure of A5 need a
configuration that only run-tests.ps1 can apply, selected by ``HOST_STEP``.
"""

from __future__ import annotations

import json
import os
import re
import time
import uuid

import pytest

from tests.harness import Harness, wait_until

HOST_STEP = os.environ.get("HOST_STEP", "")
E2_LONG = os.environ.get("E2_LONG") == "true"

# Fake values, assembled so that a secret scanner does not find them in this file.
FAKE_SECRETS = {
    "bot token": "123456789" + ":" + "AAFAKE" + "abcdefghij" * 3,
    "api key": "sk" + "-" + "test-FAKEKEY0123456789",
    "bearer value": "FAKEbearer" + "0123456789.abc",
    "email": "jane.doe" + "@" + "example.test",
    "phone": "+48 " + "000 111 222",
    "phone local": "000" + "333" + "444",
}


def tag() -> str:
    """Letters only, so neither masking nor fingerprinting changes it."""
    return uuid.uuid4().hex.translate(str.maketrans("0123456789", "ghijklmnop"))[:12]


def error_rows(harness: Harness, needle: str) -> list[dict[str, object]]:
    return harness.db.all(
        "SELECT * FROM error_log WHERE position(%s IN error_message) > 0 ORDER BY id", (needle,)
    )


def assert_fields(text: str, workflow: str, node: str, error: str) -> None:
    assert text.startswith("n8n error [demo]\n"), text
    assert f"Workflow: {workflow}\n" in text
    assert f"Node: {node}\n" in text
    assert error in text
    assert re.search(r"Time: \d{4}-\d\d-\d\d \d\d:\d\d:\d\d Europe/Warsaw\n", text), text


@pytest.mark.skipif(HOST_STEP != "", reason="host step selected")
def test_e2_ten_identical_errors_give_one_message_and_one_summary(clean: Harness) -> None:
    window = int(clean.db.value("SELECT value FROM app_config WHERE key = 'error_window_min'"))
    assert window == (15 if E2_LONG else 1), "run through run-tests.ps1, which sets the window"
    marker = f"E2 deliberate failure {tag()}"

    for _ in range(10):
        clean.inject_error(marker)
        time.sleep(1)

    wait_until(lambda: len(error_rows(clean, marker)) == 10, 60, "10 error_log rows")
    immediate = wait_until(lambda: clean.mock.containing(marker), 30, "the immediate message")
    assert len(immediate) == 1
    assert_fields(immediate[0].text, "error-inject", "Fail Execution", marker)
    assert re.search(
        r"Execution: http://127\.0\.0\.1:5678/workflow/smm-error-inject/executions/\d+",
        immediate[0].text,
    )

    def summaries() -> list[object]:
        return [m for m in clean.mock.containing(marker) if "Error repeated" in m.text]

    summary = wait_until(summaries, window * 60 + 100, "the summary", 5)  # 15 s grace for flush
    time.sleep(70)  # one more flush run: no second summary
    messages = clean.mock.containing(marker)
    assert len(messages) == 2, [m.text for m in messages]
    assert len(summaries()) == 1
    unit = "minute" if window == 1 else "minutes"
    assert f"Error repeated 10 times in {window} {unit}\n" in messages[1].text, summary
    rows = error_rows(clean, marker)
    assert len(rows) == 10 and sum(bool(r["notified"]) for r in rows) == 1


@pytest.mark.skipif(HOST_STEP != "", reason="host step selected")
def test_e4_secrets_are_masked_in_telegram_email_and_log(clean: Harness) -> None:
    template = (
        "{marker} token {bot} key {key} header Bearer {bearer} mail {email} "
        "call {phone} or {local} url https://api.telegram.org/bot{bot}/sendMessage "
        "password=FAKEpw123 end"
    )
    values = {
        "bot": FAKE_SECRETS["bot token"],
        "key": FAKE_SECRETS["api key"],
        "bearer": FAKE_SECRETS["bearer value"],
        "email": FAKE_SECRETS["email"],
        "phone": FAKE_SECRETS["phone"],
        "local": FAKE_SECRETS["phone local"],
    }
    forbidden = [*FAKE_SECRETS.values(), "FAKEpw123"]

    over_telegram = f"E4 telegram {tag()}"
    clean.inject_error(template.format(marker=over_telegram, **values))
    wait_until(lambda: clean.mock.containing(over_telegram), 60, "the Telegram message")

    over_trigger = f"E4 trigger {tag()}"
    clean.inject_error(template.format(marker=over_trigger, **values), mode="trigger_payload")
    wait_until(lambda: clean.mock.containing(over_trigger), 60, "the trigger-shaped message")

    over_email = f"E4 email {tag()}"
    clean.mock.set_modes(telegram="500")
    clean.inject_error(template.format(marker=over_email, **values))
    wait_until(lambda: clean.mail.containing(over_email), 90, "the fallback email")

    texts = {
        "telegram": "\n".join(m.text for m in clean.mock.messages()),
        "email": json.dumps(clean.mail.messages()),
        "error_log": json.dumps(clean.db.all("SELECT * FROM error_log"), default=str),
    }
    for where, text in texts.items():
        leaked = [
            label
            for label, v in zip((*FAKE_SECRETS, "password"), forbidden, strict=True)
            if v in text
        ]
        assert not leaked, f"{where} contains: {leaked}"
        for placeholder in ("[TOKEN]", "[KEY]", "[EMAIL]", "[PHONE]", "[SECRET]"):
            assert placeholder in text, f"{where}: {placeholder} missing"


@pytest.mark.skipif(HOST_STEP != "", reason="host step selected")
def test_a5_trigger_shaped_payload(clean: Harness) -> None:
    marker = f"A5 trigger failure {tag()}"
    clean.inject_error(marker, mode="trigger_payload", node="Meter Telemetry")

    message = wait_until(lambda: clean.mock.containing(marker), 60, "the message")[0]
    assert_fields(message.text, "error-inject", "Meter Telemetry", marker)
    assert "Workflow link: http://127.0.0.1:5678/workflow/smm-error-inject" in message.text
    assert "/executions/" not in message.text
    (row,) = error_rows(clean, marker)
    assert row["source"] == "trigger" and row["execution_id"] is None
    wait_until(lambda: error_rows(clean, marker)[0]["notified"], 20, "notified = true")


@pytest.mark.skipif(HOST_STEP != "e1", reason="needs error-test published")
def test_e1_error_test_workflow_is_reported_with_all_fields(harness: Harness) -> None:
    marker = "Deliberate test failure (error-test)"
    message = wait_until(lambda: harness.mock.containing(marker), 120, "the error-test message")[0]
    assert_fields(message.text, "error-test", "Fail On Purpose", marker)
    link = re.search(r"Execution: \S+/workflow/smm-error-test/executions/(\d+)", message.text)
    assert link, message.text
    (harness.config.results_dir / "e1_execution_id.txt").write_text(link.group(1), "utf-8")
    # one message although the workflow fails every 10 seconds
    time.sleep(35)
    assert len(harness.mock.containing(marker)) == 1
    assert len(error_rows(harness, marker)) >= 3


@pytest.mark.skipif(HOST_STEP != "e3", reason="needs a configuration with an invalid token")
def test_e3_invalid_telegram_token_falls_back_to_email(clean: Harness) -> None:
    marker = f"E3 deliberate failure {tag()}"
    clean.inject_error(marker)

    email = wait_until(lambda: clean.mail.containing(marker), 90, "the fallback email")[0]
    assert email["subject"] == "[demo] n8n error: error-inject"
    assert email["to"] == "oncall@example.test"
    assert_fields(email["text"], "error-inject", "Fail Execution", marker)
    attempts = clean.mock.containing(marker, delivered_only=False)
    assert attempts and all(m.status == 401 for m in attempts)
    wait_until(
        lambda: error_rows(clean, marker)[0]["channel"] == "email", 20, "channel = email in the log"
    )


@pytest.mark.skipif(HOST_STEP != "a5", reason="needs a wrong MQTT password in n8n")
def test_a5_real_trigger_failure_is_noticed_by_the_fleet_watchdog(harness: Harness) -> None:
    """n8n 3.4.3 does not call the error workflow when the MQTT trigger cannot connect.

    That was recorded in the first run. The silence it causes must still be reported:
    one message about "No telemetry from any meter", from the fleet watchdog.
    """
    harness.mock.reset()
    needle = "No telemetry from any meter"
    message = wait_until(
        lambda: harness.mock.containing(needle), 300, "the fleet watchdog message"
    )[0]
    assert "Workflow: meter-missing-data-check\n" in message.text
    assert "check meter-ingest activation and the MQTT credential" in message.text
    time.sleep(20)
    immediate = [m for m in harness.mock.containing(needle) if "Error repeated" not in m.text]
    assert len(immediate) == 1
    trigger_rows = harness.db.all(
        "SELECT count(*) AS n FROM error_log WHERE workflow_name = 'meter-ingest'"
    )
    harness.record(
        "A5-real",
        {
            "handler_called_by_trigger_failure": trigger_rows[0]["n"] > 0,
            "fleet_watchdog_message": True,
            "no_data_incidents_meanwhile": harness.db.value(
                "SELECT count(*) FROM incidents WHERE type = 'no_data'"
            ),
        },
    )


@pytest.mark.skipif(HOST_STEP != "a5r", reason="needs the MQTT password restored")
def test_a5_ingestion_recovers_after_the_credential_is_repaired(harness: Harness) -> None:
    harness.wait_for_data(180)
    wait_until(
        lambda: harness.db.value("SELECT count(*) FROM incidents WHERE status = 'open'") == 0,
        120,
        "all no-data incidents to resolve",
        3,
    )
