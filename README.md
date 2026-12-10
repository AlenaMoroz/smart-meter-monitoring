# Smart Meter Monitoring

Real-time anomaly alerts for electricity meters on production lines, for a small factory's on-call technician: n8n, MQTT, TimescaleDB, Grafana, Telegram.

> **Demo project for a fictional client** (Metalpol Sp. z o.o.). All meter data is simulated.

AI only where it adds value: statistics detect, the LLM explains.

## Problem

A small manufacturer has smart electricity meters on 10 production lines, but nobody watches the data. Overloads, phase losses and wasted energy show up on the electricity bill or after something breaks. A raw stream of readings does not help the person on call, and an alert that repeats every few seconds gets muted. Anomalies need to be caught as they happen and reported once, in plain language.

## Solution

- Simulates 10 meters publishing voltage and current per phase, active power and cumulative kWh over MQTT, with injectable anomalies (power spike, voltage sag, phase loss, frozen meter, data gap) and broken messages.
- Validates and stores every message in a TimescaleDB hypertable. Broken messages are logged with a reason code and do not fail the workflow.
- Detects without AI: voltage limits (207-253 V), phase loss, a rolling z-score on power, repeated identical readings, and missing data.
- Opens one incident per meter and anomaly type, sends one alert, and sends one "recovered" message when values return to normal.
- Asks an LLM to explain new incidents only: severity, probable cause and a recommendation. If the AI fails, the alert still goes out with rule-based severity.
- Delivers to Telegram with a link to the Grafana dashboard, which shows power, voltage, incident annotations and open incidents.
- Reports daily: consumption per line and incidents, plus a digest of workflow errors.

> Failures are never silent: retries for transient errors, per-item error handling, and a central error handler with Telegram alerts, deduplication and an error log.

