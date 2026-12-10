"""A4a and A4b: the Telegram relay (design 2.11).

A4a: Telegram never answers. The mock holds every request for MOCK_TIMEOUT_DELAY_S,
longer than the 10 s request timeout of the callers. The mock records a request when
it arrives, so the number of records shows how many sends were really started.
A4b: the relay workflow is inactive, or is called from outside the n8n container.
run-tests.ps1 unpublishes and publishes the relay between the A4b steps.
"""

from __future__ import annotations

import time
import urllib.error
import urllib.request
from functools import partial

from tests.harness import Harness, WaitTimeout, wait_until
from tests.test_error_handler import tag

SEND_TRIES = 3  # HTTP tries per send in alert-dispatch


def relay_status(harness: Harness, headers: dict[str, str] | None = None) -> int:
    """HTTP status of a POST to the relay from the tests container (not 127.0.0.1)."""
    request = urllib.request.Request(
        f"{harness.config.n8n_url}/webhook/smm-telegram-send",
        data=b'{"text": "A4b probe must never be delivered"}',
        method="POST",
        headers={"Content-Type": "application/json", **(headers or {})},
    )
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            return int(response.status)
    except urllib.error.HTTPError as exc:
        return int(exc.code)


def alerts_about(harness: Harness, incident_id: int) -> list[object]:
    return [
        m
        for m in harness.mock.messages(delivered_only=False)
        if m.text.startswith("ALERT") and m.about_incident(incident_id)
    ]


def test_a4a_unanswered_telegram_fails_after_about_40_s_and_escalates_once(clean: Harness) -> None:
    clean.wait_for_data()
    clean.mock.set_modes(telegram="timeout")
    clean.broker.inject("meter-04", "voltage_sag", 10)
    incident_id = clean.wait_for_incident("meter-04", "voltage_out_of_range", 40)["id"]

    def attempts_reached(count: int) -> dict[str, object] | None:
        rows = clean.db.all(
            "SELECT attempts, status FROM notifications "
            "WHERE incident_id = %s AND kind = 'alert' AND attempts >= %s AND status = 'pending'",
            (incident_id, count),
        )
        return rows[0] if rows else None

    durations: list[float] = []
    for attempt in range(1, 6):
        wait_until(
            lambda n=attempt: len(alerts_about(clean, incident_id)) > SEND_TRIES * (n - 1),
            90,
            f"send cycle {attempt} to start",
            0.5,
        )
        cycle_start = time.time()
        wait_until(partial(attempts_reached, attempt), 90, f"attempt {attempt} to fail", 0.5)
        durations.append(round(time.time() - cycle_start, 1))
        # no cycle ran twice at once: exactly 3 HTTP tries per failed attempt
        assert len(alerts_about(clean, incident_id)) == SEND_TRIES * attempt, durations
        if attempt < 5:
            clean.db.all(
                "UPDATE notifications SET next_attempt_at = clock_timestamp() "
                "WHERE incident_id = %s AND kind = 'alert' AND status = 'pending'",
                (incident_id,),
            )
    assert all(20 <= d <= 60 for d in durations), durations  # about 3 x 10 s plus pauses

    needle = f"Alert delivery failing for incident #{incident_id}"
    emails = wait_until(lambda: clean.mail.containing(needle), 120, "the escalation email")
    assert len(emails) == 1
    time.sleep(40)  # a concurrent sweep must not add a send or a second escalation
    assert len(clean.mail.containing(needle)) == 1
    assert len(alerts_about(clean, incident_id)) == SEND_TRIES * 5

    last_seq = max(m.seq for m in clean.mock.messages(delivered_only=False))
    clean.mock.set_modes(telegram="ok")
    clean.db.all(
        "UPDATE notifications SET next_attempt_at = clock_timestamp() "
        "WHERE incident_id = %s AND kind = 'alert' AND status = 'pending'",
        (incident_id,),
    )
    clean.wait_for_delivery(incident_id, "alert", 90)
    clean.wait_for_delivery(incident_id, "recovery", 90)
    time.sleep(20)
    # the mock "accepted" the held requests too, so only look at what came after the recovery
    texts = [
        m.text.split(" ")[0]
        for m in clean.mock.messages(True)
        if m.seq > last_seq and m.about_incident(incident_id)
    ]
    assert texts == ["ALERT", "RECOVERED:"], texts
    assert len(alerts_about(clean, incident_id)) == SEND_TRIES * 5 + 1
    clean.record("A4a", {"failed_send_duration_s": durations})


def test_a4b_active_relay_refuses_callers_outside_the_container(clean: Harness) -> None:
    assert relay_status(clean) == 403
    assert relay_status(clean, {"X-Forwarded-For": "127.0.0.1"}) == 403
    assert relay_status(clean, {"X-Real-IP": "127.0.0.1", "Forwarded": "for=127.0.0.1"}) == 403
    assert clean.mock.messages(delivered_only=False) == []


def test_a4b_inactive_relay_falls_back_to_email_within_seconds(clean: Harness) -> None:
    wait_until(lambda: relay_status(clean) == 404, 90, "the relay to become inactive", 3)
    marker = f"A4b relay down {tag()}"
    started = time.time()
    clean.inject_error(marker)
    email = wait_until(lambda: clean.mail.containing(marker), 60, "the fallback email", 1)[0]
    seconds = time.time() - started
    assert email["subject"] == "[demo] n8n error: error-inject"
    assert clean.mock.containing(marker, delivered_only=False) == []
    assert seconds < 45, seconds  # 3 fast failures with 5 s pauses, then the email
    clean.record("A4b", {"relay_inactive_to_email_s": round(seconds, 1)})


def test_a4b_restored_relay_delivers_again(clean: Harness) -> None:
    def refused() -> bool:
        return relay_status(clean) == 403

    try:
        wait_until(refused, 90, "the relay to become active", 3)
    except WaitTimeout as exc:  # pragma: no cover - diagnostic only
        raise AssertionError(f"relay status {relay_status(clean)}") from exc
    marker = f"A4b relay back {tag()}"
    clean.inject_error(marker)
    wait_until(lambda: clean.mock.containing(marker), 60, "the Telegram message")
    assert clean.mail.containing(marker) == []
