"""Send a command to the running simulator.

Example:
    docker compose exec simulator python inject.py --meter meter-03 --anomaly voltage_sag
"""

from __future__ import annotations

import argparse
import json
import sys

import paho.mqtt.client as mqtt
from paho.mqtt.enums import CallbackAPIVersion

from simulator.control import ACTIONS, ControlError, parse_command
from simulator.model import AnomalyKind, BadVariant
from smm_common.settings import MqttSettings


def build_parser() -> argparse.ArgumentParser:
    """Command line options."""
    parser = argparse.ArgumentParser(description="Control the meter simulator.")
    parser.add_argument("--action", choices=ACTIONS, default="inject")
    parser.add_argument("--meter", help="meter-01 .. meter-10")
    parser.add_argument("--anomaly", choices=[k.value for k in AnomalyKind])
    parser.add_argument("--duration", type=float, help="seconds; default depends on the anomaly")
    parser.add_argument("--variant", choices=[v.value for v in BadVariant], help="for bad_message")
    return parser


def main(argv: list[str] | None = None) -> int:
    """Publish one command and wait for the broker to confirm it."""
    args = build_parser().parse_args(argv)
    command = {
        "action": args.action,
        "meter_id": args.meter,
        "anomaly": args.anomaly,
        "duration_s": args.duration,
        "variant": args.variant,
    }
    payload = json.dumps({k: v for k, v in command.items() if v is not None})
    try:
        parse_command(payload.encode())
    except ControlError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    broker = MqttSettings.from_env()
    client = mqtt.Client(CallbackAPIVersion.VERSION2)
    client.username_pw_set(broker.username, broker.password)
    client.connect(broker.host, broker.port)
    client.loop_start()
    try:
        info = client.publish("sim/control", payload, qos=1, retain=False)
        info.wait_for_publish(timeout=10)
        if not info.is_published():
            print("error: the broker did not confirm the command", file=sys.stderr)
            return 1
    finally:
        client.disconnect()
        client.loop_stop()
    print(f"sent: {payload}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
