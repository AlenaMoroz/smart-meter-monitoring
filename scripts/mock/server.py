"""One HTTP server that imitates both external APIs. Test use only.

Service endpoints:
    GET  /health
    POST /bot<token>/sendMessage   (401 when the token contains "invalid")
    POST /v1/messages

Control and inspection endpoints:
    GET  /_mock/messages?since=N     Telegram send attempts after sequence number N
    GET  /_mock/ai-requests?since=N  Messages API calls after sequence number N
    GET  /_mock/modes
    POST /_mock/modes                {"telegram": mode, "anthropic": mode}
    POST /_mock/reset                clear the records, all modes back to "ok"

Tokens and API keys are never stored or logged.
"""

from __future__ import annotations

import json
import logging
import os
import signal
import threading
import time
from dataclasses import asdict, dataclass, field
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any
from urllib.parse import parse_qs, urlsplit

log = logging.getLogger("mock")

TELEGRAM_MODES = ("ok", "500", "401", "timeout")
ANTHROPIC_MODES = ("ok", "invalid_json", "wrong_enum", "500", "401", "timeout")
MAX_BODY = 1_000_000
RECORD_LIMIT = 20_000
# longer than the timeouts of the workflows (Anthropic call: 15 s)
TIMEOUT_DELAY_S = float(os.environ.get("MOCK_TIMEOUT_DELAY_S", "20"))


@dataclass
class TelegramAttempt:
    """One sendMessage call."""

    seq: int
    received_at: float
    chat_id: str
    text: str
    parse_mode: str | None
    status: int
    message_id: int | None


@dataclass
class AiRequest:
    """One Messages API call."""

    seq: int
    received_at: float
    mode: str
    status: int
    model: str
    has_api_key: bool
    anthropic_version: str | None
    system: str
    user_content: str


@dataclass
class MockState:
    """Records and failure modes, shared by the request threads."""

    telegram_mode: str = "ok"
    anthropic_mode: str = "ok"
    messages: list[TelegramAttempt] = field(default_factory=list)
    ai_requests: list[AiRequest] = field(default_factory=list)
    seq: int = 0
    lock: threading.Lock = field(default_factory=threading.Lock)

    def reset(self) -> None:
        """Forget the records and answer normally again. Sequence numbers continue."""
        with self.lock:
            self.messages.clear()
            self.ai_requests.clear()
            self.telegram_mode = "ok"
            self.anthropic_mode = "ok"

    def set_modes(self, telegram: str | None, anthropic: str | None) -> None:
        """Switch failure modes.

        Raises:
            ValueError: Unknown mode.
        """
        if telegram is not None and telegram not in TELEGRAM_MODES:
            raise ValueError(f"telegram mode must be one of {TELEGRAM_MODES}")
        if anthropic is not None and anthropic not in ANTHROPIC_MODES:
            raise ValueError(f"anthropic mode must be one of {ANTHROPIC_MODES}")
        with self.lock:
            self.telegram_mode = telegram or self.telegram_mode
            self.anthropic_mode = anthropic or self.anthropic_mode

    def record_message(
        self, token: str, chat_id: str, text: str, parse_mode: str | None
    ) -> tuple[TelegramAttempt, str]:
        """Decide the answer to a sendMessage call and remember the call."""
        with self.lock:
            mode = self.telegram_mode
            if "invalid" in token or mode == "401":
                status = 401
            elif mode == "500":
                status = 500
            else:
                status = 200
            self.seq += 1
            attempt = TelegramAttempt(
                seq=self.seq,
                received_at=time.time(),
                chat_id=chat_id,
                text=text,
                parse_mode=parse_mode,
                status=status,
                message_id=self.seq if status == 200 else None,
            )
            self.messages.append(attempt)
            del self.messages[:-RECORD_LIMIT]
        return attempt, mode

    def record_ai(
        self, body: dict[str, Any], has_api_key: bool, version: str | None
    ) -> tuple[AiRequest, str]:
        """Decide the answer to a Messages API call and remember the call."""
        messages = body.get("messages") or [{}]
        with self.lock:
            mode = self.anthropic_mode
            self.seq += 1
            request = AiRequest(
                seq=self.seq,
                received_at=time.time(),
                mode=mode,
                status={"500": 500, "401": 401}.get(mode, 200),
                model=str(body.get("model", "")),
                has_api_key=has_api_key,
                anthropic_version=version,
                system=str(body.get("system", "")),
                user_content=str(messages[0].get("content", "")),
            )
            self.ai_requests.append(request)
            del self.ai_requests[:-RECORD_LIMIT]
        return request, mode


def ai_text(mode: str) -> str:
    """Text block of the mocked model answer."""
    answer = {
        "severity": "high",
        "probable_cause": "MOCK analysis: simulated cause, not produced by a model.",
        "recommendation": "MOCK analysis: check the supply of this line.",
    }
    if mode == "invalid_json":
        return "Sorry, I cannot produce JSON { severity: high"
    if mode == "wrong_enum":
        answer["severity"] = "catastrophic"
    return json.dumps(answer)


