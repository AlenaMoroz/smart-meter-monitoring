"""Highest message rate that is stored without lag (design.md section 9).

Temporary meters ``load-0001...`` publish normal data every 5 s. A step passes
when every published message is stored, p95 of ``received_at - ts`` is below 2 s
and the lag does not grow during the step. The ramp stops at the first failure.
Run with Telegram mocked and AI disabled.

Usage: ``python -m measure.throughput --rates 10,25,50,100,200 --seconds 120``
"""

from __future__ import annotations

import argparse
import json
import time
from dataclasses import dataclass
from datetime import UTC, datetime

from measure.common import percentile, write_result
from simulator.model import Meter, topic_for
from smm_common.settings import utc_iso
from tests.cleanup import remove_load_meters
from tests.harness import Harness

METER_INTERVAL_S = 5.0
P95_LIMIT_S = 2.0
DRAIN_LIMIT_S = 20.0


@dataclass
class Fleet:
    """Load meters publishing evenly spread over the interval."""

    harness: Harness
    meters: list[Meter]
    index: int = 0
    next_due: float = 0.0

    def grow(self, size: int) -> None:
        """Register and add meters up to ``size``."""
        for number in range(len(self.meters) + 1, size + 1):
            meter_id = f"load-{number:04d}"
            self.harness.db.all(
                "INSERT INTO meters (meter_id, line_name, active) VALUES (%s, %s, true) "
                "ON CONFLICT (meter_id) DO UPDATE SET active = true",
                (meter_id, f"Load test {number}"),
            )
            self.meters.append(Meter.create(meter_id, 7, METER_INTERVAL_S))

    def publish_for(self, seconds: float) -> int:
        """Publish at the fleet's rate. Returns the number of messages sent."""
        spacing = METER_INTERVAL_S / len(self.meters)
        end = time.monotonic() + seconds
        self.next_due = max(self.next_due, time.monotonic())
        sent = 0
        while self.next_due < end:
            delay = self.next_due - time.monotonic()
            if delay > 0:
                time.sleep(delay)
            meter = self.meters[self.index % len(self.meters)]
            payload = meter.tick(time.time(), utc_iso()).payload
            self.harness.broker.client.publish(
                topic_for(meter.meter_id), json.dumps(payload), qos=1
            )
            self.index += 1
            self.next_due += spacing
            sent += 1
        return sent


def stored(harness: Harness, since: datetime, until: datetime) -> list[float]:
    """Lag in seconds of every load reading with a timestamp in the window, by time."""
    rows = harness.db.all(
        "SELECT extract(epoch FROM received_at - ts) AS lag FROM meter_readings "
        "WHERE meter_id LIKE 'load-%%' AND ts >= %s AND ts < %s ORDER BY ts",
        (since, until),
    )
    return [float(row["lag"]) for row in rows]


def run_step(fleet: Fleet, rate: float, seconds: float) -> dict[str, object]:
    """One step of the ramp."""
    fleet.grow(round(rate * METER_INTERVAL_S))
    fleet.next_due = 0.0
    fleet.publish_for(METER_INTERVAL_S)  # let new meters join before counting

    since = datetime.now(UTC)
    started = time.monotonic()
    published = fleet.publish_for(seconds)
    achieved = published / (time.monotonic() - started)
    until = datetime.now(UTC)

    # keep the load up while the backlog drains, so the fleet never looks silent
    drain_start = time.monotonic()
    lags = stored(fleet.harness, since, until)
    while len(lags) < published and time.monotonic() - drain_start < DRAIN_LIMIT_S:
        fleet.publish_for(2)
        lags = stored(fleet.harness, since, until)

    third = len(lags) // 3
    first = percentile(lags[:third], 0.95) if third else float("inf")
    last = percentile(lags[-third:], 0.95) if third else float("inf")
    p95 = percentile(lags, 0.95) if lags else float("inf")
    growing = last > first * 1.5 and last - first > 0.5
    result: dict[str, object] = {
        "target_msg_s": rate,
        "achieved_publish_msg_s": round(achieved, 1),
        "published": published,
        "stored": len(lags),
        "p95_lag_s": round(p95, 3),
        "max_lag_s": round(max(lags), 3) if lags else None,
        "p95_first_third_s": round(first, 3),
        "p95_last_third_s": round(last, 3),
        "passed": len(lags) == published
        and p95 < P95_LIMIT_S
        and not growing
        and achieved >= rate * 0.95,
    }
    print(result, flush=True)
    return result


def main() -> None:
    """Entry point."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rates", default="10,25,50,100,200", help="messages per second")
    parser.add_argument("--seconds", type=float, default=120, help="length of one step")
    args = parser.parse_args()
    rates = sorted(float(r) for r in args.rates.split(","))

    harness = Harness.create()
    fleet = Fleet(harness, [])
    steps: list[dict[str, object]] = []
    try:
        remove_load_meters(harness.db)
        harness.clean_slate()
        harness.wait_for_data()
        for rate in rates:
            steps.append(run_step(fleet, rate, args.seconds))
            if not steps[-1]["passed"]:
                break
        passed = [s["target_msg_s"] for s in steps if s["passed"]]
        write_result(
            harness,
            "throughput",
            {
                "step_seconds": args.seconds,
                "background": "the 10 simulator meters (2 msg/s); the server is shared",
                "highest_passing_msg_s": max(passed, default=None),  # type: ignore[type-var]
                # without a failed step this is only "no limit found up to the top rate tested"
                "limit_found": any(not s["passed"] for s in steps),
                "conclusion": (
                    "limit found: the step after the highest passing rate failed"
                    if any(not s["passed"] for s in steps)
                    else "no limit found: every tested rate passed, so the capacity is at least "
                    "the highest tested rate (not a measured maximum)"
                ),
                "incidents_during_run": harness.db.value("SELECT count(*) FROM incidents"),
                "errors_during_run": harness.db.value("SELECT count(*) FROM error_log"),
                "steps": steps,
            },
        )
    finally:
        if fleet.meters:
            # deactivate while still publishing: no "no_data" alert per load meter
            harness.db.all("UPDATE meters SET active = false WHERE meter_id LIKE 'load-%%'", ())
            fleet.next_due = 0.0
            fleet.publish_for(METER_INTERVAL_S)
            time.sleep(DRAIN_LIMIT_S)
            remove_load_meters(harness.db)
        harness.close()


if __name__ == "__main__":
    main()
