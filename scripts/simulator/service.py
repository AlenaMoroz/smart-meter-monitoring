"""MQTT loop of the simulator. All meter state is touched by the main thread only."""

from __future__ import annotations

import json
import logging
import queue
import signal
import threading
import time
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

import paho.mqtt.client as mqtt
from paho.mqtt.enums import CallbackAPIVersion

from simulator.control import Command, ControlError, parse_command
from simulator.model import AnomalyKind, BadVariant, Meter, SimEvent, bad_payload, topic_for
from simulator.state import load_energy, save_energy
from smm_common.settings import MqttSettings, env, utc_iso

log = logging.getLogger("simulator")

CONTROL_TOPIC = "sim/control"
EVENTS_TOPIC = "sim/events"
METER_IDS = tuple(f"meter-{n:02d}" for n in range(1, 11))
DEMO_CYCLE = (
    AnomalyKind.POWER_SPIKE,
    AnomalyKind.VOLTAGE_SAG,
    AnomalyKind.PHASE_LOSS,
    AnomalyKind.FROZEN,
    AnomalyKind.DATA_GAP,
)
DEMO_STEP_S = 180.0


@dataclass(frozen=True)
class SimulatorSettings:
    """``SIM_*`` variables."""

    interval_s: float
    seed: int
    schedule: str
    state_file: Path

    @classmethod
    def from_env(cls) -> SimulatorSettings:
        """Read and check the settings.

        Raises:
            ValueError: A value is out of range.
        """
        settings = cls(
            interval_s=float(env("SIM_INTERVAL_S", "5")),
            seed=int(env("SIM_SEED", "42")),
            schedule=env("SIM_SCHEDULE", "off"),
            state_file=Path(env("SIM_STATE_FILE", "/state/energy.json")),
        )
        if settings.interval_s <= 0:
            raise ValueError("SIM_INTERVAL_S must be positive")
        if settings.schedule not in ("off", "demo"):
            raise ValueError("SIM_SCHEDULE must be 'off' or 'demo'")
        return settings


