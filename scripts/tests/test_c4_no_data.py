"""C4: a stopped simulator raises one "no data" alert per meter, then one recovery each.

Two steps, because run-tests.ps1 stops and starts the simulator container in
between. ``STOPPED_AT`` is the epoch time just before the stop.
"""

from __future__ import annotations

import os
import time
from datetime import UTC, datetime

import pytest

from tests.harness import METERS, Harness, Message, wait_until


@pytest.fixture(scope="module", autouse=True)
def only_with_host_control() -> None:
    if not os.environ.get("STOPPED_AT"):
        pytest.skip("run through scripts/run-tests.ps1, which stops the simulator")


def handler_messages(harness: Harness) -> list[Message]:
    """Messages of the fleet watchdog: with every meter silent, ingestion itself looks down.

    The first one is immediate; repeats within the window arrive as one summary.
    """
    found = harness.mock.containing("No telemetry from any meter")
    assert len([m for m in found if "Error repeated" not in m.text]) <= 1, [m.text for m in found]
    return found


def test_c4_prepare(harness: Harness) -> None:
    """Run before the stop: clean data and all meters reporting."""
    if os.environ.get("STOPPED_AT") != "0":
        pytest.skip("preparation step only")
    harness.clean_slate()
    harness.wait_for_data()


def test_c4_one_no_data_alert_per_meter_within_75_s(harness: Harness) -> None:
    stopped = float(os.environ["STOPPED_AT"])
    if stopped == 0:
        pytest.skip("preparation step only")

    def delivered() -> bool:
        return len(harness.mock.containing("] No data")) >= 10

    wait_until(delivered, max(1.0, stopped + 75 - time.time()), "10 no-data alerts within 75 s")
    last = max(m.received_at for m in harness.mock.containing("] No data"))
    time.sleep(35)  # two more checker runs: nothing may be added

    incidents = harness.db.incidents()
    assert sorted((i["meter_id"], i["type"], i["status"]) for i in incidents) == [
        (meter, "no_data", "open") for meter in METERS
    ]
    messages = harness.mock.messages()
    others = handler_messages(harness)
    assert len(messages) - len(others) == 10, [m.text.splitlines()[0] for m in messages]
    for incident in incidents:
        assert sum(m.about_incident(incident["id"]) for m in messages) == 1
    harness.record(
        "C4",
        {"stop_to_last_alert_s": round(last - stopped, 1), "fleet_watchdog_messages": len(others)},
    )


def test_c4_one_recovery_per_meter_after_restart(harness: Harness) -> None:
    if os.environ.get("STOPPED_AT") == "0" or not os.environ.get("RESTARTED_AT"):
        pytest.skip("needs the restarted simulator")
    restarted = datetime.fromtimestamp(float(os.environ["RESTARTED_AT"]), UTC)

    wait_until(
        lambda: len(harness.mock.containing("RECOVERED: No data")) >= 10, 90, "10 recoveries"
    )
    time.sleep(30)

    incidents = harness.db.incidents()
    assert len(incidents) == 10
    assert all(i["status"] == "resolved" and i["type"] == "no_data" for i in incidents)
    messages = harness.mock.messages()
    others = handler_messages(harness)
    assert len(messages) - len(others) == 20, [m.text.splitlines()[0] for m in messages]
    for incident in incidents:
        assert sum(m.about_incident(incident["id"]) for m in messages) == 2

    # the saved register never went backwards over the restart
    backwards = harness.db.all(
        "SELECT meter_id, ts, energy_kwh, previous FROM ("
        " SELECT meter_id, ts, energy_kwh,"
        " lag(energy_kwh) OVER (PARTITION BY meter_id ORDER BY ts) AS previous"
        " FROM meter_readings WHERE ts > %s - INTERVAL '5 minutes') AS r "
        "WHERE energy_kwh < previous",
        (restarted,),
    )
    assert backwards == [], backwards
