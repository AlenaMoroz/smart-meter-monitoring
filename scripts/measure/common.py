"""Statistics and result files of the measurements."""

from __future__ import annotations

import json
import math
import os
import platform
import statistics
from collections.abc import Sequence
from datetime import UTC, datetime
from typing import Any

from tests.harness import Harness


def percentile(values: Sequence[float], fraction: float) -> float:
    """Nearest-rank percentile.

    Raises:
        ValueError: ``values`` is empty.
    """
    if not values:
        raise ValueError("no values")
    ordered = sorted(values)
    return ordered[max(0, math.ceil(fraction * len(ordered)) - 1)]


def summarize(values: Sequence[float]) -> dict[str, float | int]:
    """Count, median, p95 and max, in the unit of the input."""
    return {
        "n": len(values),
        "median": round(statistics.median(values), 3),
        "p95": round(percentile(values, 0.95), 3),
        "max": round(max(values), 3),
    }


def target(name: str) -> str:
    """What answers for an external service: ``mock``, ``real`` or ``disabled``."""
    return os.environ.get(name, "mock")


def write_result(harness: Harness, name: str, data: dict[str, Any]) -> None:
    """Print the result and save it as JSON in the results folder."""
    telegram, ai = target("MEASURE_TELEGRAM"), target("MEASURE_AI")
    mocked = [n for n, t in (("Telegram", telegram), ("AI", ai)) if t == "mock"]
    document = {
        "measurement": name,
        "label": "demo measurement" + (f" with MOCK {' and '.join(mocked)}" if mocked else ""),
        "telegram": telegram,
        "ai": ai,
        "date": datetime.now(UTC).isoformat(timespec="seconds"),
        "container_cpus": os.cpu_count(),
        "platform": platform.platform(),
        "sim_interval_s": harness.config.interval_s,
        **data,
    }
    text = json.dumps(document, indent=2, default=str)
    print(text)
    stamp = datetime.now(UTC).strftime("%Y%m%d-%H%M%S")
    (harness.config.results_dir / f"measure-{name}-{stamp}.json").write_text(text, "utf-8")
