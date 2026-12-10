"""Daily report and error digest: each is run once by run-tests.ps1 (n8n execute).

``prepare`` seeds yesterday's incident and error rows; the other two tests read the
message that the workflow sent to the mock.
"""

from __future__ import annotations

from tests.harness import Harness, wait_until


def test_reports_prepare(harness: Harness) -> None:
    harness.clean_slate()
    harness.db.all(
        "INSERT INTO incidents (meter_id, type, status, started_at, detected_at, resolved_at, "
        "resolution) SELECT 'meter-03', 'frozen_meter', 'resolved', t, t, "
        "t + INTERVAL '1 minute', 'recovered' FROM ("
        "SELECT (((now() AT TIME ZONE 'Europe/Warsaw')::date - 1) + TIME '12:00') "
        "AT TIME ZONE 'Europe/Warsaw' AS t) AS x"
    )
    for workflow, node, message, count in (
        ("wf-alpha", "Node A", "boom alpha", 2),
        ("wf-beta", "Node B", "boom beta", 1),
    ):
        for _ in range(count):
            harness.db.all(
                "INSERT INTO error_log (ts, workflow_name, node_name, error_message, fingerprint, "
                "source, environment) VALUES (now() - INTERVAL '1 hour', %s, %s, %s, md5(%s), "
                "'execution', 'demo')",
                (workflow, node, message, workflow),
            )


def test_daily_report_message(harness: Harness) -> None:
    found = wait_until(lambda: harness.mock.containing("Daily energy report"), 30, "the report")
    text = found[0].text
    assert text.startswith("Daily energy report [demo], 20"), text
    assert "Consumption per line:" in text
    assert "Incidents by type:\n- Frozen meter: 1" in text, text
    assert "Meters with most incidents:\n" in text and "(meter-03): 1" in text, text
    assert len(found) == 1


def test_digest_message(harness: Harness) -> None:
    found = wait_until(lambda: harness.mock.containing("n8n error digest"), 30, "the digest")
    text = found[0].text
    assert text.startswith("n8n error digest [demo], last 24 hours\n"), text
    assert "Total errors: 3" in text, text
    assert "- wf-alpha: 2" in text and "- wf-beta: 1" in text
    assert "1. 2x wf-alpha / Node A: boom alpha" in text, text
    assert len(found) == 1
