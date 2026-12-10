"""Pure meter model: normal load, anomalies and broken payloads. No I/O."""

from __future__ import annotations

import json
import math
import random
from dataclasses import dataclass, field
from enum import StrEnum
from typing import Any

POWER_FACTOR = 0.95
NOMINAL_VOLTAGE = 230.0
SINE_PERIOD_S = 20 * 60
PHASES = ("l1", "l2", "l3")


class AnomalyKind(StrEnum):
    """Anomaly names accepted on ``sim/control``."""

    POWER_SPIKE = "power_spike"
    VOLTAGE_SAG = "voltage_sag"
    PHASE_LOSS = "phase_loss"
    FROZEN = "frozen"
    DATA_GAP = "data_gap"
    BAD_MESSAGE = "bad_message"


class BadVariant(StrEnum):
    """Kinds of invalid payload sent by ``bad_message``."""

    NOT_JSON = "not_json"
    MISSING_FIELD = "missing_field"
    STRING_NUMBER = "string_number"
    OUT_OF_RANGE = "out_of_range"
    UNKNOWN_METER = "unknown_meter"
    METER_MISMATCH = "meter_mismatch"


DEFAULT_DURATION_S: dict[AnomalyKind, float] = {
    AnomalyKind.POWER_SPIKE: 60,
    AnomalyKind.VOLTAGE_SAG: 60,
    AnomalyKind.PHASE_LOSS: 60,
    AnomalyKind.FROZEN: 60,
    AnomalyKind.DATA_GAP: 90,
}


def samples_for(duration_s: float, interval_s: float) -> int:
    """Number of affected samples: the duration rounded to whole intervals, at least 1."""
    return max(1, round(duration_s / interval_s))


def topic_for(meter_id: str) -> str:
    """Telemetry topic of a meter."""
    return f"meters/{meter_id}/telemetry"


@dataclass(frozen=True)
class Measurement:
    """One sample, already rounded to the meter's resolution."""

    voltage_v: tuple[float, float, float]
    current_a: tuple[float, float, float]
    active_power_kw: float
    energy_kwh: float

    def payload(self, meter_id: str, ts: str) -> dict[str, Any]:
        """Build the MQTT message of design.md section 3."""
        return {
            "schema_version": 1,
            "meter_id": meter_id,
            "ts": ts,
            "voltage_v": dict(zip(PHASES, self.voltage_v, strict=True)),
            "current_a": dict(zip(PHASES, self.current_a, strict=True)),
            "active_power_kw": self.active_power_kw,
            "energy_kwh": self.energy_kwh,
        }


@dataclass
class ActiveAnomaly:
    """An injection in progress."""

    kind: AnomalyKind
    remaining: int
    first_ts: str | None = None


@dataclass(frozen=True)
class SimEvent:
    """Content of a ``sim/events`` message."""

    meter_id: str
    anomaly: str
    phase: str
    first_ts: str


@dataclass(frozen=True)
class Tick:
    """Result of one meter interval."""

    payload: dict[str, Any] | None
    events: tuple[SimEvent, ...] = ()


