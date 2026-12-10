"""Clients for the database, broker, mock, Mailpit and webhooks, plus waiting helpers.

Everything that deletes data works only in the database ``smm_metering``.
"""

from __future__ import annotations

import html
import json
import re
import time
import urllib.error
import urllib.request
from collections.abc import Callable, Iterable
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any

import paho.mqtt.client as mqtt
import psycopg
from paho.mqtt.enums import CallbackAPIVersion
from psycopg.rows import dict_row

from smm_common.settings import MqttSettings, env, secret

METERS = tuple(f"meter-{n:02d}" for n in range(1, 11))
DATABASE = "smm_metering"


class HarnessError(RuntimeError):
    """The environment is not in the state a test needs."""


class WaitTimeout(AssertionError):
    """Something expected did not happen in time."""


def wait_until[T](probe: Callable[[], T], timeout: float, what: str, interval: float = 1.0) -> T:
    """Poll until ``probe`` returns a truthy value.

    Raises:
        WaitTimeout: Nothing truthy within ``timeout`` seconds.
    """
    deadline = time.monotonic() + timeout
    while True:
        value = probe()
        if value:
            return value
        if time.monotonic() >= deadline:
            raise WaitTimeout(f"timed out after {timeout:.0f} s waiting for {what}")
        time.sleep(interval)


@dataclass(frozen=True)
class Config:
    """Addresses and settings of the test container."""

    mock_url: str
    mailpit_url: str
    n8n_url: str
    grafana_url: str
    workflows_dir: Path
    results_dir: Path
    interval_s: float
    no_data_timeout_s: int
    error_window_min: int

    @classmethod
    def from_env(cls) -> Config:
        """Read the variables set by docker-compose.yml."""
        return cls(
            mock_url=env("MOCK_URL", "http://smm-mock:8080"),
            mailpit_url=env("MAILPIT_URL", "http://smm-mailpit:8025"),
            n8n_url=env("N8N_URL", "http://n8n:5678"),
            grafana_url=env("GRAFANA_URL", "http://smm-grafana:3000"),
            workflows_dir=Path(env("WORKFLOWS_DIR", "/workflows")),
            results_dir=Path(env("RESULTS_DIR", "/results")),
            interval_s=float(env("SIM_INTERVAL_S", "5")),
            no_data_timeout_s=int(env("NO_DATA_TIMEOUT_S", "45")),
            error_window_min=int(env("ERROR_WINDOW_MIN", "15")),
        )


def http_json(method: str, url: str, body: object | None = None, timeout: float = 15) -> Any:
    """Call a JSON endpoint of a local test service.

    Raises:
        HarnessError: Connection problem or HTTP status of 400 and above.
    """
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(url, data=data, method=method)
    if data is not None:
        request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            raw = response.read()
    except urllib.error.HTTPError as exc:
        raise HarnessError(f"{method} {url}: HTTP {exc.code}") from exc
    except (urllib.error.URLError, TimeoutError, ConnectionError) as exc:
        raise HarnessError(f"{method} {url}: {exc}") from exc
    try:
        return json.loads(raw) if raw else None
    except json.JSONDecodeError:
        return raw.decode(errors="replace")


class Database:
    """Autocommit connection to ``smm_metering`` as ``smm_app``."""

    def __init__(self) -> None:
        if env("PGDATABASE", DATABASE) != DATABASE:
            raise HarnessError(f"refusing to work on a database other than {DATABASE}")
        self.connection = psycopg.connect(
            password=secret("PGPASSWORD"), autocommit=True, row_factory=dict_row
        )

    def close(self) -> None:
        """Close the connection."""
        self.connection.close()

    def all(self, query: str, params: Iterable[object] = ()) -> list[dict[str, Any]]:
        """All rows of a query."""
        with self.connection.cursor() as cursor:
            cursor.execute(query, tuple(params) or None)
            return cursor.fetchall() if cursor.description else []

    def one(self, query: str, params: Iterable[object] = ()) -> dict[str, Any]:
        """The first row.

        Raises:
            HarnessError: The query returned nothing.
        """
        rows = self.all(query, params)
        if not rows:
            raise HarnessError(f"no row for: {query}")
        return rows[0]

    def value(self, query: str, params: Iterable[object] = ()) -> Any:
        """The first column of the first row."""
        return next(iter(self.one(query, params).values()))

    def now(self) -> datetime:
        """Server clock, the one all stored timestamps come from."""
        result = self.value("SELECT clock_timestamp()")
        assert isinstance(result, datetime)
        return result

    def reset_case_data(self) -> None:
        """Delete incidents, notifications, logs and detector streaks. Readings stay."""
        for statement in (
            "DELETE FROM notifications",
            "DELETE FROM ai_calls",
            "DELETE FROM incidents",
            "DELETE FROM detector_state",
            "DELETE FROM rejected_messages",
            "DELETE FROM error_windows",
            "DELETE FROM error_log",
        ):
            self.all(statement)

    def incidents(self) -> list[dict[str, Any]]:
        """All incidents, oldest first."""
        return self.all("SELECT * FROM incidents ORDER BY id")

    def notifications(self, incident_id: int) -> dict[str, dict[str, Any]]:
        """Outbox rows of an incident, keyed by kind."""
        rows = self.all("SELECT * FROM notifications WHERE incident_id = %s", (incident_id,))
        return {row["kind"]: row for row in rows}


