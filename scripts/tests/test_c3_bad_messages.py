"""C3: broken messages are logged as rejected and do not break ingestion."""

from __future__ import annotations

import json
import time

from simulator.model import BadVariant, topic_for
from smm_common.settings import utc_iso
from tests.harness import Harness, wait_until

SIMULATOR_VARIANTS = {
    BadVariant.NOT_JSON: ("invalid_json", "meter-02"),
    BadVariant.MISSING_FIELD: ("missing_field", "meter-02"),
    BadVariant.STRING_NUMBER: ("wrong_type", "meter-02"),
    BadVariant.OUT_OF_RANGE: ("out_of_range", "meter-02"),
    BadVariant.UNKNOWN_METER: ("unknown_meter", "meter-99"),
    BadVariant.METER_MISMATCH: ("meter_mismatch", "meter-02"),
}


def test_c3_every_broken_message_is_rejected_with_its_reason(clean: Harness) -> None:
    clean.wait_for_data()
    started = clean.db.now()

    for variant in SIMULATOR_VARIANTS:
        clean.broker.control("inject", "meter-02", "bad_message", variant=variant)
    expected = [(topic_for(meter), reason) for reason, meter in SIMULATOR_VARIANTS.values()]

    # payloads that mosquitto_pub cannot send, published by the harness itself
    meter_id = "meter-04"
    nul = b'{"meter_id":"meter-04",\x00\x00"ts":"x"}'
    oversize = json.dumps({"meter_id": meter_id, "ts": utc_iso(), "padding": "x" * 10_240})
    extra = [
        (nul, "invalid_json"),
        (oversize.encode(), "payload_too_large"),
        (b"\xff\xfe\x80 not utf-8", "invalid_json"),
        (b"", "invalid_json"),
    ]
    for payload, reason in extra:
        clean.broker.publish(topic_for(meter_id), payload)
        expected.append((topic_for(meter_id), reason))

    wait_until(
        lambda: clean.db.value("SELECT count(*) FROM rejected_messages") >= len(expected),
        30,
        f"{len(expected)} rejected rows",
    )
    time.sleep(5)
    rows = clean.db.all("SELECT topic, reason, detail, length(payload) AS n FROM rejected_messages")
    for row in rows:
        print(row)
    assert sorted((r["topic"], r["reason"]) for r in rows) == sorted(expected)
    assert all((r["n"] or 0) <= 1000 for r in rows)

    # the next valid readings are stored and no execution failed
    after = clean.db.now()
    wait_until(lambda: clean.meters_reporting(after) == 10, 30, "readings after the bad messages")
    time.sleep(5)
    errors = clean.db.all("SELECT workflow_name, node_name, error_message FROM error_log")
    assert errors == [], errors
    assert clean.db.value("SELECT count(*) FROM incidents") == 0
    assert clean.mock.messages() == []
    clean.record(
        "C3",
        {"rejected": len(rows), "seconds": round((clean.db.now() - started).total_seconds())},
    )