Known exceptions are listed under [Limitations](#limitations-and-next-steps).

## Architecture

```mermaid
flowchart LR
    SIM[Meter simulator] -->|meters/+/telemetry| MQ[Mosquitto]
    MQ --> ING[n8n: meter-ingest]
    ING -->|ingest_message| DB[(PostgreSQL + TimescaleDB)]
    CHK[n8n: meter-missing-data-check] -->|check_missing_data| DB
    DB -->|notification outbox| DISP[n8n: alert-dispatch]
    DISP -->|new alerts only| AI[n8n: ai-analyze-incident]
    AI --> LLM[Anthropic API]
    DISP --> REL[n8n: telegram-send]
    REL --> TG[Telegram]
    DB --> GRAF[Grafana, read-only]
    ERR[n8n: error-handler] --> DB
    ERR --> REL
    ERR -.fallback.-> MAIL[SMTP: Mailpit]
```

- Validation, detection and incident state live in PostgreSQL functions: one atomic call per message.
- An incident and its pending notification are committed together; `alert-dispatch` sends from that outbox.
- Any unhandled workflow failure goes to `error-handler`.
- n8n and PostgreSQL are a shared stack that runs separately. This repository's `docker-compose.yml` runs Mosquitto, Grafana, Mailpit and the simulator.

Full design: [docs/design.md](docs/design.md).

## Key engineering decisions

**Detection is code, not AI.** Thresholds and statistics run in SQL, so detection is repeatable and testable with a controlled clock. AI cost grows with the number of incidents, not with the number of readings.

**No alert floods, no duplicate records.**

- A partial unique index allows one open incident per `(meter_id, type)`; `UNIQUE (incident_id, kind)` allows one alert and one recovery per incident.
- Readings are inserted with `ON CONFLICT (meter_id, ts) DO NOTHING`.
- Hysteresis and consecutive-sample counts limit flapping.
- A power baseline excludes anomalous samples, so a long anomaly does not become the new normal.

**Delivery survives outages.** Notifications are claimed with `FOR UPDATE SKIP LOCKED` and a claim token, retried with exponential backoff and never dropped. A recovery waits until its alert has been sent. At the fifth failed attempt the problem is escalated once to the error handler. Delivery is at-least-once.

**The LLM answer is not trusted.** It is checked against a strict schema. Timeouts, HTTP errors, invalid JSON or a missing key produce an alert without AI text. The model receives readings bucketed per minute for the last 30 minutes, which keeps the request size bounded.

**Errors are handled on three levels.**

| Level | Example | Handling |
|---|---|---|
| Transient | timeout, 429, 5xx | Node retries, LLM retry loop with growing pause, outbox backoff |
| Per item | broken MQTT message, invalid AI answer | Logged or degraded; the rest continues |
| Unhandled | database unreachable, code error | `error-handler` |

The error handler masks tokens, keys, emails and phone numbers, writes to `error_log`, suppresses repeats within a 15-minute window and then sends one "repeated N times" summary, and falls back to email if Telegram fails. It can still alert when the case database is unreachable.

**Telegram calls go through a relay.** The Telegram node in n8n 3.4.3 has no timeout option, so all senders call a local-only webhook workflow (`telegram-send`) with explicit timeouts and retries.

**Secrets stay out of the workflows.** They live in `.env`, n8n Credentials and Docker secrets. Workflows read only non-secret `SMM_*` variables.

## Tech stack

| Area | Used |
|---|---|
| Orchestration | n8n 3.4.3 (self-hosted, data in PostgreSQL) |
| Database | PostgreSQL 16 with TimescaleDB (`timescale/timescaledb:2.32.2-pg16`): hypertable, 1-minute and 1-hour continuous aggregates, retention policies |
| Messaging | Eclipse Mosquitto 2.0.20 (password auth, per-user topic ACL) |
| Dashboard | Grafana 11.4.0, provisioned from files |
| AI | Anthropic Messages API (`claude-haiku-5-5` by default) |
| Alerts | Telegram Bot API; Mailpit v1.21.8 as the fallback email sink |
| Scripts | Python 3.12 in containers (simulator, mocks, tests, measurements); Windows PowerShell for setup |

## Demo results

These are demo measurements on a shared Docker host (WSL2, 16 CPUs visible to the container, n8n and PostgreSQL shared with other projects), with the 10 simulated meters running in the background. They are not production performance claims.

| Metric | Result | What was real | Date |
|---|---|---|---|
| MQTT publish to Telegram send | median 1.9 s, max 2.0 s. Only 5 `voltage_sag` injections, too few for a meaningful p95 | Real Telegram, real Anthropic | 2026-12-10 |
| AI cost per 100 incidents | $0.060: 100 of 100 answers accepted, 505,132 input and 18,616 output tokens at $0.10 / $0.50 per million (price read 2026-12-10) | Real Anthropic, mock Telegram, synthetic incidents | 2026-12-10 |
| Throughput without lag | 50 msg/s was the highest passing step (6,000 of 6,000 stored, p95 lag 0.056 s, 120 s step). 100 msg/s failed (7,040 of 12,000 stored at the end of the step) | Mock Telegram, AI disabled | 2026-12-09 |

The input size, and so the AI cost, depends on how much reading history goes into each request.

### What was tested

Automated tests ran on the shared stack with **mock Telegram and mock Anthropic**. The full suite passed on 2026-12-09, and the 15-minute error deduplication run passed afterwards. It covered, among other things:

- each of the 5 anomalies giving exactly one alert and one recovery (3 rounds);
- broken messages, and a stopped simulator raising "no data" for each meter;
- the AI fallback modes, a Telegram outage, and the error handler (deduplication, email fallback, masking);
- SQL tests in a throwaway TimescaleDB (155 assertions) and 36 unit tests.

After the fixes found by the first real AI run (2026-12-10), only the unit tests, SQL tests, AI fallback and anomaly rounds were rerun, and they passed. Details: [docs/test-report.md](docs/test-report.md).

## How to run

### Prerequisites

- Windows with Windows PowerShell 5.1 or newer (the setup and test scripts are PowerShell).
- Docker with Docker Compose.
- A Telegram bot token and chat ID for alerts. Use a bot of its own.
- Optional: an Anthropic API key. Without it, alerts use rule-based severity.

Run all commands from the repository root.

### Option A: you do not have n8n yet

`docker-compose.shared.example.yml` is a minimal n8n + TimescaleDB stack. **Its configuration is validated, but it has not been run, and these steps have not been tried on a clean machine.** Do not start it next to an existing instance: container names, ports and the `postgres` service name would clash.

```powershell
# 1. Creates .env with random passwords, then stops because no n8n is running yet (expected)
powershell -ExecutionPolicy RemoteSigned -File scripts\setup.ps1
```

Edit `.env`: set `SHARED_POSTGRES_PASSWORD` and `SHARED_N8N_ENCRYPTION_KEY` (long random values, letters and digits), `TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID` and, optionally, `ANTHROPIC_API_KEY`.

```powershell
# 2. Start n8n and TimescaleDB
docker compose -f docker-compose.shared.example.yml up -d
```

Open http://127.0.0.1:5678 and create the owner account. Then:

```powershell
# 3. Database, credentials and workflows
powershell -ExecutionPolicy RemoteSigned -File scripts\setup.ps1 -ApplyN8nEnv -SharedComposeFile .\docker-compose.shared.example.yml

# 4. Mosquitto, Grafana, Mailpit and the simulator
docker compose up -d
```

### Option B: you already run a shared n8n stack

Your stack needs:

- compose services `n8n` (3.4.3) and `postgres` (with TimescaleDB) on one Docker network (default `n8n-local_default`);
- `N8N_BLOCK_ENV_ACCESS_IN_NODE=false` (read the [security warning](#security-notes) first);
- an `env_file` entry pointing at this repository's `n8n.env` (mark it `required: false`, as the example does, because `setup.ps1` generates the file);
- recommended for working execution links: `EXECUTIONS_DATA_SAVE_ON_ERROR=all`, `EXECUTIONS_DATA_PRUNE=true`, `EXECUTIONS_DATA_MAX_AGE`.

If your container or network names differ, set `SHARED_N8N_CONTAINER`, `SHARED_POSTGRES_CONTAINER` and `SHARED_NETWORK` in `.env` (copy them from `.env.example`).

**Back up your n8n first.** `setup.ps1` runs SQL as the database superuser, creates the database `smm_metering` and two `smm_*` roles, revokes `CONNECT` on the n8n database from `PUBLIC`, and imports `smm-*` credentials and workflows. With `-ApplyN8nEnv` it recreates the n8n container.

```powershell
# First run creates .env if it is missing: add the Telegram and Anthropic values, then run it again
powershell -ExecutionPolicy RemoteSigned -File scripts\setup.ps1 -ApplyN8nEnv -SharedComposeFile D:\stack\docker-compose.yml
docker compose up -d
```

Later runs of `setup.ps1` need `-ApplyN8nEnv -SharedComposeFile` only after you change a value that goes into `n8n.env`. Each run overwrites the `smm-*` workflows, so export any edits made in the n8n editor to `workflows/` first.

### See it work

| What | Where (default ports) |
|---|---|
| n8n | http://127.0.0.1:5678 |
| Grafana dashboard (anonymous viewer) | http://127.0.0.1:3001/d/meter-overview/meter-overview |
| Mailpit (fallback emails) | http://127.0.0.1:8026 |
| MQTT broker | `127.0.0.1:1884` |

Inject an anomaly:

```powershell
docker compose exec simulator python inject.py --meter meter-03 --anomaly voltage_sag
```

`--anomaly` accepts `power_spike`, `voltage_sag`, `phase_loss`, `frozen`, `data_gap` and `bad_message`; `--duration` sets the length in seconds. The power detector needs about 2 minutes of normal data before it reacts to `power_spike`. Set `SIM_SCHEDULE=demo` in `.env` to cycle through the anomalies automatically.

### Configuration

`.env` is the only file you edit; [.env.example](.env.example) documents it. `setup.ps1` derives `n8n.env` from it.

| Variable | Default | Meaning |
|---|---|---|
| `TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID` | empty | Alert delivery |
| `ANTHROPIC_API_KEY` | empty | Empty disables AI analysis |
| `ANTHROPIC_MODEL` | `claude-haiku-5-5` | Model for incident analysis |
| `APP_ENV` | `demo` | Label shown in error notifications |
| `NO_DATA_TIMEOUT_S` | `45` | Silence before a "no data" incident (demo value) |
| `ERROR_WINDOW_MIN` | `15` | Error deduplication window |
| `SIM_INTERVAL_S` | `5` | Seconds between readings per meter |
| `ERROR_TEST_ENABLED` | `false` | Publishes `error-test`, which fails on purpose every 10 s |

### Run the tests

```powershell
powershell -ExecutionPolicy RemoteSigned -File scripts\run-tests.ps1 -SharedComposeFile D:\stack\docker-compose.yml
```

Use your own compose file path. Read this before running:

- The tests **recreate the n8n container of the shared stack** and **delete this case's incidents, notifications and logs**.
- The full suite takes about 35 minutes. `-Only C3,E2` runs a subset.
- Afterwards all `smm` workflows are **unpublished** and the simulator is **stopped**, on purpose. To use the case again, run `scripts\setup.ps1`, then `docker compose up -d`.
- If a run is killed, repeat the command with `-Restore` added.

## Repository layout

```
workflows/   n8n workflow exports (workflows/test/ is test-only)
db/          roles, schema, detection functions, settings
grafana/     datasource and dashboard provisioning
mosquitto/   broker configuration and ACL
scripts/     setup, simulator, mocks, tests, measurements
docs/        design, test report, screenshots, demo video
```

## Screenshots and demo video

[Watch the demo video](docs/demo-edited.mp4) (61 s, captions, no sound): normal data, an injected voltage sag, the alert with AI analysis, and the recovery. Pauses are cut and the wait for the sag to end plays at 4x speed.

[![Voltage on all three phases of meter-03 during the injected sag](docs/screenshots/cover.png)](docs/demo-edited.mp4)

**Grafana: the incident on the dashboard**

![Meter Overview dashboard with power, voltage and the resolved incident](docs/screenshots/grafana-incident.png)

**Telegram: one alert, one recovery**

![Alert with probable cause and recommendation, followed by the recovery message](docs/screenshots/telegram-alert.png)

**Telegram: error notification from a deliberately failing test workflow**

![Error notification with workflow, node, message, time and execution link](docs/screenshots/telegram-error.png)

**n8n workflows**

`meter-ingest`

![meter-ingest workflow](docs/screenshots/n8n-ingest.png)

`ai-analyze-incident`

![ai-analyze-incident workflow](docs/screenshots/n8n-ai.png)

`error-handler`

![error-handler workflow](docs/screenshots/n8n-error-handler.png)

## Limitations and next steps

### Security notes

This is a local demo, not a hardened deployment.

- Environment access in n8n nodes is on. Every workflow on the instance, and anyone who can edit one, can read every environment variable of the n8n container. On a shared instance this can expose other projects' and the instance's secrets. This was accepted for the demo; a client installation should use a dedicated instance with environment access blocked.
- No TLS, including MQTT. The simulator publishes all meters through a single account.
- Mailpit and the test mock's control API have no authentication on the shared Docker network. Mailpit's host port binds to `127.0.0.1`.
- Grafana allows anonymous viewers so that alert links open directly.

### Not verified

- **Real Telegram:** voltage alerts and recoveries, and one error-handler alert, were read on screen. The other anomaly types, opening the execution link from the error alert, and Telegram rate limiting were not checked there.
- **Real Anthropic:** retries on real 429 or 5xx responses were not observed, and no domain expert has reviewed whether the recommendations help a technician.
- **Both Telegram and email failing** in the error handler: checked by reading the workflow, not by a test.
- **Grafana dashboard appearance:** no automated check beyond the datasource query. The voltage, power and incident panels were checked by eye during the demo recording; the other panels were not.
- **First run on a clean machine**, and the example shared stack.
- **Long runs**, including continuous aggregates and retention over time.

### Known limits

- **MQTT trigger activation failure:** in n8n 3.4.3, if the MQTT trigger cannot connect, the error does not reach the error workflow. A fleet watchdog catches the symptom (no telemetry from any meter). Other trigger activation failures were not tested, and a partial outage may not trip the watchdog.
- Messages published while n8n or the database is down are lost; there is no store-and-forward.
- If the whole PostgreSQL server is down, n8n cannot alert. Production needs an external watchdog.
- While the case database is unreachable, errors are not written to `error_log`.
- Telegram delivery is at-least-once, so a duplicate message is possible.
- Growing retry pauses exist for the LLM call and alert delivery; other nodes use fixed pauses.
- The z-score baseline knows nothing about shifts or machine cycles. A real switch-off raises an alert, and a permanent load change stays open until `close_incident()` is called. A spike during warm-up is not detected.
- A meter that has never sent data is not reported as missing.
- A fleet-wide outage produces one alert per meter, with no grouping.
- A voltage that slowly swings across the hysteresis band opens a new incident each time.
- Links in messages point to `127.0.0.1` and open only on the demo machine.
- Single n8n instance: no queue mode, no high availability.

### Next steps

- An "Acknowledge" button in Telegram (needs a public HTTPS webhook).
- Email copies of meter alerts.
- A dedicated n8n instance, TLS, and per-device MQTT accounts.
- Alert grouping for fleet-wide outages.
- Latency measurement with a larger sample.
