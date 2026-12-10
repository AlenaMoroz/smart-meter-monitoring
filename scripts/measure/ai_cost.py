"""AI tokens and cost per 100 incidents (design.md section 9).

Creates incidents of mixed types, at most one at a time per meter, and sums the
tokens of ``ai_calls``. Failed attempts that were retried return no usage and are
not billed by the API, so the stored row of the last attempt is what counts.
Prices are passed in; nothing is assumed. Tokens of the mock are not real.

Usage: ``python -m measure.ai_cost --count 100 --price-in 0 --price-out 0 --price-date D``
"""

from __future__ import annotations

import argparse
from functools import partial

from measure.common import target, write_result
from tests.harness import METERS, Harness, wait_until

# anomaly -> duration that is just long enough to open an incident
MIX = (
    ("voltage_sag", 5),
    ("phase_loss", 5),
    ("power_spike", 15),
    ("frozen", 40),
    ("data_gap", 75),
)


def recoveries_sent(harness: Harness, expected: int) -> bool:
    """At least ``expected`` recovery messages were delivered."""
    query = "SELECT count(*) FROM notifications WHERE kind = 'recovery' AND status = 'sent'"
    return int(harness.db.value(query)) >= expected


def create_incidents(harness: Harness, count: int) -> None:
    """Inject in batches of ten and wait until each batch is analysed and resolved."""
    done = 0
    batch_number = 0
    while done < count:
        batch = min(len(METERS), count - done)
        for position in range(batch):
            anomaly, duration = MIX[(done + position) % len(MIX)]
            # shift by batch, so every meter sees every type
            meter_id = METERS[(position + batch_number) % len(METERS)]
            harness.broker.inject(meter_id, anomaly, duration)
        done += batch
        batch_number += 1
        wait_until(
            partial(recoveries_sent, harness, done), 300, f"{done} incidents to be resolved", 3
        )
        print(f"{done}/{count} incidents", flush=True)


def main() -> None:
    """Entry point."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--count", type=int, default=100)
    parser.add_argument("--price-in", type=float, help="USD per million input tokens")
    parser.add_argument("--price-out", type=float, help="USD per million output tokens")
    parser.add_argument("--price-date", help="date the prices were read")
    args = parser.parse_args()

    harness = Harness.create()
    try:
        harness.clean_slate()
        harness.wait_for_warmup()
        create_incidents(harness, args.count)
        totals = harness.db.one(
            "SELECT count(*) AS calls, count(*) FILTER (WHERE result = 'ok') AS ok, "
            "coalesce(sum(input_tokens), 0) AS input_tokens, "
            "coalesce(sum(output_tokens), 0) AS output_tokens, "
            "max(model) AS model FROM ai_calls"
        )
        incidents = harness.db.value("SELECT count(*) FROM incidents")
        by_type = harness.db.all("SELECT type, count(*) AS n FROM incidents GROUP BY type")
        result: dict[str, object] = {
            "incidents": incidents,
            "by_type": {row["type"]: row["n"] for row in by_type},
            **totals,
            "tokens_are_real": target("MEASURE_AI") == "real",
        }
        if args.price_in is not None and args.price_out is not None and incidents:
            cost = (
                totals["input_tokens"] * args.price_in + totals["output_tokens"] * args.price_out
            ) / 1_000_000
            result |= {
                "price_usd_per_mtok": {"input": args.price_in, "output": args.price_out},
                "price_date": args.price_date,
                "cost_usd_per_100_incidents": round(cost * 100 / incidents, 4),
            }
        write_result(harness, "ai-cost", result)
    finally:
        harness.broker.control("clear_all")
        harness.close()


if __name__ == "__main__":
    main()