class MockHandler(BaseHTTPRequestHandler):
    """Request routing."""

    server: MockServer
    protocol_version = "HTTP/1.1"
    timeout = 60

    def log_message(self, format: str, *args: Any) -> None:
        """Silence the default access log: its request line contains the bot token."""

    # --- helpers --------------------------------------------------------------

    def _send(self, status: int, body: object) -> None:
        data = json.dumps(body).encode()
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True  # the client gave up (timeout mode)

    def _body(self) -> dict[str, Any]:
        length = int(self.headers.get("Content-Length") or 0)
        if not 0 <= length <= MAX_BODY:
            self.close_connection = True
            raise ValueError("unsupported body length")
        raw = self.rfile.read(length)
        if not raw:
            return {}
        if "application/x-www-form-urlencoded" in self.headers.get("Content-Type", ""):
            return {key: values[0] for key, values in parse_qs(raw.decode()).items()}
        data = json.loads(raw)
        if not isinstance(data, dict):
            raise ValueError("body is not a JSON object")
        return data

    # --- routes -----------------------------------------------------------------

    def do_GET(self) -> None:
        """Health and inspection."""
        url = urlsplit(self.path)
        state = self.server.state
        try:
            since = int(parse_qs(url.query).get("since", ["0"])[0])
        except ValueError:
            self._send(HTTPStatus.BAD_REQUEST, {"error": "since must be a number"})
            return
        match url.path:
            case "/health":
                self._send(200, {"status": "ok", "mock": True})
            case "/_mock/messages":
                with state.lock:
                    messages = [asdict(m) for m in state.messages if m.seq > since]
                self._send(200, {"messages": messages})
            case "/_mock/ai-requests":
                with state.lock:
                    requests = [asdict(r) for r in state.ai_requests if r.seq > since]
                self._send(200, {"requests": requests})
            case "/_mock/modes":
                self._send(
                    200, {"telegram": state.telegram_mode, "anthropic": state.anthropic_mode}
                )
            case _:
                self._send(404, {"error": "not found"})

    def do_POST(self) -> None:
        """API imitations and control."""
        path = urlsplit(self.path).path
        try:
            body = self._body()
        except (ValueError, UnicodeDecodeError):
            self._send(HTTPStatus.BAD_REQUEST, {"error": "bad request body"})
            return

        if path.startswith("/bot") and path.count("/") == 2:
            token, method = path[len("/bot") :].split("/")
            self._telegram(token, method, body)
        elif path == "/v1/messages":
            self._anthropic(body)
        elif path == "/_mock/reset":
            self.server.state.reset()
            self._send(200, {"ok": True})
        elif path == "/_mock/modes":
            try:
                self.server.state.set_modes(body.get("telegram"), body.get("anthropic"))
            except ValueError as exc:
                self._send(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
                return
            self._send(200, {"ok": True})
        else:
            self._send(404, {"error": "not found"})

    def _telegram(self, token: str, method: str, body: dict[str, Any]) -> None:
        if method == "getMe":
            self._send(200, {"ok": True, "result": {"id": 1, "is_bot": True, "username": "mock"}})
            return
        if method != "sendMessage":
            self._send(404, {"ok": False, "error_code": 404, "description": "Not Found"})
            return

        chat_id = str(body.get("chat_id", ""))
        text = str(body.get("text", ""))
        attempt, mode = self.server.state.record_message(
            token, chat_id, text, body.get("parse_mode")
        )
        if mode == "timeout":
            time.sleep(TIMEOUT_DELAY_S)

        if attempt.status != 200:
            description = "Unauthorized" if attempt.status == 401 else "Internal Server Error"
            self._send(
                attempt.status,
                {"ok": False, "error_code": attempt.status, "description": description},
            )
            return
        self._send(
            200,
            {
                "ok": True,
                "result": {
                    "message_id": attempt.message_id,
                    "date": int(attempt.received_at),
                    "chat": {"id": chat_id, "type": "private"},
                    "text": text,
                },
            },
        )

    def _anthropic(self, body: dict[str, Any]) -> None:
        request, mode = self.server.state.record_ai(
            body,
            has_api_key=bool(self.headers.get("x-api-key")),
            version=self.headers.get("anthropic-version"),
        )
        if mode == "timeout":
            time.sleep(TIMEOUT_DELAY_S)
        if request.status != 200:
            kind = "authentication_error" if request.status == 401 else "api_error"
            self._send(
                request.status,
                {"type": "error", "error": {"type": kind, "message": f"MOCK {request.status}"}},
            )
            return

        text = ai_text(mode)
        self._send(
            200,
            {
                "id": f"msg_mock_{request.seq}",
                "type": "message",
                "role": "assistant",
                "model": request.model,
                "content": [{"type": "text", "text": text}],
                "stop_reason": "end_turn",
                # rough character-based estimate, NOT real token accounting
                "usage": {
                    "input_tokens": (len(request.system) + len(request.user_content)) // 4,
                    "output_tokens": len(text) // 4,
                },
            },
        )


class MockServer(ThreadingHTTPServer):
    """Threaded server that carries the shared state."""

    daemon_threads = True

    def __init__(self, address: tuple[str, int]) -> None:
        self.state = MockState()
        super().__init__(address, MockHandler)


def main() -> None:
    """Entry point of the container."""
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    port = int(os.environ.get("MOCK_PORT", "8080"))
    # inside the container; the compose file publishes it on 127.0.0.1 only
    server = MockServer(("0.0.0.0", port))
    signal.signal(signal.SIGTERM, lambda *_: threading.Thread(target=server.shutdown).start())
    log.info("mock Telegram and Anthropic API on port %d", port)
    with server:
        server.serve_forever()
