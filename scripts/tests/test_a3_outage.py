"""A3: Telegram is down during an incident and its recovery.

To keep the run short the test moves ``next_attempt_at`` to "now" after it has
read the planned backoff; the backoff values themselves are the real ones.
"""

from __future__ import annotations

from functools import partial

from tests.harness import Harness, wait_until


def test_a3_alert_and_recovery_arrive_once_in_order_and_escalation_is_emailed(
    clean: Harness,
) -> None:
    clean.wait_for_data()
    clean.mock.set_modes(telegram="500")
    clean.broker.inject("meter-07", "voltage_sag", 10)
    incident_id = clean.wait_for_incident("meter-07", "voltage_out_of_range", 40)["id"]

    def alert_row(attempts: int) -> dict[str, object] | None:
        row = clean.db.all(
            "SELECT attempts, extract(epoch FROM next_attempt_at - clock_timestamp()) AS planned "
            "FROM notifications WHERE incident_id = %s AND kind = 'alert' "
            "AND status = 'pending' AND attempts >= %s",
            (incident_id, attempts),
        )
        return row[0] if row else None

    # watch from the first failure on: the backoffs are short at the beginning
    backoffs: list[int] = []
    for attempt in range(1, 6):
        row = wait_until(partial(alert_row, attempt), 60, f"failed attempt {attempt}", 0.5)
        assert row is not None
        assert row["attempts"] == attempt, f"attempt {attempt} was not observed: {row}"
        backoffs.append(round(float(str(row["planned"]))))
        if attempt < 5:
            clean.db.all(
                "UPDATE notifications SET next_attempt_at = clock_timestamp() "
                "WHERE incident_id = %s AND kind = 'alert' AND status = 'pending'",
                (incident_id,),
            )
    for expected, actual in zip((15, 30, 60, 120, 240), backoffs, strict=True):
        assert expected - 5 <= actual <= expected, backoffs

    wait_until(
        lambda: clean.db.one("SELECT status FROM incidents WHERE id = %s", (incident_id,))["status"]
        == "resolved",
        60,
        "the incident to resolve during the outage",
    )
    # the recovery waits behind the undelivered alert
    recovery = clean.db.notifications(incident_id)["recovery"]
    assert recovery["status"] == "pending" and recovery["attempts"] == 0

    needle = f"Alert delivery failing for incident #{incident_id}"
    emails = wait_until(lambda: clean.mail.containing(needle), 90, "the escalation email")
    assert "Workflow: alert-dispatch" in emails[0]["text"]
    assert clean.mock.messages(delivered_only=True) == []

    clean.mock.set_modes(telegram="ok")
    clean.db.all(
        "UPDATE notifications SET next_attempt_at = clock_timestamp() "
        "WHERE incident_id = %s AND kind = 'alert' AND status = 'pending'",
        (incident_id,),
    )
    clean.wait_for_delivery(incident_id, "alert", 60)
    clean.wait_for_delivery(incident_id, "recovery", 60)

    delivered = [m for m in clean.mock.messages(True) if m.about_incident(incident_id)]
    assert [m.text.split(" ")[0] for m in delivered] == ["ALERT", "RECOVERED:"]
    assert len(clean.mail.containing(needle)) == 1
    assert len(clean.mock.ai_requests()) == 1, "retries of a send must not call the AI again"
    clean.record("A3", {"planned_backoff_s": backoffs})
