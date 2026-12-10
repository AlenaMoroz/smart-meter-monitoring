"""C1: after setup and ``docker compose up`` data arrives and Grafana can query it.

The database already exists on the shared stack, so "no smm objects" is not
reproduced here. run-tests.ps1 recreates the case containers just before this
test and passes the start time in ``STARTED_AT``.
"""

from __future__ import annotations

import os
from datetime import UTC, datetime

from tests.harness import Harness, http_json, wait_until


def test_c1_data_for_all_meters_and_grafana_within_120_s(harness: Harness) -> None:
    started = (
        datetime.fromtimestamp(float(os.environ["STARTED_AT"]), UTC)
        if os.environ.get("STARTED_AT")
        else harness.db.now()
    )

    def remaining() -> float:
        return max(1.0, 120 - (harness.db.now() - started).total_seconds())

    wait_until(lambda: harness.meters_reporting(started) == 10, remaining(), "10 meters", 2)

    query = {
        "from": "now-5m",
        "to": "now",
        "queries": [
            {
                "refId": "A",
                "datasource": {"uid": "meter-db"},
                "format": "table",
                "rawSql": "SELECT count(DISTINCT meter_id) AS meters FROM meter_readings "
                "WHERE ts > now() - INTERVAL '1 minute' AND meter_id LIKE 'meter-%'",
            }
        ],
    }

    def grafana_meters() -> bool:
        result = http_json("POST", f"{harness.config.grafana_url}/api/ds/query", query)
        frames = result["results"]["A"]["frames"]
        return bool(frames) and frames[0]["data"]["values"][0][0] == 10

    wait_until(grafana_meters, remaining(), "Grafana to return rows for 10 meters", 3)

    dashboard = http_json("GET", f"{harness.config.grafana_url}/api/dashboards/uid/meter-overview")
    assert dashboard["dashboard"]["uid"] == "meter-overview"
    harness.record(
        "C1", {"seconds_until_data": round((harness.db.now() - started).total_seconds())}
    )


def test_a4c_fleet_watchdog_gives_one_handler_message_for_silent_ingestion(
    harness: Harness,
) -> None:
    """The fleet stayed silent after setup.ps1 (run-tests.ps1 waits before ``docker compose up``).

    The checker must have reported it once: after the startup grace of 180 s, as one
    message about "No telemetry from any meter" (repeats only join a summary).
    """
    setup_done = float(os.environ["SETUP_DONE_AT"])
    needle = "No telemetry from any meter"
    messages = [m for m in harness.mock.containing(needle) if m.received_at >= setup_done - 150]
    immediate = [m for m in messages if "Error repeated" not in m.text]
    assert len(immediate) == 1, [m.text for m in harness.mock.messages()]
    text = immediate[0].text
    assert "Workflow: meter-missing-data-check\n" in text and "Node: No Telemetry At All\n" in text
    seconds = immediate[0].received_at - setup_done
    # reported while ingestion was still silent
    assert seconds <= float(os.environ.get("C1_DELAY_S", "240")) + 30, seconds
    harness.record("A4c", {"handler_message_after_setup_s": round(seconds)})
