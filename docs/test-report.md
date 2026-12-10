# Test report

Case: smart-meter-monitoring. Report date: 2026-12-09 (local time, UTC+1; the JSON files of the measurements carry UTC timestamps).

## How to read this report

- Unless a row says real, every result below comes from a run on the shared stack with **mock Telegram and mock Anthropic** (`scripts/run-tests.ps1` switches the case to a test configuration and back). The test suite sends nothing to a real Telegram chat and makes no real AI call.
- "PASS" means the test ran and passed. "Validated" (static review, reading the code) is stated separately and is never written as PASS.
- Statuses: PASS, FAIL, NOT RUN, NEEDS REAL KEY (cannot be run without a real Anthropic key), MANUAL (needs a human with the real bot or a browser; not done).
- Evidence files are written to `test-results/` (local, not committed). The full default suite ran once, on 2026-12-09 14:04-14:52; summary: `test-results/summary-20261209-145215.txt` (33 result lines, all PASS). The 15-minute dedup run was added afterwards (summary `summary-20261209-152409.txt`).
- Common prefix of all commands below: `powershell -ExecutionPolicy RemoteSigned -File scripts\run-tests.ps1 -SharedComposeFile <shared stack compose file>`. Without `-Only` the command runs the whole default suite (about 35 minutes); the suite result lines were produced by that one run.

## 1. Case acceptance criteria

| ID | Criterion | Result | Command | Date | Evidence |
|---|---|---|---|---|---|
| C1 | `docker compose up` brings everything up, data on the dashboard in 1-2 min | PASS for data and services (mock config); dashboard look MANUAL (not done) | full suite (`-Only C1` alone also works) | 2026-12-09 14:09 | `junit-C1.xml` (10 meters reporting and a Grafana datasource query returning rows within 120 s of `docker compose up`), `summary-20261209-145215.txt` lines `C1` and `C1-services` (10 smm workflows active, services healthy) |
| C2 | Each of the 5 anomalies gives exactly one alert and one recovery | PASS (3 rounds x 5 anomaly types) | full suite (`-Only C2`, `-Rounds 3` is the default) | 2026-12-09 14:19, 535 s | `junit-C2.xml` (3 tests, one per round; asserts exactly 1 incident, 1 alert, 1 recovery per type and no incidents of other types) |
| C2-manual | One run against the real Telegram | NOT RUN for all 5 types; voltage sag only was checked by hand, see section 5 | - | - | - |
| C3 | A broken message does not break the workflow | PASS | full suite (`-Only C3`) | 2026-12-09 14:11, 31 s | `junit-C3.xml`; `summary` line `C3-executions`: 0 failed meter-ingest executions (read from the n8n database) |
| C4 | Stopping the simulator gives a "no data" alert, one per meter, and a recovery after the restart | PASS | full suite (`-Only C4`) | 2026-12-09 14:48-14:50 | `junit-C4-prepare.xml`, `junit-C4-stopped.xml` (within 75 s), `junit-C4-recovered.xml` |
| C5 | Measurements are recorded in the README | PASS: AI cost (real API), latency (real Telegram and Anthropic, 5 samples) and throughput (mock demo) are in the README with their labels | review of `README.md` | 2026-12-10 | section 4 of this report |

## 2. Error handler criteria

| ID | Criterion | Result | Command | Date | Evidence |
|---|---|---|---|---|---|
| E1 | `error-test` (Schedule Trigger to Stop and Error) after activation gives a message with workflow, node, error, Warsaw time, environment and a working execution link | PASS on the mock (fields checked automatically, the execution in the link exists with status `error`); real Telegram and clicking the link in a browser are MANUAL (not done) | full suite (`-Only E1`) | 2026-12-09 14:39 | `junit-E1.xml`, `e1_execution_id.txt`, `summary` line `E1-link` (execution 26384 exists with status `error`) |
| E2 | 10 identical errors: 1 immediate message, 1 summary "repeated 10 times", 10 `error_log` rows | PASS with a 1-minute window; PASS with the real 15-minute window | `-Only E2` (1 min); `-Only E2L` (15 min, same as `-LongWindow`) | 14:34 (1 min); 15:24 (15 min, 1015 s) | `junit-E2.xml`; `junit-E2-15min.xml`; `summary-20261209-152409.txt` |
| E3 | Wrong Telegram token in the handler: notification arrives by email | PASS (the mock answers 401, the message appears in Mailpit) | full suite (`-Only E3`) | 2026-12-09 14:37 | `junit-E3.xml` |
| E4 | Error with secrets in the text: masked in Telegram, email and `error_log` | PASS (fake bot token, `sk-` key, bearer header, email, phone) | full suite (`-Only E4`) | 2026-12-09 14:35 | `junit-E4.xml` |
| E5 | Every working workflow has `settings.errorWorkflow` = the handler | PASS: repository files and the workflows exported from the running instance | full suite (`-Only E5`) | 2026-12-09 14:10 | `junit-E5.xml` (2 tests), `exported/` |
| Req. 3 | Both Error Trigger shapes (`execution` and `trigger`) | PASS for the trigger-shaped payload (injected). A real trigger failure (MQTT cannot connect) is **not** passed to the error workflow by n8n 3.4.3; the case catches it with the fleet watchdog instead (A4c, A5-real-trigger) | `-Only A5` | 2026-12-09 14:35-14:45 | `junit-A5-payload.xml`, `junit-A5-real-trigger.xml`, `junit-A5-restored.xml` |
| Req. 6 | Both channels fail: the handler does not fail silently | Validated by reading `workflows/error-handler.json` (the path ends in "Both Channels Failed", a failed execution). NOT RUN as a test | - | - | see section 5 |
| Req. 8 | Daily error summary workflow | PASS on the mock (one execution through `n8n execute`, message checked) | full suite (`-Only REPORTS`) | 2026-12-09 14:35 | `junit-reports-digest.xml` |
| Req. env | `EXECUTIONS_DATA_SAVE_ON_ERROR`, `EXECUTIONS_DATA_PRUNE`, `EXECUTIONS_DATA_MAX_AGE` | Validated only: present in `docker-compose.shared.example.yml` (lines 70-72); the real shared instance was not checked | - | - | `docker-compose.shared.example.yml` |