@dataclass
class Meter:
    """State of one simulated meter.

    The energy register integrates the active power over real elapsed time and
    never decreases, also while the meter is frozen or silent.
    """

    meter_id: str
    base_power_kw: float
    sine_offset: float
    energy_kwh: float
    interval_s: float
    rng: random.Random
    anomaly: ActiveAnomaly | None = None
    paused: bool = False
    _last_tick: float | None = field(default=None, repr=False)
    _last_published: Measurement | None = field(default=None, repr=False)

    @classmethod
    def create(
        cls, meter_id: str, seed: int, interval_s: float, energy_kwh: float | None = None
    ) -> Meter:
        """Build a meter whose base load and noise depend only on seed and id."""
        rng = random.Random(f"{seed}:{meter_id}")
        base = rng.uniform(15.0, 60.0)
        offset = rng.uniform(0.0, math.tau)
        initial = rng.uniform(10_000.0, 20_000.0)
        return cls(
            meter_id=meter_id,
            base_power_kw=base,
            sine_offset=offset,
            energy_kwh=initial if energy_kwh is None else energy_kwh,
            interval_s=interval_s,
            rng=rng,
        )

    def inject(self, kind: AnomalyKind, duration_s: float | None = None) -> None:
        """Start an anomaly; it replaces a running one.

        Raises:
            ValueError: ``bad_message`` is not a lasting anomaly.
        """
        if kind is AnomalyKind.BAD_MESSAGE:
            raise ValueError("bad_message is sent once, see bad_payload()")
        duration = DEFAULT_DURATION_S[kind] if duration_s is None else duration_s
        self.anomaly = ActiveAnomaly(kind, samples_for(duration, self.interval_s))

    def clear(self) -> None:
        """Return to normal behaviour."""
        self.anomaly = None

    def tick(self, now: float, ts: str) -> Tick:
        """Advance one interval.

        Args:
            now: Wall clock in seconds since the epoch.
            ts: The same moment as ISO 8601 text.

        Returns:
            The message to publish (``None`` when silent) and anomaly events.
        """
        elapsed = self.interval_s if self._last_tick is None else max(0.0, now - self._last_tick)
        self._last_tick = now

        if self.paused:
            self._accumulate(self._nominal_power(now), elapsed)
            return Tick(None)

        anomaly = self.anomaly
        kind = anomaly.kind if anomaly else None
        measurement: Measurement | None
        if kind is AnomalyKind.DATA_GAP:
            self._accumulate(self._nominal_power(now), elapsed)
            measurement = None
        elif kind is AnomalyKind.FROZEN and self._last_published is not None:
            # the true register keeps counting, the meter repeats its old reading
            self._accumulate(self._nominal_power(now), elapsed)
            measurement = self._last_published
        else:
            measurement = self._measure(now, elapsed, kind)
            self._last_published = measurement

        events: list[SimEvent] = []
        if anomaly:
            if anomaly.first_ts is None:
                anomaly.first_ts = ts
                events.append(SimEvent(self.meter_id, anomaly.kind, "start", ts))
            anomaly.remaining -= 1
            if anomaly.remaining <= 0:
                events.append(SimEvent(self.meter_id, anomaly.kind, "end", anomaly.first_ts))
                self.anomaly = None

        payload = None if measurement is None else measurement.payload(self.meter_id, ts)
        return Tick(payload, tuple(events))

    def _nominal_power(self, now: float) -> float:
        wave = math.sin(math.tau * now / SINE_PERIOD_S + self.sine_offset)
        return self.base_power_kw * (1 + 0.05 * wave)

    def _accumulate(self, power_kw: float, elapsed_s: float) -> None:
        self.energy_kwh += power_kw * elapsed_s / 3600

    def _noise(self, relative: float) -> float:
        return 1 + self.rng.uniform(-relative, relative)

    def _measure(self, now: float, elapsed_s: float, kind: AnomalyKind | None) -> Measurement:
        power = self._nominal_power(now) * self._noise(0.015)
        voltages = [NOMINAL_VOLTAGE * self._noise(0.01) for _ in PHASES]
        currents = [
            power * 1000 / 3 / (voltage * POWER_FACTOR) * self._noise(0.01) for voltage in voltages
        ]

        match kind:
            case AnomalyKind.POWER_SPIKE:
                power *= 2.2
                currents = [c * 2.2 for c in currents]
            case AnomalyKind.VOLTAGE_SAG:
                voltages = [v * 0.85 for v in voltages]
                currents = [c / 0.85 for c in currents]
            case AnomalyKind.PHASE_LOSS:
                voltages[1] = self.rng.uniform(0.0, 2.0)
                currents[1] = 0.0
                power *= 0.67

        self._accumulate(power, elapsed_s)
        v1, v2, v3 = (round(v, 1) for v in voltages)
        i1, i2, i3 = (round(c, 1) for c in currents)
        return Measurement(
            voltage_v=(v1, v2, v3),
            current_a=(i1, i2, i3),
            active_power_kw=round(power, 2),
            energy_kwh=round(self.energy_kwh, 3),
        )


def bad_payload(meter_id: str, variant: BadVariant, ts: str) -> tuple[str, bytes]:
    """Build one invalid message.

    Args:
        meter_id: Meter whose topic is used (except for ``unknown_meter``).
        variant: What is wrong with the message.
        ts: Timestamp to put into the message.

    Returns:
        Topic and payload.
    """
    good = Measurement((230.1, 229.9, 230.4), (40.0, 40.2, 39.8), 26.2, 15000.0)
    topic = topic_for(meter_id)
    document = good.payload(meter_id, ts)

    match variant:
        case BadVariant.NOT_JSON:
            return topic, b"this is not JSON {"
        case BadVariant.MISSING_FIELD:
            del document["active_power_kw"]
        case BadVariant.STRING_NUMBER:
            document["voltage_v"]["l1"] = "230.1"
        case BadVariant.OUT_OF_RANGE:
            document["voltage_v"]["l1"] = 900.0
        case BadVariant.UNKNOWN_METER:
            document["meter_id"] = "meter-99"
            topic = topic_for("meter-99")
        case BadVariant.METER_MISMATCH:
            document["meter_id"] = "meter-01" if meter_id != "meter-01" else "meter-02"
    return topic, json.dumps(document).encode()
