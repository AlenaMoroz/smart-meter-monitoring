"""Parsing of ``sim/control`` commands."""

from __future__ import annotations

import json
from dataclasses import dataclass
from typing import Any

from simulator.model import AnomalyKind, BadVariant

ACTIONS = ("inject", "clear", "clear_all", "pause", "resume")


class ControlError(ValueError):
    """A control command that cannot be executed."""


@dataclass(frozen=True)
class Command:
    """A validated control command."""

    action: str
    meter_id: str | None = None
    anomaly: AnomalyKind | None = None
    duration_s: float | None = None
    variant: BadVariant | None = None


def parse_command(raw: bytes) -> Command:
    """Validate a JSON control message.

    Raises:
        ControlError: The message is not a usable command.
    """
    try:
        data: Any = json.loads(raw)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ControlError("command is not JSON") from exc
    if not isinstance(data, dict):
        raise ControlError("command is not a JSON object")

    action = data.get("action")
    if action not in ACTIONS:
        raise ControlError(f"unknown action {action!r}")

    meter_id = data.get("meter_id")
    if meter_id is not None and not isinstance(meter_id, str):
        raise ControlError("meter_id must be a string")
    if action in ("inject", "clear") and not meter_id:
        raise ControlError(f"{action} needs meter_id")

    if action != "inject":
        return Command(action, meter_id)

    try:
        anomaly = AnomalyKind(str(data.get("anomaly")))
        variant = BadVariant(data["variant"]) if data.get("variant") else None
    except ValueError as exc:
        raise ControlError(str(exc)) from exc

    duration = data.get("duration_s")
    if duration is not None and (
        isinstance(duration, bool) or not isinstance(duration, int | float) or duration <= 0
    ):
        raise ControlError("duration_s must be a positive number")

    return Command(action, meter_id, anomaly, duration, variant)