@dataclass(frozen=True)
class Message:
    """A Telegram send attempt recorded by the mock."""

    seq: int
    received_at: float
    text: str
    status: int
    chat_id: str
    parse_mode: str | None

    @property
    def delivered(self) -> bool:
        """The mock accepted it."""
        return self.status == 200

    def about_incident(self, incident_id: int) -> bool:
        """The text ends with this incident number."""
        return re.search(rf"Incident #{incident_id}\s*$", self.text) is not None


class Mock:
    """Control and inspection API of the mock server."""

    def __init__(self, url: str) -> None:
        self.url = url

    def reset(self) -> None:
        """Clear records and failure modes."""
        http_json("POST", f"{self.url}/_mock/reset")

    def set_modes(self, telegram: str | None = None, anthropic: str | None = None) -> None:
        """Switch failure modes."""
        modes = {"telegram": telegram, "anthropic": anthropic}
        http_json("POST", f"{self.url}/_mock/modes", {k: v for k, v in modes.items() if v})

    def messages(self, delivered_only: bool = False) -> list[Message]:
        """Recorded sends with the HTML escaping removed."""
        result = [
            Message(
                seq=m["seq"],
                received_at=m["received_at"],
                text=html.unescape(m["text"]),
                status=m["status"],
                chat_id=m["chat_id"],
                parse_mode=m["parse_mode"],
            )
            for m in http_json("GET", f"{self.url}/_mock/messages")["messages"]
        ]
        return [m for m in result if m.delivered] if delivered_only else result

    def containing(self, needle: str, delivered_only: bool = True) -> list[Message]:
        """Messages whose text contains ``needle``."""
        return [m for m in self.messages(delivered_only) if needle in m.text]

    def ai_requests(self) -> list[dict[str, Any]]:
        """Recorded Messages API calls."""
        requests: list[dict[str, Any]] = http_json("GET", f"{self.url}/_mock/ai-requests")[
            "requests"
        ]
        return requests


class Mailpit:
    """Fallback email sink."""

    def __init__(self, url: str) -> None:
        self.url = url

    def clear(self) -> None:
        """Delete all messages of the sink."""
        http_json("DELETE", f"{self.url}/api/v1/messages")

    def messages(self) -> list[dict[str, str]]:
        """Subject, text and recipients of every message."""
        listing = http_json("GET", f"{self.url}/api/v1/messages?limit=200")
        result = []
        for item in listing["messages"]:
            full = http_json("GET", f"{self.url}/api/v1/message/{item['ID']}")
            result.append(
                {
                    "subject": full["Subject"],
                    "text": "\n".join(full["Text"].splitlines()),
                    "to": ", ".join(t["Address"] for t in full["To"]),
                }
            )
        return result

    def containing(self, needle: str) -> list[dict[str, str]]:
        """Messages whose text contains ``needle``."""
        return [m for m in self.messages() if needle in m["text"]]


class Broker:
    """MQTT client of the user ``tests``: control, events and raw publishing."""

    def __init__(self) -> None:
        settings = MqttSettings.from_env()
        self.events: list[dict[str, Any]] = []
        self.client = mqtt.Client(CallbackAPIVersion.VERSION2)
        self.client.username_pw_set(settings.username, settings.password)
        self.client.on_connect = lambda c, *_: c.subscribe("sim/events", qos=1)
        self.client.on_message = self._on_message
        self.client.max_inflight_messages_set(1000)
        self.client.connect(settings.host, settings.port)
        self.client.loop_start()
        wait_until(self.client.is_connected, 10, "the MQTT connection", 0.1)

    def _on_message(self, client: mqtt.Client, userdata: Any, message: mqtt.MQTTMessage) -> None:
        self.events.append(json.loads(message.payload))

    def close(self) -> None:
        """Disconnect."""
        self.client.disconnect()
        self.client.loop_stop()

    def publish(self, topic: str, payload: bytes | str) -> None:
        """Publish with QoS 1 and wait for the broker's confirmation."""
        info = self.client.publish(topic, payload, qos=1, retain=False)
        info.wait_for_publish(timeout=10)
        if not info.is_published():
            raise HarnessError(f"publish to {topic} was not confirmed")

    def control(
        self,
        action: str,
        meter_id: str | None = None,
        anomaly: str | None = None,
        duration_s: float | None = None,
        variant: str | None = None,
    ) -> None:
        """Send a simulator command."""
        command = {
            "action": action,
            "meter_id": meter_id,
            "anomaly": anomaly,
            "duration_s": duration_s,
            "variant": variant,
        }
        self.publish("sim/control", json.dumps({k: v for k, v in command.items() if v is not None}))

    def inject(self, meter_id: str, anomaly: str, duration_s: float | None = None) -> None:
        """Inject an anomaly and wait until the simulator reports its first sample."""
        seen = len(self.events)
        self.control("inject", meter_id, anomaly, duration_s)
        wait_until(
            lambda: any(
                e["meter_id"] == meter_id and e["anomaly"] == anomaly and e["phase"] == "start"
                for e in self.events[seen:]
            ),
            20,
            f"the simulator to start {anomaly} on {meter_id} (is it running?)",
            0.2,
        )


