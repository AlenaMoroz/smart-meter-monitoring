"""MQTT publish to Telegram latency (design.md section 9).

Latency = ``notifications.sent_at`` minus the timestamp of the sample that opened
the incident. With a mocked Telegram the arrival time at the mock is reported too.

Usage: ``python -m measure.latency --count 30``
"""

from __future__ import annotations

import argparse
import random
import time
from datetime import datetime
from functools import partial

from measure.common import summarize, target, write_result
from tests.harness import METERS, Harness, wait_until


def is_idle(harness: Harness, meter_id: str) -> bool:
    """The meter has no open incident."""
    return not harness.db.all(
        "SELECT 1 FROM incidents WHERE meter_id = %s AND status = 'open'", (meter_id,)
    )


def measure(harness: Harness, count: int) -> dict[str, object]:
    """Inject ``count`` one-sample voltage sags, one at a time."""
    interval = harness.config.interval_s
    sent_latency: list[float] = []
    mock_latency: list[float] = []
    rng = random.Random(1)

    for number in range(count):
        meter_id = METERS[number % len(METERS)]
        wait_until(partial(is_idle, harness, meter_id), 90, f"{meter_id} to have no open incident")
        last_id = harness.db.value("SELECT coalesce(max(id), 0) FROM incidents")
        harness.broker.inject(meter_id, "voltage_sag", interval)

        query = (
            "SELECT i.id, i.open_values ->> 'ts' AS ts, n.sent_at FROM incidents i "
            "JOIN notifications n ON n.incident_id = i.id AND n.kind = 'alert' "
            "WHERE i.id > %s AND i.meter_id = %s AND i.type = 'voltage_out_of_range' "
            "AND n.status = 'sent'"
        )
        row = wait_until(
            partial(harness.db.all, query, (last_id, meter_id)),
            120,
            f"the alert of {meter_id}",
            0.5,
        )[0]
        published = datetime.fromisoformat(row["ts"])
        sent_latency.append((row["sent_at"] - published).total_seconds())
        if target("MEASURE_TELEGRAM") == "mock":
            arrived = [m for m in harness.mock.messages(True) if m.about_incident(row["id"])]
            mock_latency.append(arrived[0].received_at - published.timestamp())
        print(f"{number + 1}/{count} {meter_id}: {sent_latency[-1]:.3f} s", flush=True)
        # a random offset, so the samples do not lock onto the 15 s sweeper
        time.sleep(rng.uniform(1, 4))

    result: dict[str, object] = {"publish_to_sent_s": summarize(sent_latency)}
    if mock_latency:
        result["publish_to_mock_arrival_s"] = summarize(mock_latency)
    ai = harness.db.all("SELECT result, count(*) AS n FROM ai_calls GROUP BY result")
    result["ai_calls"] = {row["result"]: row["n"] for row in ai}
    return result


def main() -> None:
    """Entry point."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--count", type=int, default=30)
    args = parser.parse_args()
    harness = Harness.create()
    try:
        harness.clean_slate()
        harness.wait_for_data()
        write_result(harness, "latency", measure(harness, args.count))
    finally:
        harness.broker.control("clear_all")
        harness.close()


if __name__ == "__main__":
    main()