class Simulator:
    """Publishes telemetry and executes control commands."""

    def __init__(self, settings: SimulatorSettings, broker: MqttSettings) -> None:
        self.settings = settings
        self.broker = broker
        saved = load_energy(settings.state_file)
        self.meters = {
            meter_id: Meter.create(
                meter_id, settings.seed, settings.interval_s, saved.get(meter_id)
            )
            for meter_id in METER_IDS
        }
        self._commands: queue.Queue[Command] = queue.Queue()
        self._stop = threading.Event()
        self._bad_index = 0
        self.client = mqtt.Client(CallbackAPIVersion.VERSION2)
        self.client.username_pw_set(broker.username, broker.password)
        self.client.on_connect = self._on_connect
        self.client.on_disconnect = self._on_disconnect
        self.client.on_message = self._on_message
        self.client.reconnect_delay_set(min_delay=1, max_delay=10)

    # --- MQTT callbacks (network thread) -------------------------------------

    def _on_connect(
        self, client: mqtt.Client, userdata: Any, flags: Any, reason: Any, properties: Any
    ) -> None:
        if reason.is_failure:
            log.error("broker refused the connection: %s", reason)
            return
        client.subscribe(CONTROL_TOPIC, qos=1)
        log.info("connected to %s:%s", self.broker.host, self.broker.port)

    def _on_disconnect(
        self, client: mqtt.Client, userdata: Any, flags: Any, reason: Any, properties: Any
    ) -> None:
        if not self._stop.is_set():
            log.warning("disconnected from the broker: %s", reason)

    def _on_message(self, client: mqtt.Client, userdata: Any, message: mqtt.MQTTMessage) -> None:
        if message.retain:
            log.warning("ignored a retained control message")
            return
        try:
            self._commands.put(parse_command(message.payload))
        except ControlError as exc:
            log.warning("ignored control message: %s", exc)

    # --- main thread ----------------------------------------------------------

    def stop(self) -> None:
        """Ask the main loop to end."""
        self._stop.set()

    def run(self) -> None:
        """Publish until stopped."""
        self.client.connect_async(self.broker.host, self.broker.port, keepalive=30)
        self.client.loop_start()
        interval = self.settings.interval_s
        while not self._stop.is_set() and not self.client.is_connected():
            self._stop.wait(0.2)

        start = time.monotonic()
        due = {
            meter_id: start + index * interval / len(METER_IDS)
            for index, meter_id in enumerate(METER_IDS)
        }
        demo_next = start + max(180.0, 36 * interval)
        demo_step = 0
        log.info("publishing %d meters every %s s", len(METER_IDS), interval)

        try:
            while not self._stop.is_set():
                meter_id = min(due, key=due.__getitem__)
                self._wait_until(due[meter_id])
                if self._stop.is_set():
                    break
                self._publish_meter(self.meters[meter_id])
                due[meter_id] += interval
                if due[meter_id] < time.monotonic() - interval:
                    due[meter_id] = time.monotonic() + interval  # no catch-up burst

                if self.settings.schedule == "demo" and time.monotonic() >= demo_next:
                    kind = DEMO_CYCLE[demo_step % len(DEMO_CYCLE)]
                    target = METER_IDS[demo_step % len(METER_IDS)]
                    self.meters[target].inject(kind)
                    log.info("demo schedule: %s on %s", kind, target)
                    demo_step += 1
                    demo_next += DEMO_STEP_S
        finally:
            self._save()
            self.client.disconnect()
            self.client.loop_stop()
            log.info("stopped")

    def _wait_until(self, deadline: float) -> None:
        """Sleep until the deadline while executing commands as they arrive."""
        while not self._stop.is_set():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return
            try:
                command = self._commands.get(timeout=min(remaining, 0.5))
            except queue.Empty:
                continue
            self._execute(command)

    def _execute(self, command: Command) -> None:
        if command.meter_id is not None and command.meter_id not in self.meters:
            log.warning("unknown meter %r", command.meter_id)
            return
        targets = (
            [self.meters[command.meter_id]] if command.meter_id else list(self.meters.values())
        )

        match command.action:
            case "inject" if command.anomaly is AnomalyKind.BAD_MESSAGE:
                self._send_bad_message(targets[0], command.variant)
                return
            case "inject" if command.anomaly is not None:
                targets[0].inject(command.anomaly, command.duration_s)
            case "clear":
                targets[0].clear()
            case "clear_all":
                for meter in self.meters.values():
                    meter.clear()
                    meter.paused = False
            case "pause" | "resume":
                for meter in targets:
                    meter.paused = command.action == "pause"
        log.info("%s %s %s", command.action, command.meter_id or "all", command.anomaly or "")

    def _send_bad_message(self, meter: Meter, variant: BadVariant | None) -> None:
        if variant is None:
            variants = list(BadVariant)
            variant = variants[self._bad_index % len(variants)]
            self._bad_index += 1
        ts = utc_iso()
        topic, payload = bad_payload(meter.meter_id, variant, ts)
        if not self.client.is_connected():
            log.warning("not connected, bad message not sent")
            return
        self.client.publish(topic, payload, qos=1)
        self._event(SimEvent(meter.meter_id, AnomalyKind.BAD_MESSAGE, "start", ts))
        log.info("sent bad message (%s) for %s", variant, meter.meter_id)

    def _publish_meter(self, meter: Meter) -> None:
        tick = meter.tick(time.time(), utc_iso())
        self._save()  # before publishing: the register on disk never lags the broker
        # Without a connection the sample is dropped: a meter has no store-and-forward,
        # and a replayed backlog would only arrive out of order.
        if not self.client.is_connected():
            return
        for event in tick.events:
            self._event(event)
        if tick.payload is not None:
            self.client.publish(topic_for(meter.meter_id), json.dumps(tick.payload), qos=1)

    def _event(self, event: SimEvent) -> None:
        self.client.publish(EVENTS_TOPIC, json.dumps(asdict(event)), qos=1)

    def _save(self) -> None:
        try:
            save_energy(
                self.settings.state_file,
                {meter_id: meter.energy_kwh for meter_id, meter in self.meters.items()},
            )
        except OSError as exc:
            log.error("cannot save the state file: %s", exc)


def main() -> None:
    """Entry point of the container."""
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    simulator = Simulator(SimulatorSettings.from_env(), MqttSettings.from_env())
    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, lambda *_: simulator.stop())
    simulator.run()