@dataclass
class Harness:
    """Everything a test needs."""

    config: Config
    db: Database
    mock: Mock
    mail: Mailpit
    broker: Broker

    @classmethod
    def create(cls) -> Harness:
        """Connect to all services."""
        config = Config.from_env()
        return cls(config, Database(), Mock(config.mock_url), Mailpit(config.mailpit_url), Broker())

    def close(self) -> None:
        """Release connections."""
        self.broker.close()
        self.db.close()

    def record(self, test_id: str, data: dict[str, Any]) -> None:
        """Append an observation to ``observations.jsonl`` and print it."""
        line = json.dumps({"test": test_id, "environment": "mock", **data}, default=str)
        print(f"OBSERVATION {line}")
        with (self.config.results_dir / "observations.jsonl").open("a", encoding="utf-8") as out:
            out.write(line + "\n")

    def clean_slate(self) -> None:
        """Stop injections, then delete incidents, logs, mock records and emails."""
        self.broker.control("clear_all")
        # let samples that are already on the way be processed first
        time.sleep(self.config.interval_s + 2)
        self.mock.reset()
        self.db.reset_case_data()
        self.mail.clear()

    def meters_reporting(self, since: datetime) -> int:
        """How many of the 10 meters stored a reading after ``since``."""
        return int(
            self.db.value(
                "SELECT count(DISTINCT meter_id) FROM meter_readings "
                "WHERE received_at > %s AND meter_id = ANY(%s)",
                (since, list(METERS)),
            )
        )

    def wait_for_data(self, timeout: float = 90) -> None:
        """Wait until all 10 meters deliver readings."""
        since = self.db.now()
        wait_until(lambda: self.meters_reporting(since) == 10, timeout, "readings of 10 meters", 2)

    def wait_for_warmup(self, timeout: float = 300) -> None:
        """Wait until every meter has a power baseline."""
        self.wait_for_data()
        needed = int(self.db.value("SELECT value FROM app_config WHERE key = 'power_min_samples'"))
        query = (
            "SELECT count(*) FROM (SELECT meter_id FROM meter_readings "
            "WHERE baseline_eligible AND meter_id = ANY(%s) "
            "AND ts > now() - INTERVAL '60 minutes' "
            "GROUP BY meter_id HAVING count(*) >= %s) AS warm"
        )
        wait_until(
            lambda: self.db.value(query, (list(METERS), needed + 2)) == 10,
            timeout,
            "the power baseline warm-up",
            5,
        )

    def wait_for_incident(
        self, meter_id: str, incident_type: str, timeout: float
    ) -> dict[str, Any]:
        """Wait for an incident to exist and return it."""
        query = "SELECT * FROM incidents WHERE meter_id = %s AND type = %s ORDER BY id DESC LIMIT 1"
        return wait_until(
            lambda: self.db.all(query, (meter_id, incident_type)),
            timeout,
            f"a {incident_type} incident on {meter_id}",
        )[0]

    def wait_for_delivery(self, incident_id: int, kind: str, timeout: float) -> dict[str, Any]:
        """Wait until the outbox row is marked sent."""

        def sent() -> dict[str, Any] | None:
            row = self.db.notifications(incident_id).get(kind)
            return row if row and row["status"] == "sent" else None

        row = wait_until(sent, timeout, f"delivery of the {kind} of incident #{incident_id}")
        assert row is not None
        return row

    def inject_error(self, message: str, mode: str = "execution", node: str | None = None) -> None:
        """Call the test webhook ``error-inject``."""
        body = {"mode": mode, "message": message}
        if node:
            body["node"] = node
        http_json("POST", f"{self.config.n8n_url}/webhook/error-inject", body)
