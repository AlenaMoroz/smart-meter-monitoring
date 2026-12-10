"""Persistence of the energy registers, so a restart never moves them backwards."""

from __future__ import annotations

import json
import logging
import os
from collections.abc import Mapping
from pathlib import Path

log = logging.getLogger("simulator")


def load_energy(path: Path) -> dict[str, float]:
    """Read the saved registers; an absent or damaged file gives an empty dict."""
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return {str(key): float(value) for key, value in data.items()}
    except FileNotFoundError:
        return {}
    except (OSError, ValueError, AttributeError, TypeError) as exc:
        log.warning("state file %s is unreadable, starting from the seed: %s", path, exc)
        return {}


def save_energy(path: Path, energy: Mapping[str, float]) -> None:
    """Write the registers atomically."""
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(energy), encoding="utf-8")
    os.replace(temporary, path)
