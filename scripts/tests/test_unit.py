"""Unit tests of the simulator and the mock. They need no running services."""

from __future__ import annotations

import itertools
import json
import random
import threading
import urllib.error
import urllib.request
from collections.abc import Iterator
from pathlib import Path
from typing import Any

import pytest

from mock.server import MockServer
from simulator.control import ControlError, parse_command
from simulator.model import AnomalyKind, BadVariant, Meter, bad_payload, samples_for
from simulator.state import load_energy, save_energy

INTERVAL = 5.0


def make_meter(seed: int = 42) -> Meter:
    return Meter.create("meter-03", seed, INTERVAL)


def run(meter: Meter, ticks: int, start: int = 0) -> list[dict[str, Any] | None]:
    return [
        meter.tick(1000 + (start + n) * INTERVAL, f"t{start + n}").payload for n in range(ticks)
    ]


def signature(payload: dict[str, Any]) -> tuple[object, ...]:
    return (
        *payload["voltage_v"].values(),
        *payload["current_a"].values(),
        payload["active_power_kw"],
        payload["energy_kwh"],
    )


def test_same_seed_gives_same_data() -> None:
    assert run(make_meter(), 20) == run(make_meter(), 20)
    assert run(make_meter(1), 5) != run(make_meter(2), 5)


def test_normal_data_stays_inside_all_limits() -> None:
    for meter_number in range(1, 11):
        meter = Meter.create(f"meter-{meter_number:02d}", 42, INTERVAL)
        payloads = [p for p in run(meter, 500) if p]
        powers = [p["active_power_kw"] for p in payloads]
        mean = sum(powers) / len(powers)
        assert 15 * 0.9 < mean < 60 * 1.1
        assert all(abs(p - mean) / mean < 0.15 for p in powers)
        assert all(227 < v < 233 for p in payloads for v in p["voltage_v"].values())
        energies = [p["energy_kwh"] for p in payloads]
        assert all(b > a for a, b in itertools.pairwise(energies))
        assert len({signature(p) for p in payloads}) == len(payloads)


@pytest.mark.parametrize(("duration", "expected"), [(1, 1), (5, 1), (12, 2), (60, 12), (90, 18)])
def test_duration_is_rounded_to_whole_intervals(duration: float, expected: int) -> None:
    assert samples_for(duration, INTERVAL) == expected


def test_anomalies_change_the_documented_values() -> None:
    meter = make_meter()
    normal = run(meter, 1)[0]
    assert normal is not None

    meter.inject(AnomalyKind.POWER_SPIKE, 5)
    spike = run(meter, 1, 1)[0]
    assert spike and spike["active_power_kw"] > normal["active_power_kw"] * 2

    meter.inject(AnomalyKind.VOLTAGE_SAG, 5)
    sag = run(meter, 1, 2)[0]
    assert sag and all(190 < v < 200 for v in sag["voltage_v"].values())

    meter.inject(AnomalyKind.PHASE_LOSS, 5)
    loss = run(meter, 1, 3)[0]
    assert loss and loss["voltage_v"]["l2"] <= 2 and loss["current_a"]["l2"] == 0
    assert loss["voltage_v"]["l1"] > 227
    assert loss["active_power_kw"] < normal["active_power_kw"] * 0.75


def test_frozen_repeats_exactly_and_the_register_keeps_counting() -> None:
    meter = make_meter()
    before = run(meter, 1)[0]
    assert before
    meter.inject(AnomalyKind.FROZEN, 30)
    frozen = [p for p in run(meter, 6, 1) if p]
    assert [signature(p) for p in frozen] == [signature(before)] * 6
    assert len({p["ts"] for p in frozen}) == 6
    after = run(meter, 1, 7)[0]
    assert after and after["energy_kwh"] > before["energy_kwh"]
    assert meter.anomaly is None


def test_data_gap_is_silent_then_resumes_with_higher_register() -> None:
    meter = make_meter()
    before = run(meter, 1)[0]
    assert before
    meter.inject(AnomalyKind.DATA_GAP, 15)
    assert run(meter, 3, 1) == [None, None, None]
    after = run(meter, 1, 4)[0]
    assert after and after["energy_kwh"] > before["energy_kwh"]


def test_events_mark_first_and_last_affected_sample() -> None:
    meter = make_meter()
    meter.inject(AnomalyKind.VOLTAGE_SAG, 10)
    first = meter.tick(1000, "a")
    second = meter.tick(1005, "b")
    assert [(e.phase, e.first_ts) for e in first.events] == [("start", "a")]
    assert [(e.phase, e.first_ts) for e in second.events] == [("end", "a")]
    assert meter.tick(1010, "c").events == ()


def test_new_injection_replaces_the_old_one() -> None:
    meter = make_meter()
    meter.inject(AnomalyKind.PHASE_LOSS, 60)
    meter.inject(AnomalyKind.VOLTAGE_SAG, 5)
    payload = run(meter, 1)[0]
    assert payload and payload["voltage_v"]["l2"] > 190


