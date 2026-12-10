"""Fixtures. Connections are opened only by tests that ask for them."""

from __future__ import annotations

from collections.abc import Iterator
from typing import TYPE_CHECKING

import pytest

if TYPE_CHECKING:
    from tests.harness import Harness


@pytest.fixture(scope="session")
def harness() -> Iterator[Harness]:
    """Connected harness for tests against the running stack."""
    from tests.harness import Harness

    instance = Harness.create()
    try:
        yield instance
    finally:
        instance.close()


@pytest.fixture
def clean(harness: Harness) -> Iterator[Harness]:
    """Harness with no incidents or logs; leaves the mock in normal mode."""
    harness.clean_slate()
    try:
        yield harness
    finally:
        harness.mock.set_modes(telegram="ok", anthropic="ok")
        harness.broker.control("clear_all")
