"""Remove test leftovers from ``smm_metering`` before the real configuration returns.

Pending test notifications must never reach a real Telegram chat.
"""

from __future__ import annotations

import sys

from tests.harness import Database


def remove_load_meters(db: Database) -> None:
    """Delete the temporary meters of the throughput measurement and their rows."""
    for statement in (
        "UPDATE meters SET active = false WHERE meter_id LIKE 'load-%%'",
        "DELETE FROM incidents WHERE meter_id LIKE 'load-%%'",
        "DELETE FROM detector_state WHERE meter_id LIKE 'load-%%'",
        "DELETE FROM meter_state WHERE meter_id LIKE 'load-%%'",
        "DELETE FROM meter_readings WHERE meter_id LIKE 'load-%%'",
        "DELETE FROM rejected_messages WHERE topic LIKE 'meters/load-%%'",
        "DELETE FROM meters WHERE meter_id LIKE 'load-%%'",
    ):
        db.all(statement, ())


def main() -> None:
    """Delete incidents, notifications, error log and load meters.

    ``--fresh`` also forgets which meters were heard and the checker heartbeat, as
    on a first installation (the C1 and A4c tests).
    """
    fresh = "--fresh" in sys.argv[1:]
    db = Database()
    try:
        remove_load_meters(db)
        db.reset_case_data()
        if fresh:
            db.all("DELETE FROM meter_state")
            db.all("DELETE FROM monitor_heartbeat")
    finally:
        db.close()
    print("test data removed from smm_metering")


if __name__ == "__main__":
    main()