def test_pause_is_silent() -> None:
    meter = make_meter()
    meter.paused = True
    assert run(meter, 2) == [None, None]


@pytest.mark.parametrize("variant", list(BadVariant))
def test_every_bad_variant_is_wrong_in_one_way(variant: BadVariant) -> None:
    topic, payload = bad_payload("meter-04", variant, "2026-01-01T00:00:00.000Z")
    assert topic.startswith("meters/") and payload
    if variant is BadVariant.NOT_JSON:
        with pytest.raises(json.JSONDecodeError):
            json.loads(payload)
        return
    document = json.loads(payload)
    if variant is BadVariant.UNKNOWN_METER:
        assert topic == "meters/meter-99/telemetry" and document["meter_id"] == "meter-99"
    if variant is BadVariant.METER_MISMATCH:
        assert document["meter_id"] != "meter-04"


@pytest.mark.parametrize(
    "raw",
    [
        b"x",
        b"[]",
        b'{"action":"boom"}',
        b'{"action":"inject"}',
        b'{"action":"inject","meter_id":"meter-01","anomaly":"fire"}',
        b'{"action":"inject","meter_id":"meter-01","anomaly":"frozen","duration_s":-1}',
        b'{"action":"inject","meter_id":"meter-01","anomaly":"frozen","duration_s":true}',
        b'{"action":"clear","meter_id":5}',
    ],
)
def test_invalid_commands_are_refused(raw: bytes) -> None:
    with pytest.raises(ControlError):
        parse_command(raw)


def test_valid_command() -> None:
    command = parse_command(
        b'{"action":"inject","meter_id":"meter-03","anomaly":"voltage_sag","duration_s":60}'
    )
    assert command.anomaly is AnomalyKind.VOLTAGE_SAG and command.duration_s == 60


def test_state_file_round_trip_and_damage(tmp_path: Path) -> None:
    path = tmp_path / "energy.json"
    assert load_energy(path) == {}
    save_energy(path, {"meter-01": 12.5})
    assert load_energy(path) == {"meter-01": 12.5}
    path.write_text("{broken", encoding="utf-8")
    assert load_energy(path) == {}


# --- mock ---------------------------------------------------------------------


@pytest.fixture
def mock_url() -> Iterator[str]:
    server = MockServer(("127.0.0.1", 0))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield f"http://127.0.0.1:{server.server_address[1]}"
    finally:
        server.shutdown()
        server.server_close()


def post(url: str, body: object) -> tuple[int, Any]:
    request = urllib.request.Request(
        url, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"}
    )
    try:
        with urllib.request.urlopen(request, timeout=5) as response:
            return response.status, json.loads(response.read())
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read())


def get(url: str) -> Any:
    with urllib.request.urlopen(url, timeout=5) as response:
        return json.loads(response.read())


def test_mock_telegram_ok_invalid_token_and_modes(mock_url: str) -> None:
    message = {"chat_id": "1", "text": "hello"}
    status, body = post(f"{mock_url}/bot123:good/sendMessage", message)
    assert status == 200 and body["ok"] and body["result"]["message_id"] > 0
    assert post(f"{mock_url}/bot123:invalid/sendMessage", message)[0] == 401
    post(f"{mock_url}/_mock/modes", {"telegram": "500"})
    assert post(f"{mock_url}/bot123:good/sendMessage", message)[0] == 500
    recorded = get(f"{mock_url}/_mock/messages")["messages"]
    assert [m["status"] for m in recorded] == [200, 401, 500]
    assert "good" not in json.dumps(recorded)  # tokens are not stored
    post(f"{mock_url}/_mock/reset", {})
    assert get(f"{mock_url}/_mock/messages")["messages"] == []


@pytest.mark.parametrize(
    ("mode", "status"),
    [("ok", 200), ("invalid_json", 200), ("wrong_enum", 200), ("500", 500), ("401", 401)],
)
def test_mock_anthropic_modes(mock_url: str, mode: str, status: int) -> None:
    random.seed(0)
    post(f"{mock_url}/_mock/modes", {"anthropic": mode})
    code, body = post(
        f"{mock_url}/v1/messages",
        {"model": "m", "system": "s" * 40, "messages": [{"role": "user", "content": "c" * 40}]},
    )
    assert code == status
    if status != 200:
        return
    assert body["usage"]["input_tokens"] == 20
    text = body["content"][0]["text"]
    if mode == "invalid_json":
        with pytest.raises(json.JSONDecodeError):
            json.loads(text)
    else:
        expected = "catastrophic" if mode == "wrong_enum" else "high"
        assert json.loads(text)["severity"] == expected


def test_mock_refuses_unknown_mode(mock_url: str) -> None:
    assert post(f"{mock_url}/_mock/modes", {"telegram": "nope"})[0] == 400
    assert get(f"{mock_url}/health")["status"] == "ok"
