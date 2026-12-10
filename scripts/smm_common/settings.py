"""Configuration from environment variables and Docker secret files."""

from __future__ import annotations

import os
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path


class ConfigError(RuntimeError):
    """A required setting is missing or unreadable."""


def env(name: str, default: str | None = None) -> str:
    """Return an environment variable.

    Args:
        name: Variable name.
        default: Value used when the variable is unset or empty.

    Raises:
        ConfigError: The variable is unset and there is no default.
    """
    value = os.environ.get(name) or default
    if value is None:
        raise ConfigError(f"environment variable {name} is not set")
    return value


def secret(name: str) -> str:
    """Return a secret from the file named by ``<name>_FILE``.

    Raises:
        ConfigError: The file variable is unset or the file is empty or unreadable.
    """
    path = Path(env(f"{name}_FILE"))
    try:
        value = path.read_text(encoding="utf-8").strip()
    except OSError as exc:
        raise ConfigError(f"cannot read the secret file of {name}: {exc.strerror}") from exc
    if not value:
        raise ConfigError(f"the secret file of {name} is empty")
    return value


@dataclass(frozen=True)
class MqttSettings:
    """Broker address and login."""

    host: str
    port: int
    username: str
    password: str

    def __repr__(self) -> str:
        return f"MqttSettings({self.username}@{self.host}:{self.port})"

    @classmethod
    def from_env(cls) -> MqttSettings:
        """Read ``MQTT_*`` variables."""
        return cls(
            host=env("MQTT_HOST", "smm-mosquitto"),
            port=int(env("MQTT_PORT", "1883")),
            username=env("MQTT_USERNAME"),
            password=secret("MQTT_PASSWORD"),
        )


def utc_iso(moment: datetime | None = None) -> str:
    """Format a moment (default: now) as ISO 8601 UTC with milliseconds."""
    moment = moment or datetime.now(UTC)
    return moment.astimezone(UTC).isoformat(timespec="milliseconds").replace("+00:00", "Z")
