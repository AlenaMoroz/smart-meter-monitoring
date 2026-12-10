"""C2: each of the five anomalies gives exactly one alert and one recovery.

``C2_ROUNDS`` (default 3) repeats the set on rotating meters. The five anomalies
of a round run at the same time on five different meters.
"""

from __future__ import annotations

import os
import time
from dataclasses import dataclass

import pytest

from tests.harness import METERS, Harness, wait_until

ROUNDS = int(os.environ.get("C2_ROUNDS", "3"))
QUIET_AFTER_S = 60


@dataclass(frozen=True)
class Scenario:
    anomaly: str
    incident_type: str
    title: str
    duration_s: int


SCENARIOS = (
    Scenario("power_spike", "power_anomaly", "Power anomaly", 60),
    Scenario("voltage_sag", "voltage_out_of_range", "Voltage out of range", 60),
    Scenario("phase_loss", "phase_loss", "Phase loss", 60),
    Scenario("frozen", "frozen_meter", "Frozen meter", 60),
    Scenario("data_gap", "no_data", "No data", 90),
)


@pytest.mark.parametrize("round_number", range(ROUNDS))
def test_c2_one_alert_and_one_recovery_per_anomaly(clean: Harness, round_number: int) -> None:
    clean.wait_for_warmup()
    offset = (round_number * len(SCENARIOS)) % len(METERS)
    plan = {METERS[(offset + i) % len(METERS)]: s for i, s in enumerate(SCENARIOS)}

    for meter_id, scenario in plan.items():
        clean.broker.inject(meter_id, scenario.anomaly, scenario.duration_s)

    def all_done() -> bool:
        return int(
            clean.db.value(
                "SELECT count(*) FROM notifications WHERE kind = 'recovery' AND status = 'sent'"
            )
        ) >= len(plan)

    try:
        wait_until(all_done, 200, "five delivered recoveries", 2)
    finally:
        # diagnostics for a failed round
        for row in clean.db.incidents():
            print(row["id"], row["meter_id"], row["type"], row["status"], row["ai_status"])
    time.sleep(QUIET_AFTER_S)

    incidents = clean.db.incidents()
    assert sorted((i["meter_id"], i["type"]) for i in incidents) == sorted(
        (meter_id, s.incident_type) for meter_id, s in plan.items()
    )
    messages = clean.mock.messages()
    assert all(m.delivered for m in messages), "no failed sends expected"
    assert len(messages) == 2 * len(plan), [m.text.splitlines()[0] for m in messages]

    for incident in incidents:
        scenario = plan[incident["meter_id"]]
        assert incident["status"] == "resolved" and incident["resolution"] == "recovered"
        alert, recovery = sorted(
            (m for m in messages if m.about_incident(incident["id"])), key=lambda m: m.seq
        )
        assert alert.text.startswith(f"ALERT [HIGH] {scenario.title}\n"), alert.text
        assert recovery.text.startswith(f"RECOVERED: {scenario.title}\n"), recovery.text
        for expected in (
            f"Meter: {incident['meter_id']} (Line {int(incident['meter_id'][-2:])})",
            "Started: ",
            "Probable cause: MOCK",
            "Recommendation: MOCK",
            f"/d/meter-overview/meter-overview?orgId=1&var-meter={incident['meter_id']}&from=",
        ):
            assert expected in alert.text, f"missing {expected!r} in {alert.text}"
        assert "Duration: " in recovery.text and "Values now: L1" in recovery.text
        assert alert.parse_mode == "HTML" and "n8n" not in alert.text.lower()

    # the fleet watchdog stays quiet while ingestion works
    assert clean.mock.containing("No telemetry from any meter") == []

    # AI only for new incidents: one call per alert, none for recoveries
    assert len(clean.mock.ai_requests()) == len(plan)
    assert clean.db.value("SELECT count(*) FROM ai_calls WHERE result = 'ok'") == len(plan)

    latency = clean.db.all(
        "SELECT i.type, round(extract(epoch FROM n.sent_at - i.detected_at)::numeric, 2) AS s "
        "FROM incidents i JOIN notifications n ON n.incident_id = i.id AND n.kind = 'alert'"
    )
    clean.record(
        "C2",
        {
            "round": round_number + 1,
            "detected_to_sent_s": {row["type"]: float(row["s"]) for row in latency},
        },
    )