## 3. Additional checks (design.md section 10)

| ID | What | Result | Command | Date | Evidence |
|---|---|---|---|---|---|
| UNIT | Unit tests of the simulator and the common code (36 tests) | PASS | `-Only UNIT` | 2026-12-09 14:04 | `junit-UNIT.xml` |
| A1 | SQL tests in a throwaway TimescaleDB (154 assertions: warm-up, hysteresis boundaries, frozen, suppression, duplicates, error windows) | PASS | `-Only A1` | 2026-12-09 14:04 | `sql-tests.log`, `summary-20261209-145215.txt` |
| A2 | AI fallback: invalid JSON, wrong enum, 500, 401, timeout, empty key: alert arrives without AI text | PASS (5 failure modes + empty key; the mock Anthropic, not the real API) | `-Only A2` | 2026-12-09 14:23 and 14:36 | `junit-A2.xml` (1 skipped by design: the empty-key test runs in its own step), `junit-A2-empty-key.xml` |
| A3 | Telegram outage during an incident and its recovery: both arrive once, in order, escalation email | PASS | `-Only A3` | 2026-12-09 14:25 | `junit-A3.xml` |
| A4a | Telegram never answers: failure after about 40 s, attempts grow, one escalation email, no duplicates | PASS | `-Only A4A` | 2026-12-09 14:30 | `junit-A4a.xml` |
| A4b | Relay inactive: email fallback in seconds; relay refuses non-local callers | PASS (active, inactive, restored) | `-Only A4B` | 2026-12-09 14:30-14:31 | `junit-A4b-active.xml`, `junit-A4b-inactive.xml`, `junit-A4b-restored.xml` |
| A4c | Fleet watchdog: stopped ingestion gives one handler message | PASS | `-Only A4C` | 2026-12-09 14:10 | `junit-A4c.xml` |
| A5 | Trigger-shaped payload and a real trigger failure (wrong MQTT password) | PASS (see Req. 3 above) | `-Only A5` | 2026-12-09 14:35-14:45 | `junit-A5-*.xml` |
| A6 | Database unreachable for n8n: handler still alerts, repeats throttled | PASS (limitation recorded: nothing is written to `error_log` in this mode) | `-Only A6` | 2026-12-09 14:46, 51 s | `junit-A6.xml` |
| A7 | No secrets in `workflows/`, the repo or `n8n.env`; `smm` roles cannot connect to the n8n database | PASS (4 tests, 10 secret values checked in 77 files, CONNECT privilege = false for both roles) | `-Only A7` | 2026-12-09 14:10 | `junit-A7.xml`, `summary` lines `A7-values`, `A7-roles` |
| Daily report | `daily-report` workflow | PASS on the mock (one execution, message checked) | `-Only REPORTS` | 2026-12-09 14:35 | `junit-reports-daily.xml` |

## 4. Measurements

All numbers below are **demo / sanity measurements**: Telegram and Anthropic were mocked except where a row says real, the stack is the author's shared Docker host (WSL2, 16 CPUs visible to the container, n8n and PostgreSQL shared with other projects), and the simulator's 10 meters (2 msg/s) ran in the background. They are not production performance claims.

Latency and throughput run on 2026-12-09, configuration: mock Telegram, mock Anthropic (latency) or AI disabled (throughput), `ERROR_WINDOW_MIN=15`, `TEST_MODE=false`. The earlier quick runs of 2026-12-08 (5 samples, 40 s steps) are superseded by these.

