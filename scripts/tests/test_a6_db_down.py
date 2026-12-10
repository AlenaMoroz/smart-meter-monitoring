"""A6: the metering database is unreachable for n8n; the error handler must still alert.

run-tests.ps1 gives the credential ``smm-db`` a wrong password (HOST_STEP=a6) and
stops the simulator. The database itself keeps running, so the test can read it.
"""

from __future__ import annotations

import os
import time

import pytest

from tests.harness import Harness, wait_until

pytestmark = pytest.mark.skipif(os.environ.get("HOST_STEP") != "a6", reason="needs a broken smm-db")


def test_a6_handler_alerts_without_the_database_and_throttles(harness: Harness) -> None:
    harness.mock.reset()
    harness.mail.clear()
    marker = "A6 deliberate failure without database"
    # the first call after the credential change may race the new connection pool
    harness.inject_error(marker)
    message = wait_until(lambda: harness.mock.containing(marker), 90, "the Telegram message")[0]
    assert message.text.startswith("n8n error [demo]\n"), message.text
    assert "Workflow: error-inject\n" in message.text and "Node: Fail Execution\n" in message.text
    assert (
        harness.db.all("SELECT 1 FROM error_log WHERE position(%s IN error_message) > 0", (marker,))
        == []
    )

    # Limitation, recorded: the same error within 15 minutes is throttled in the static
    # data of the handler (one message per workflow and node), and nothing is counted.
    for _ in range(3):
        harness.inject_error(marker)
        time.sleep(2)
    time.sleep(40)
    assert len(harness.mock.containing(marker)) == 1
    harness.record("A6", {"messages_for_4_identical_errors": 1, "error_log_rows": 0})
