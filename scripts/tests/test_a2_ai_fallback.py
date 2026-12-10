"""A2: whatever goes wrong with the AI, the alert arrives without AI text.

``test_a2_empty_key`` runs only when run-tests.ps1 has applied a configuration
without an Anthropic key (``AI_DISABLED=true``).
"""

from __future__ import annotations

import itertools
import os

import pytest

from tests.harness import Harness, Message, wait_until

AI_DISABLED = os.environ.get("AI_DISABLED") == "true"

# mode, meter, expected ai_status, expected HTTP status, expected number of calls
CASES = (
    ("invalid_json", "meter-01", "invalid", 200, 1),
    ("wrong_enum", "meter-02", "invalid", 200, 1),
    ("500", "meter-03", "error", 500, 3),
    ("401", "meter-04", "error", 401, 1),
    ("timeout", "meter-05", "error", None, 3),
)


def run_sag(harness: Harness, meter_id: str) -> tuple[dict[str, object], Message, Message]:
    """One short voltage sag; returns the incident, the alert and the recovery."""
    harness.broker.inject(meter_id, "voltage_sag", 10)
    incident = harness.wait_for_incident(meter_id, "voltage_out_of_range", 40)
    harness.wait_for_delivery(incident["id"], "alert", 120)
    harness.wait_for_delivery(incident["id"], "recovery", 60)
    messages = [m for m in harness.mock.messages(True) if m.about_incident(incident["id"])]
    assert len(messages) == 2, [m.text for m in messages]
    stored = harness.db.one("SELECT * FROM incidents WHERE id = %s", (incident["id"],))
    return stored, messages[0], messages[1]


def assert_rule_based(alert: Message) -> None:
    assert alert.text.startswith("ALERT [MEDIUM, rule-based] Voltage out of range\n"), alert.text
    assert "Probable cause" not in alert.text and "Recommendation" not in alert.text
    assert "Dashboard: " in alert.text


@pytest.mark.skipif(AI_DISABLED, reason="the key is empty in this configuration")
@pytest.mark.parametrize(("mode", "meter_id", "ai_status", "http_status", "calls"), CASES)
def test_a2_ai_failure_falls_back(
    clean: Harness, mode: str, meter_id: str, ai_status: str, http_status: int | None, calls: int
) -> None:
    clean.wait_for_data()
    clean.mock.set_modes(anthropic=mode)

    incident, alert, recovery = run_sag(clean, meter_id)

    assert_rule_based(alert)
    assert recovery.text.startswith("RECOVERED: ")
    assert incident["ai_status"] == ai_status
    assert incident["severity"] is None and incident["recommendation"] is None
    row = clean.db.one("SELECT * FROM ai_calls WHERE incident_id = %s", (incident["id"],))
    assert (row["result"], row["http_status"]) == (ai_status, http_status)
    wait_until(lambda: len(clean.mock.ai_requests()) >= calls, 30, f"{calls} AI calls")
    requests = clean.mock.ai_requests()
    assert len(requests) == calls
    assert all(r["has_api_key"] and r["anthropic_version"] == "2023-06-01" for r in requests)
    if calls == 3:
        gaps = [b["received_at"] - a["received_at"] for a, b in itertools.pairwise(requests)]
        assert gaps[1] - gaps[0] > 2, f"the pause between retries must grow: {gaps}"
        clean.record("A2", {"mode": mode, "retry_gaps_s": [round(g, 1) for g in gaps]})
    assert clean.db.all("SELECT * FROM error_log") == []


@pytest.mark.skipif(not AI_DISABLED, reason="needs a configuration without an Anthropic key")
def test_a2_empty_key(clean: Harness) -> None:
    clean.wait_for_data()
    incident, alert, _ = run_sag(clean, "meter-06")
    assert_rule_based(alert)
    assert incident["ai_status"] == "disabled"
    assert clean.mock.ai_requests() == []
    assert clean.db.all("SELECT * FROM ai_calls") == []