| Metric | Result | Measured on | Command | Evidence |
|---|---|---|---|---|
| Latency, MQTT publish to Telegram send | median 0.164 s, p95 0.235 s, max 0.282 s (30 `voltage_sag` injections); cross-check by arrival at the mock: median 0.156 s, p95 0.224 s | mock Telegram, mock AI (answers instantly). This is **pipeline overhead only**. Real Telegram and real AI latency: NOT MEASURED | `-Measure latency -Count 30` | `measure-latency-20261209-142841.json` |
| Throughput without lag | highest passing step 50 msg/s (6000 of 6000 stored, p95 lag 0.056 s, max 0.369 s, no upward trend). At 100 msg/s the step failed: 7040 of 12000 stored at the end of the step, p95 lag 65.9 s, rising. Steps 10, 25 and 50 msg/s passed; 200 msg/s was not run (the ramp stops after the first failure). 0 incidents and 0 errors during the run | mock Telegram, AI disabled, shared n8n and PostgreSQL. Peak sampled during the whole run (including the overloaded 100 msg/s step): n8n 196 % CPU, 6.1 GiB RAM; PostgreSQL 41 % CPU, 251 MiB; Mosquitto 2.6 % CPU | `-Measure throughput` (rates 10,25,50,100,200; 120 s per step) | `measure-throughput-20261209-144058.json`, `docker-stats-20261209-153156.csv` |
| Latency with **real Telegram and real Anthropic** (2026-12-10) | median 1.9 s, max 2.0 s from MQTT publish to Telegram send, 5 `voltage_sag` injections (a small sample: no meaningful p95), 5 of 5 AI answers accepted, 5 alerts marked sent | demo measurement on the shared host | `-Measure latency -Count 5 -RealTelegram -ConfirmRealTelegram -RealAi` | `measure-latency-20261210-102951.json` |
| AI cost per 100 incidents (2026-12-10) | **$0.060** with the final code: 100 of 100 answers accepted, 505 132 input and 18 616 output tokens, `claude-haiku-5-5` at $0.10 / $0.50 per million tokens (price page read 2026-12-10). An earlier run the same day cost $0.042 (326 862 / 18 445 tokens, 86 of 100 accepted); input size depends on how much reading history goes into the request | **real Anthropic**, mock Telegram, synthetic incidents | `-Measure aicost -Count 100 -RealAi -PriceIn 0.10 -PriceOut 0.50 -PriceDate 2026-12-10` | `measure-ai-cost-20261210-095733.json`, `measure-ai-cost-20261210-093748.json` |

### Defects found only by the real model (2026-12-10, fixed)

| What happened | Fix | Re-check |
|---|---|---|
| `claude-haiku-5-5` thinks by default and thinking counts against `max_tokens`: 1 of 10 answers accepted, the rest truncated | thinking disabled, `max_tokens` 600 | 8 of 10 |
| `probable_cause` longer than the 300 character limit (up to 374): 14 of 100 rejected | prompt limits words, limit raised to 500 | 100 of 100 |

After these changes UNIT (36), A1 (154 assertions), A2 (5 modes and empty key) and C2 (3 rounds) were rerun on the mock and passed (`summary-20261210-111627.txt`). The rest of the suite was not rerun.

Reading the real alerts then showed UTC times in the AI text. `get_incident_context` now sends Europe/Warsaw times; A1 (155 assertions) and A2 passed (`summary-20261210-114201.txt`).

## 5. Not verified

- **Real Telegram.** On 2026-12-10 five voltage alerts were sent through the real bot (see section 4). Not verified: the other anomaly types on the real bot (the 5 voltage alerts and 3 recovery messages were read on screen; 2 recoveries were not sent because the run switched off), opening the execution link of the error alert, rate limiting by Telegram. Manual observation during the demo recording on 2026-12-10: one more voltage alert with its recovery (incident #504) and one error-handler alert from `error-test` arrived on the real bot (`docs/screenshots/telegram-alert.png`, `telegram-error.png`).
- **Real Anthropic.** Tested on 2026-12-10 for cost and schema conformance (see section 4). Not verified: retry behaviour on real 429/5xx, and whether the recommendations are useful to a technician (not reviewed by a domain expert). The A2 fallback tests only prove the pipeline handles the failures the mock simulates.
- **MQTT trigger activation failure limit.** In n8n 3.4.3 a failure of the MQTT trigger to connect does not reach the error workflow. The fleet watchdog (A4c, A5-real-trigger) catches the symptom (no data), which was tested; other kinds of trigger activation failure were not tested, and the limits of that watchdog (for example one stuck meter only, or a slow partial outage) are not proven.
- **Both channels failing** (Telegram and email) in the handler: validated by reading only, not run.
- **Grafana dashboard** visual check (graphs, incident annotations, open-incident table): only the datasource query is tested automatically. Manual observation on 2026-12-10: the voltage and power graphs, incident annotations, open and recent incident tables rendered in a browser (`docs/screenshots/grafana-incident.png`); the other panels were not checked.
- **Documented first-run on a clean machine.** The suite ran on the author's shared stack, where the database `smm_metering` already existed; the "no smm objects" start of C1 is not reproduced (the test recreates only the case containers).
- **Concurrency of the shared n8n** with other projects at the same time (the throughput number was taken with whatever else ran on the host).
- **Longer runs.** Continuous aggregates and retention policy are covered only by the SQL tests (A1), not by a long run.
- **Email copy of alerts, Acknowledge button:** not part of this version.
