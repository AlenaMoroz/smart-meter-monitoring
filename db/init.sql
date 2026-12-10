-- =============================================================================
-- Smart Meter Monitoring: schema of the "smm_metering" database
--
-- Applied by scripts/setup.ps1 as a superuser, after db/bootstrap.sql has created
-- the roles smm_app and smm_grafana_ro. Run WITHOUT a wrapping transaction (continuous aggregates
-- cannot be created inside one). Safe to run again on an existing database.
-- Contains no passwords.
--
-- n8n's own data lives in a separate database ("n8n"), not here.
-- =============================================================================

\set ON_ERROR_STOP on

CREATE EXTENSION IF NOT EXISTS timescaledb;

-- -----------------------------------------------------------------------------
-- Tables
-- -----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS app_config (
    key   text PRIMARY KEY,
    value text NOT NULL
);

CREATE TABLE IF NOT EXISTS meters (
    meter_id  text PRIMARY KEY,
    line_name text NOT NULL,
    active    boolean NOT NULL DEFAULT true
);

CREATE TABLE IF NOT EXISTS meter_readings (
    ts                timestamptz      NOT NULL,
    meter_id          text             NOT NULL,
    received_at       timestamptz      NOT NULL,
    v_l1              double precision NOT NULL,
    v_l2              double precision NOT NULL,
    v_l3              double precision NOT NULL,
    i_l1              double precision NOT NULL,
    i_l2              double precision NOT NULL,
    i_l3              double precision NOT NULL,
    p_kw              double precision NOT NULL,
    energy_kwh        double precision NOT NULL,
    baseline_eligible boolean          NOT NULL DEFAULT true
);

SELECT create_hypertable('meter_readings', by_range('ts', INTERVAL '1 day'), if_not_exists => TRUE);

-- One index is both the idempotency key (ON CONFLICT (meter_id, ts)) and the
-- "latest rows of one meter" index. A second, non-unique index on the same
-- columns would only slow down ingestion.
CREATE UNIQUE INDEX IF NOT EXISTS meter_readings_meter_ts_uq
    ON meter_readings (meter_id, ts DESC);

CREATE TABLE IF NOT EXISTS meter_state (
    meter_id         text PRIMARY KEY REFERENCES meters (meter_id),
    last_ts          timestamptz NOT NULL,
    last_received_at timestamptz NOT NULL,
    signature        text        NOT NULL,
    identical_count  integer     NOT NULL
);

CREATE TABLE IF NOT EXISTS detector_state (
    meter_id     text    NOT NULL REFERENCES meters (meter_id),
    type         text    NOT NULL CHECK (type IN
                     ('no_data', 'phase_loss', 'voltage_out_of_range', 'power_anomaly', 'frozen_meter')),
    bad_streak   integer NOT NULL DEFAULT 0,
    good_streak  integer NOT NULL DEFAULT 0,
    first_bad_ts timestamptz,
    PRIMARY KEY (meter_id, type)
);

CREATE TABLE IF NOT EXISTS incidents (
    id             bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    meter_id       text        NOT NULL REFERENCES meters (meter_id),
    type           text        NOT NULL CHECK (type IN
                       ('no_data', 'phase_loss', 'voltage_out_of_range', 'power_anomaly', 'frozen_meter')),
    status         text        NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'resolved')),
    started_at     timestamptz NOT NULL,
    detected_at    timestamptz NOT NULL,
    resolved_at    timestamptz,
    resolution     text        CHECK (resolution IN ('recovered', 'manual')),
    open_values    jsonb,
    resolve_values jsonb,
    baseline_mean  double precision,
    baseline_sigma double precision,
    ai_status      text        CHECK (ai_status IN ('ok', 'invalid', 'error', 'disabled')),
    severity       text        CHECK (severity IN ('low', 'medium', 'high')),
    probable_cause text,
    recommendation text,
    CHECK ((status = 'open') = (resolved_at IS NULL))
);

-- At most one OPEN incident per meter and anomaly type (the "cooldown").
CREATE UNIQUE INDEX IF NOT EXISTS incidents_one_open_uq
    ON incidents (meter_id, type) WHERE status = 'open';
CREATE INDEX IF NOT EXISTS incidents_started_idx ON incidents (started_at DESC);

-- Notification outbox. One alert and at most one recovery per incident.
CREATE TABLE IF NOT EXISTS notifications (
    id                  bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    incident_id         bigint      NOT NULL REFERENCES incidents (id) ON DELETE CASCADE,
    kind                text        NOT NULL CHECK (kind IN ('alert', 'recovery')),
    status              text        NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'sending', 'sent')),
    attempts            integer     NOT NULL DEFAULT 0,
    next_attempt_at     timestamptz NOT NULL,
    claimed_at          timestamptz,
    sent_at             timestamptz,
    telegram_message_id text,
    last_error          text,
    created_at          timestamptz NOT NULL,
    claim_token         uuid,          -- identifies the run that holds the lease
    escalated_at        timestamptz,   -- delivery escalation already raised
    UNIQUE (incident_id, kind)
);
ALTER TABLE notifications ADD COLUMN IF NOT EXISTS claim_token  uuid;
ALTER TABLE notifications ADD COLUMN IF NOT EXISTS escalated_at timestamptz;
CREATE INDEX IF NOT EXISTS notifications_unsent_idx
    ON notifications (next_attempt_at, id) WHERE status <> 'sent';

CREATE TABLE IF NOT EXISTS ai_calls (
    id            bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    ts            timestamptz NOT NULL DEFAULT clock_timestamp(),
    incident_id   bigint      REFERENCES incidents (id) ON DELETE CASCADE,
    model         text,
    http_status   integer,
    result        text        NOT NULL,
    input_tokens  integer,
    output_tokens integer,
    latency_ms    integer
);
CREATE INDEX IF NOT EXISTS ai_calls_ts_idx ON ai_calls (ts);

CREATE TABLE IF NOT EXISTS rejected_messages (
    id          bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    received_at timestamptz NOT NULL,
    topic       text,
    reason      text        NOT NULL,
    detail      text,
    payload     text
);
CREATE INDEX IF NOT EXISTS rejected_messages_received_idx ON rejected_messages (received_at);

CREATE TABLE IF NOT EXISTS error_log (
    id            bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    ts            timestamptz NOT NULL,
    workflow_name text        NOT NULL,
    node_name     text        NOT NULL,
    error_message text        NOT NULL,
    execution_id  text,
    fingerprint   text        NOT NULL,
    notified      boolean     NOT NULL DEFAULT false,
    channel       text,
    source        text        NOT NULL CHECK (source IN ('execution', 'trigger')),
    environment   text
);
CREATE INDEX IF NOT EXISTS error_log_fingerprint_idx ON error_log (fingerprint, ts);
CREATE INDEX IF NOT EXISTS error_log_ts_idx ON error_log (ts);

CREATE TABLE IF NOT EXISTS error_windows (
    id                 bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    fingerprint        text        NOT NULL,
    window_start       timestamptz NOT NULL,
    window_end         timestamptz NOT NULL,
    occurrences        integer     NOT NULL DEFAULT 1,
    last_error_id      bigint      REFERENCES error_log (id) ON DELETE SET NULL,
    released           boolean     NOT NULL DEFAULT false,
    summary_claimed_at timestamptz,
    summary_sent_at    timestamptz,
    summary_channel    text
);
CREATE INDEX IF NOT EXISTS error_windows_fingerprint_idx ON error_windows (fingerprint, window_end);

CREATE TABLE IF NOT EXISTS monitor_heartbeat (
    name        text PRIMARY KEY,
    last_run_at timestamptz,
    resumed_at  timestamptz
);

-- -----------------------------------------------------------------------------
-- Seed data (db/configure.sql overrides the values that come from .env)
-- -----------------------------------------------------------------------------

INSERT INTO app_config (key, value) VALUES
    ('v_min', '207'),
    ('v_max', '253'),
    ('v_recover_min', '210'),
    ('v_recover_max', '250'),
    ('phase_loss_v', '50'),
    ('voltage_open_n', '1'),
    ('phase_open_n', '1'),
    ('power_window_min', '60'),
    ('power_min_samples', '24'),
    ('power_z_open', '4.0'),
    ('power_pct_open', '0.25'),
    ('power_z_recover', '2.0'),
    ('power_pct_recover', '0.15'),
    ('power_sigma_floor_pct', '0.05'),
    ('power_sigma_floor_kw', '0.5'),
    ('power_open_n', '2'),
    ('frozen_n', '6'),
    ('recover_n', '3'),
    ('no_data_timeout_s', '45'),
    ('monitor_gap_s', '30'),   -- keep below no_data_timeout_s
    ('fleet_startup_grace_s', '180'),   -- "no telemetry at all" waits this long after a (re)start
    ('error_window_min', '15'),
    ('ai_enabled', 'false'),
    ('grafana_url', 'http://127.0.0.1:3001')
ON CONFLICT (key) DO NOTHING;

INSERT INTO meters (meter_id, line_name)
SELECT 'meter-' || lpad(n::text, 2, '0'), 'Line ' || n
FROM generate_series(1, 10) AS n
ON CONFLICT (meter_id) DO NOTHING;

INSERT INTO monitor_heartbeat (name) VALUES ('missing_data')
ON CONFLICT (name) DO NOTHING;

-- -----------------------------------------------------------------------------
-- Internal helpers
-- -----------------------------------------------------------------------------

-- Serialises everything that changes the state of one meter (transaction scope).
CREATE OR REPLACE FUNCTION _lock_meter(p_meter text)
RETURNS void LANGUAGE sql AS $$
    SELECT pg_advisory_xact_lock(hashtextextended('meter:' || p_meter, 0));
$$;

CREATE OR REPLACE FUNCTION _reading_values(
    p_ts timestamptz,
    p_v1 double precision, p_v2 double precision, p_v3 double precision,
    p_i1 double precision, p_i2 double precision, p_i3 double precision,
    p_kw double precision, p_energy double precision)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'ts', p_ts,
        'voltage_v', jsonb_build_object('l1', p_v1, 'l2', p_v2, 'l3', p_v3),
        'current_a', jsonb_build_object('l1', p_i1, 'l2', p_i2, 'l3', p_i3),
        'active_power_kw', p_kw,
        'energy_kwh', p_energy);
$$;

CREATE OR REPLACE FUNCTION _reject(
    p_topic text, p_b64 text, p_text text, p_reason text, p_detail text, p_now timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO rejected_messages (received_at, topic, reason, detail, payload)
    VALUES (p_now,
            left(p_topic, 200),
            p_reason,
            left(p_detail, 200),
            -- readable text when the payload is valid UTF-8, base64 otherwise
            left(coalesce(p_text, 'base64:' || p_b64), 1000));
    RETURN jsonb_build_object('status', 'rejected', 'reason', p_reason, 'events', '[]'::jsonb);
END;
$$;

-- Same masking rules as the error-handler workflow, for error texts stored by SQL.
CREATE OR REPLACE FUNCTION mask_secrets(p_text text)
RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    s text := p_text;
BEGIN
    s := regexp_replace(s, '\d{6,12}:[A-Za-z0-9_-]{30,}', '[TOKEN]', 'gi');
    s := regexp_replace(s, 'sk-[A-Za-z0-9_-]{8,}', '[KEY]', 'gi');
    s := regexp_replace(s, '(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+', '\1 [TOKEN]', 'gi');
    s := regexp_replace(s, 'eyJ[\w-]+\.[\w-]+\.[\w-]+', '[TOKEN]', 'gi');
    s := regexp_replace(s, '://[^/\s:@]+:[^/\s@]+@', '://[CREDENTIALS]@', 'gi');
    s := regexp_replace(s, '(password|passwd|pwd|secret|token|api[_-]?key)(["'']?\s*[:=]\s*["'']?)[^\s"'',&}]+', '\1\2[SECRET]', 'gi');
    s := regexp_replace(s, '([?&](key|access_token|auth|sig|signature)=)[^&\s"'']+', '\1[SECRET]', 'gi');
    s := regexp_replace(s, '[\w.+-]+@[\w-]+(\.[\w-]+)+', '[EMAIL]', 'gi');
    s := regexp_replace(s, '\+\d[\d ()-]{7,}\d', '[PHONE]', 'g');
    s := regexp_replace(s, '\y\d{3}[ -]?\d{3}[ -]?\d{3}\y', '[PHONE]', 'g');
    RETURN s;
END;
$$;

-- Streak bookkeeping, incident open/recovery and outbox insert for one detector.
-- Must be called while holding the meter lock. Returns an event or NULL.
CREATE OR REPLACE FUNCTION _apply_detector(
    p_meter text, p_type text,
    p_bad boolean, p_good boolean,
    p_open_n integer, p_recover_n integer,
    p_ts timestamptz, p_values jsonb,
    p_mean double precision, p_sigma double precision,
    p_now timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_bad       integer := 0;
    v_good      integer := 0;
    v_first     timestamptz;
    v_old       detector_state%ROWTYPE;
    v_incident  bigint;
    v_started   timestamptz;
    v_notif     bigint;
    v_kind      text;
BEGIN
    SELECT * INTO v_old FROM detector_state WHERE meter_id = p_meter AND type = p_type;

    SELECT id, started_at INTO v_incident, v_started
    FROM incidents WHERE meter_id = p_meter AND type = p_type AND status = 'open';

    IF v_incident IS NULL THEN
        -- Only bad samples matter while nothing is open.
        IF p_bad THEN
            v_bad := coalesce(v_old.bad_streak, 0) + 1;
            v_first := CASE WHEN coalesce(v_old.bad_streak, 0) > 0 THEN v_old.first_bad_ts ELSE p_ts END;

            IF v_bad >= p_open_n THEN
                INSERT INTO incidents (meter_id, type, started_at, detected_at,
                                       open_values, baseline_mean, baseline_sigma)
                VALUES (p_meter, p_type, coalesce(v_first, p_ts), p_now, p_values, p_mean, p_sigma)
                ON CONFLICT (meter_id, type) WHERE status = 'open' DO NOTHING
                RETURNING id INTO v_incident;

                IF v_incident IS NOT NULL THEN
                    v_kind := 'alert';
                END IF;
                v_bad := 0;
                v_first := NULL;
            END IF;
        END IF;
    ELSE
        -- Only good samples matter while an incident is open.
        IF p_good THEN
            v_good := coalesce(v_old.good_streak, 0) + 1;

            IF v_good >= p_recover_n THEN
                UPDATE incidents
                SET status = 'resolved', resolution = 'recovered',
                    resolved_at = greatest(p_ts, v_started), resolve_values = p_values
                WHERE id = v_incident;
                v_kind := 'recovery';
                v_good := 0;
            END IF;
        END IF;
    END IF;

    -- Write only on change, so healthy meters cost no extra writes.
    IF v_old.meter_id IS NULL THEN
        IF v_bad <> 0 OR v_good <> 0 THEN
            INSERT INTO detector_state (meter_id, type, bad_streak, good_streak, first_bad_ts)
            VALUES (p_meter, p_type, v_bad, v_good, v_first);
        END IF;
    ELSIF (v_old.bad_streak, v_old.good_streak, v_old.first_bad_ts)
          IS DISTINCT FROM (v_bad, v_good, v_first) THEN
        UPDATE detector_state
        SET bad_streak = v_bad, good_streak = v_good, first_bad_ts = v_first
        WHERE meter_id = p_meter AND type = p_type;
    END IF;

    IF v_kind IS NULL THEN
        RETURN NULL;
    END IF;

    INSERT INTO notifications (incident_id, kind, next_attempt_at, created_at)
    VALUES (v_incident, v_kind, p_now, p_now)
    ON CONFLICT (incident_id, kind) DO NOTHING
    RETURNING id INTO v_notif;

    IF v_notif IS NULL THEN
        RETURN NULL;
    END IF;

    RETURN jsonb_build_object('notification_id', v_notif, 'incident_id', v_incident,
                              'kind', v_kind, 'meter_id', p_meter, 'type', p_type);
END;
$$;

-- -----------------------------------------------------------------------------
-- Ingestion: validation, storage and detection in one transaction
-- -----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION ingest_message(
    p_topic text,
    p_payload_b64 text,
    p_now timestamptz DEFAULT clock_timestamp())
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    c_paths CONSTANT text[] := ARRAY[
        'voltage_v,l1', 'voltage_v,l2', 'voltage_v,l3',
        'current_a,l1', 'current_a,l2', 'current_a,l3',
        'active_power_kw', 'energy_kwh'];
    c_max   CONSTANT numeric[] := ARRAY[500, 500, 500, 1000, 1000, 1000, 1000, 1000000000];

    v_bytes     bytea;
    v_text      text;
    v_doc       jsonb;
    v_meter     text;
    v_ts_text   text;
    v_ts        timestamptz;
    v_path      text;
    v_node      jsonb;
    v_num       numeric;
    v_m         double precision[] := ARRAY[]::double precision[];
    i           integer;

    c           jsonb;   -- app_config
    v_timeout   interval;
    v_recover_n integer;
    v_rows      integer;
    st          meter_state%ROWTYPE;
    v_signature text;
    v_identical integer;
    v_values    jsonb;
    v_events    jsonb := '[]'::jsonb;
    v_event     jsonb;

    v_open      text[];        -- open incident types at the start of this message
    v_pw_mean   double precision;
    v_pw_sigma  double precision;
    v_dirty     text[];        -- detectors that have a non-zero streak

    v_min_v     double precision;
    v_max_v     double precision;
    v_bad       boolean;
    v_good      boolean;
    v_phase_bad boolean;
    v_volt_bad  boolean;
    v_power_bad boolean := false;
    v_stale     boolean;
    v_n         bigint;
    v_avg       double precision;
    v_std       double precision;
    v_dev       double precision;
    v_eligible  boolean;
BEGIN
    -- 1. Validation --------------------------------------------------------------
    BEGIN
        v_bytes := decode(p_payload_b64, 'base64');
    EXCEPTION WHEN OTHERS THEN
        RETURN _reject(p_topic, p_payload_b64, NULL, 'invalid_json', 'payload is not base64', p_now);
    END;

    IF v_bytes IS NULL THEN
        RETURN _reject(p_topic, '', NULL, 'invalid_json', 'empty payload', p_now);
    END IF;

    BEGIN
        v_text := convert_from(v_bytes, 'UTF8');   -- rejects NUL bytes and bad UTF-8
    EXCEPTION WHEN OTHERS THEN
        v_text := NULL;
    END;

    IF octet_length(v_bytes) > 4096 THEN
        RETURN _reject(p_topic, p_payload_b64, v_text, 'payload_too_large',
                       octet_length(v_bytes) || ' bytes', p_now);
    END IF;

    IF v_text IS NULL THEN
        RETURN _reject(p_topic, p_payload_b64, NULL, 'invalid_json', 'not valid UTF-8 text', p_now);
    END IF;

    BEGIN
        v_doc := v_text::jsonb;
    EXCEPTION WHEN OTHERS THEN
        v_doc := NULL;
    END;

    IF v_doc IS NULL OR jsonb_typeof(v_doc) <> 'object' THEN
        RETURN _reject(p_topic, p_payload_b64, v_text, 'invalid_json', 'not a JSON object', p_now);
    END IF;

    FOREACH v_path IN ARRAY ARRAY['meter_id', 'ts'] || c_paths LOOP
        v_node := v_doc #> string_to_array(v_path, ',');
        IF v_node IS NULL OR jsonb_typeof(v_node) = 'null' THEN
            RETURN _reject(p_topic, p_payload_b64, v_text, 'missing_field',
                           replace(v_path, ',', '.'), p_now);
        END IF;
    END LOOP;

    FOREACH v_path IN ARRAY ARRAY['meter_id', 'ts'] LOOP
        IF jsonb_typeof(v_doc -> v_path) <> 'string' THEN
            RETURN _reject(p_topic, p_payload_b64, v_text, 'wrong_type', v_path, p_now);
        END IF;
    END LOOP;

    FOREACH v_path IN ARRAY c_paths LOOP
        IF jsonb_typeof(v_doc #> string_to_array(v_path, ',')) <> 'number' THEN
            RETURN _reject(p_topic, p_payload_b64, v_text, 'wrong_type',
                           replace(v_path, ',', '.'), p_now);
        END IF;
    END LOOP;

    v_node := v_doc -> 'schema_version';
    IF v_node IS NOT NULL AND jsonb_typeof(v_node) <> 'null' AND v_node <> to_jsonb(1) THEN
        RETURN _reject(p_topic, p_payload_b64, v_text, 'unsupported_version', v_node::text, p_now);
    END IF;

    v_meter := v_doc ->> 'meter_id';
    IF p_topic IS NULL
       OR p_topic !~ '^meters/[^/]+/telemetry$'
       OR split_part(p_topic, '/', 2) <> v_meter THEN
        RETURN _reject(p_topic, p_payload_b64, v_text, 'meter_mismatch', v_meter, p_now);
    END IF;

    IF NOT EXISTS (SELECT 1 FROM meters WHERE meter_id = v_meter AND active) THEN
        RETURN _reject(p_topic, p_payload_b64, v_text, 'unknown_meter', v_meter, p_now);
    END IF;

    v_ts_text := v_doc ->> 'ts';
    IF v_ts_text ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d{1,9})?)?(Z|[+-]\d{2}(:?\d{2})?)$' THEN
        BEGIN
            v_ts := v_ts_text::timestamptz;
        EXCEPTION WHEN OTHERS THEN
            v_ts := NULL;
        END;
    END IF;

    IF v_ts IS NULL
       OR v_ts > p_now + INTERVAL '60 seconds'
       OR v_ts < p_now - INTERVAL '24 hours' THEN
        RETURN _reject(p_topic, p_payload_b64, v_text, 'bad_timestamp', v_ts_text, p_now);
    END IF;

    FOR i IN 1 .. array_length(c_paths, 1) LOOP
        BEGIN
            v_num := (v_doc #>> string_to_array(c_paths[i], ','))::numeric;
        EXCEPTION WHEN OTHERS THEN
            v_num := -1;
        END;
        IF v_num < 0 OR v_num > c_max[i] THEN
            RETURN _reject(p_topic, p_payload_b64, v_text, 'out_of_range',
                           replace(c_paths[i], ',', '.'), p_now);
        END IF;
        -- round() avoids a float underflow error on values like 1e-400
        v_m := v_m || round(v_num, 9)::double precision;
    END LOOP;

    -- v_m: 1-3 voltages, 4-6 currents, 7 power, 8 energy

    -- 2. One message at a time per meter ------------------------------------------
    PERFORM _lock_meter(v_meter);

    -- 3. Store (idempotent) --------------------------------------------------------
    INSERT INTO meter_readings (ts, meter_id, received_at,
                                v_l1, v_l2, v_l3, i_l1, i_l2, i_l3, p_kw, energy_kwh)
    VALUES (v_ts, v_meter, p_now,
            v_m[1], v_m[2], v_m[3], v_m[4], v_m[5], v_m[6], v_m[7], v_m[8])
    ON CONFLICT (meter_id, ts) DO NOTHING;

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows = 0 THEN
        RETURN jsonb_build_object('status', 'duplicate', 'reason', NULL, 'events', v_events);
    END IF;

    -- 4. Out-of-order samples are stored but never drive detection. They still
    -- prove the meter is talking (its clock may have stepped back) ----------------
    SELECT * INTO st FROM meter_state WHERE meter_id = v_meter;

    IF st.meter_id IS NOT NULL AND v_ts <= st.last_ts THEN
        UPDATE meter_readings SET baseline_eligible = false
        WHERE meter_id = v_meter AND ts = v_ts;
        UPDATE meter_state SET last_received_at = greatest(last_received_at, p_now)
        WHERE meter_id = v_meter;
        RETURN jsonb_build_object('status', 'late', 'reason', NULL, 'events', v_events);
    END IF;

    SELECT jsonb_object_agg(key, value) INTO c FROM app_config;
    v_timeout := make_interval(secs => (c ->> 'no_data_timeout_s')::double precision);
    v_recover_n := (c ->> 'recover_n')::integer;

    v_signature := concat_ws('|', v_m[1], v_m[2], v_m[3], v_m[4], v_m[5], v_m[6], v_m[7], v_m[8]);

    -- 5. After a silence, old streaks and repeat counts no longer mean anything ----
    IF st.meter_id IS NOT NULL AND p_now - st.last_received_at > v_timeout THEN
        UPDATE detector_state SET bad_streak = 0, good_streak = 0, first_bad_ts = NULL
        WHERE meter_id = v_meter AND (bad_streak <> 0 OR good_streak <> 0);
        v_identical := 1;
    ELSIF st.signature = v_signature THEN
        v_identical := st.identical_count + 1;
    ELSE
        v_identical := 1;
    END IF;

    -- 6. Meter state ---------------------------------------------------------------
    INSERT INTO meter_state AS s (meter_id, last_ts, last_received_at, signature, identical_count)
    VALUES (v_meter, v_ts, p_now, v_signature, v_identical)
    ON CONFLICT (meter_id) DO UPDATE
    SET last_ts = EXCLUDED.last_ts,
        last_received_at = greatest(s.last_received_at, EXCLUDED.last_received_at),
        signature = EXCLUDED.signature,
        identical_count = EXCLUDED.identical_count;

    -- 7. and 8. Detection with suppression (design 4.2 and 4.3) --------------------
    SELECT coalesce(array_agg(type), '{}'),
           max(baseline_mean)  FILTER (WHERE type = 'power_anomaly'),
           max(baseline_sigma) FILTER (WHERE type = 'power_anomaly')
    INTO v_open, v_pw_mean, v_pw_sigma
    FROM incidents WHERE meter_id = v_meter AND status = 'open';

    SELECT coalesce(array_agg(type), '{}') INTO v_dirty
    FROM detector_state WHERE meter_id = v_meter AND (bad_streak <> 0 OR good_streak <> 0);

    v_values := _reading_values(v_ts, v_m[1], v_m[2], v_m[3], v_m[4], v_m[5], v_m[6], v_m[7], v_m[8]);
    v_min_v := least(v_m[1], v_m[2], v_m[3]);
    v_max_v := greatest(v_m[1], v_m[2], v_m[3]);
    v_phase_bad := v_min_v < (c ->> 'phase_loss_v')::double precision;
    v_volt_bad := v_min_v < (c ->> 'v_min')::double precision
                  OR v_max_v > (c ->> 'v_max')::double precision;
    -- Stale (frozen) data is not evaluated, unless the supply is really dead.
    v_stale := v_identical >= (c ->> 'frozen_n')::integer;

    -- no_data: every accepted in-order sample is a good one
    IF 'no_data' = ANY (v_open) THEN
        v_event := _apply_detector(v_meter, 'no_data', false, true, 1, v_recover_n,
                                   v_ts, v_values, NULL, NULL, p_now);
        IF v_event IS NOT NULL THEN v_events := v_events || v_event; END IF;
    END IF;

    -- phase_loss
    IF v_phase_bad OR (NOT v_stale AND ('phase_loss' = ANY (v_open) OR 'phase_loss' = ANY (v_dirty))) THEN
        v_good := v_min_v >= (c ->> 'v_min')::double precision;
        v_event := _apply_detector(v_meter, 'phase_loss', v_phase_bad, v_good,
                                   (c ->> 'phase_open_n')::integer, v_recover_n,
                                   v_ts, v_values, NULL, NULL, p_now);
        IF v_event IS NOT NULL THEN v_events := v_events || v_event; END IF;
    END IF;

    -- voltage_out_of_range (suppressed by phase loss)
    IF NOT v_stale AND NOT v_phase_bad AND NOT ('phase_loss' = ANY (v_open))
       AND (v_volt_bad OR 'voltage_out_of_range' = ANY (v_open) OR 'voltage_out_of_range' = ANY (v_dirty)) THEN
        v_good := v_min_v >= (c ->> 'v_recover_min')::double precision
                  AND v_max_v <= (c ->> 'v_recover_max')::double precision;
        v_event := _apply_detector(v_meter, 'voltage_out_of_range', v_volt_bad, v_good,
                                   (c ->> 'voltage_open_n')::integer, v_recover_n,
                                   v_ts, v_values, NULL, NULL, p_now);
        IF v_event IS NOT NULL THEN v_events := v_events || v_event; END IF;
    END IF;

    -- power_anomaly (suppressed by phase loss and voltage anomalies)
    IF NOT v_stale AND NOT v_phase_bad AND NOT v_volt_bad
       AND NOT ('phase_loss' = ANY (v_open))
       AND NOT ('voltage_out_of_range' = ANY (v_open)) THEN
        IF 'power_anomaly' = ANY (v_open) THEN
            -- recovery is judged against the baseline snapshot taken at opening
            v_avg := v_pw_mean;
            v_std := v_pw_sigma;
        ELSE
            SELECT count(*), avg(p_kw), stddev_samp(p_kw) INTO v_n, v_avg, v_std
            FROM meter_readings
            WHERE meter_id = v_meter
              AND ts >= v_ts - make_interval(mins => (c ->> 'power_window_min')::integer)
              AND ts < v_ts
              AND baseline_eligible;

            IF v_n < (c ->> 'power_min_samples')::integer THEN
                v_avg := NULL;   -- warm-up: detector does not run
            ELSE
                v_std := greatest(coalesce(v_std, 0),
                                  (c ->> 'power_sigma_floor_pct')::double precision * v_avg,
                                  (c ->> 'power_sigma_floor_kw')::double precision);
            END IF;
        END IF;

        IF v_avg IS NOT NULL THEN
            v_dev := abs(v_m[7] - v_avg);
            v_power_bad := v_dev > (c ->> 'power_z_open')::double precision * v_std
                           AND v_dev > (c ->> 'power_pct_open')::double precision * v_avg;
            v_good := v_dev <= greatest((c ->> 'power_z_recover')::double precision * v_std,
                                        (c ->> 'power_pct_recover')::double precision * v_avg);
            IF v_power_bad OR 'power_anomaly' = ANY (v_open) OR 'power_anomaly' = ANY (v_dirty) THEN
                v_event := _apply_detector(v_meter, 'power_anomaly', v_power_bad, v_good,
                                           (c ->> 'power_open_n')::integer, v_recover_n,
                                           v_ts, v_values, v_avg, v_std, p_now);
                IF v_event IS NOT NULL THEN v_events := v_events || v_event; END IF;
            END IF;
        END IF;
    END IF;

    -- frozen_meter (skipped when a frozen sample shows a dead phase)
    IF NOT (v_stale AND v_phase_bad)
       AND (v_stale OR 'frozen_meter' = ANY (v_open) OR 'frozen_meter' = ANY (v_dirty)) THEN
        -- the opening streak is identical_count itself, hence open_n = 1
        v_event := _apply_detector(v_meter, 'frozen_meter', v_stale, v_identical = 1,
                                   1, v_recover_n, v_ts, v_values, NULL, NULL, p_now);
        IF v_event IS NOT NULL THEN v_events := v_events || v_event; END IF;
    END IF;

    -- 9. Keep anomalous samples out of the power baseline --------------------------
    v_bad := v_phase_bad OR v_volt_bad OR v_power_bad OR v_stale;
    v_eligible := NOT v_bad
                  AND NOT EXISTS (SELECT 1 FROM incidents
                                  WHERE meter_id = v_meter AND status = 'open' AND type <> 'no_data');
    IF NOT v_eligible THEN
        UPDATE meter_readings SET baseline_eligible = false
        WHERE meter_id = v_meter AND ts = v_ts;
    END IF;

    RETURN jsonb_build_object('status', 'accepted', 'reason', NULL, 'events', v_events);
END;
$$;

-- -----------------------------------------------------------------------------
-- Missing data (called every 15 s)
-- -----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION check_missing_data(p_now timestamptz DEFAULT clock_timestamp())
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_timeout  interval;
    v_gap      interval;
    v_hb       monitor_heartbeat%ROWTYPE;
    v_resumed  boolean := false;
    v_meter    text;
    st         meter_state%ROWTYPE;
    r          meter_readings%ROWTYPE;
    v_incident bigint;
    v_notif    bigint;
    v_events   jsonb := '[]'::jsonb;
    v_startup  interval;
    v_down     boolean;
BEGIN
    SELECT make_interval(secs => value::double precision) INTO v_timeout
    FROM app_config WHERE key = 'no_data_timeout_s';
    SELECT make_interval(secs => value::double precision) INTO v_startup
    FROM app_config WHERE key = 'fleet_startup_grace_s';
    SELECT make_interval(secs => value::double precision) INTO v_gap
    FROM app_config WHERE key = 'monitor_gap_s';

    -- the row lock also serialises overlapping checker runs
    INSERT INTO monitor_heartbeat (name) VALUES ('missing_data') ON CONFLICT (name) DO NOTHING;
    SELECT * INTO v_hb FROM monitor_heartbeat WHERE name = 'missing_data' FOR UPDATE;

    IF v_hb.last_run_at IS NULL OR p_now - v_hb.last_run_at > v_gap THEN
        v_hb.resumed_at := p_now;   -- monitoring was down: fresh grace period
        v_resumed := true;
    END IF;

    UPDATE monitor_heartbeat SET last_run_at = p_now, resumed_at = v_hb.resumed_at
    WHERE name = 'missing_data';

    FOR v_meter IN
        SELECT s.meter_id
        FROM meter_state s
        JOIN meters m USING (meter_id)
        WHERE m.active
          AND p_now - greatest(s.last_received_at, v_hb.resumed_at) > v_timeout
          AND NOT EXISTS (SELECT 1 FROM incidents i
                          WHERE i.meter_id = s.meter_id AND i.type = 'no_data' AND i.status = 'open')
        ORDER BY s.meter_id
    LOOP
        PERFORM _lock_meter(v_meter);

        -- re-check: a message may have arrived while waiting for the lock
        SELECT * INTO st FROM meter_state WHERE meter_id = v_meter;
        CONTINUE WHEN p_now - greatest(st.last_received_at, v_hb.resumed_at) <= v_timeout;

        SELECT * INTO r FROM meter_readings WHERE meter_id = v_meter ORDER BY ts DESC LIMIT 1;

        v_incident := NULL;
        INSERT INTO incidents (meter_id, type, started_at, detected_at, open_values)
        VALUES (v_meter, 'no_data', st.last_received_at, p_now,
                CASE WHEN r.meter_id IS NOT NULL THEN
                    _reading_values(r.ts, r.v_l1, r.v_l2, r.v_l3, r.i_l1, r.i_l2, r.i_l3,
                                    r.p_kw, r.energy_kwh)
                END)
        ON CONFLICT (meter_id, type) WHERE status = 'open' DO NOTHING
        RETURNING id INTO v_incident;

        CONTINUE WHEN v_incident IS NULL;

        UPDATE detector_state SET bad_streak = 0, good_streak = 0, first_bad_ts = NULL
        WHERE meter_id = v_meter AND type = 'no_data';

        INSERT INTO notifications (incident_id, kind, next_attempt_at, created_at)
        VALUES (v_incident, 'alert', p_now, p_now)
        RETURNING id INTO v_notif;

        v_events := v_events || jsonb_build_object(
            'notification_id', v_notif, 'incident_id', v_incident,
            'kind', 'alert', 'meter_id', v_meter, 'type', 'no_data');
    END LOOP;

    -- Fleet watchdog: not one active meter (never-seen ones included) has been
    -- heard for the timeout. That points at ingestion, not at the meters.
    v_down := coalesce(p_now - v_hb.resumed_at
                       > greatest(v_timeout, coalesce(v_startup, INTERVAL '180 seconds')), false)
              AND EXISTS (SELECT 1 FROM meters WHERE active)
              AND NOT EXISTS (SELECT 1 FROM meters m JOIN meter_state s USING (meter_id)
                              WHERE m.active AND p_now - s.last_received_at <= v_timeout);

    RETURN jsonb_build_object('resumed', v_resumed, 'events', v_events, 'ingestion_down', v_down);
END;
$$;

-- -----------------------------------------------------------------------------
-- Notification outbox
-- -----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION claim_notification(p_now timestamptz DEFAULT clock_timestamp())
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_id     bigint;
    v_result jsonb;
BEGIN
    -- A lease that ran out is a failed attempt (the run hung or died): it counts,
    -- backs off and can escalate like any other failure. The old claim token
    -- stays, so a late success of that run can still be recorded.
    WITH expired AS (
        SELECT id FROM notifications
        WHERE status = 'sending' AND claimed_at < p_now - INTERVAL '120 seconds'
        FOR UPDATE SKIP LOCKED
    )
    UPDATE notifications n
    SET status = 'pending',
        attempts = n.attempts + 1,
        claimed_at = NULL,
        next_attempt_at = p_now + make_interval(secs => least(15 * power(2, least(n.attempts, 10)), 600)),
        last_error = 'send lease expired'
    FROM expired
    WHERE n.id = expired.id;

    SELECT n.id INTO v_id
    FROM notifications n
    WHERE n.status = 'pending' AND n.next_attempt_at <= p_now
      -- a recovery never overtakes its alert
      AND (n.kind = 'alert'
           OR EXISTS (SELECT 1 FROM notifications a
                      WHERE a.incident_id = n.incident_id AND a.kind = 'alert' AND a.status = 'sent'))
    ORDER BY n.next_attempt_at, n.id
    LIMIT 1
    FOR UPDATE OF n SKIP LOCKED;

    IF v_id IS NULL THEN
        RETURN jsonb_build_object('notification', NULL);
    END IF;

    UPDATE notifications
    SET status = 'sending', claimed_at = p_now, claim_token = gen_random_uuid()
    WHERE id = v_id;

    SELECT jsonb_build_object('notification', jsonb_build_object(
               'id', n.id,
               'kind', n.kind,
               'attempts', n.attempts,
               'claim_token', n.claim_token,
               'incident', to_jsonb(i),
               'line_name', m.line_name,
               'grafana_url', (SELECT value FROM app_config WHERE key = 'grafana_url')))
    INTO v_result
    FROM notifications n
    JOIN incidents i ON i.id = n.incident_id
    JOIN meters m ON m.meter_id = i.meter_id
    WHERE n.id = v_id;

    RETURN v_result;
END;
$$;

-- signatures without p_token (older installations)
DROP FUNCTION IF EXISTS mark_notification_sent(bigint, text, timestamptz);
DROP FUNCTION IF EXISTS mark_notification_failed(bigint, text, timestamptz);

-- With a token: accepted as long as nobody else has claimed the row since, even
-- if the lease expired meanwhile (the message was delivered, do not resend it).
CREATE OR REPLACE FUNCTION mark_notification_sent(
    p_id bigint,
    p_message_id text,
    p_now timestamptz DEFAULT clock_timestamp(),
    p_token uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    UPDATE notifications
    SET status = 'sent', sent_at = p_now, telegram_message_id = p_message_id, last_error = NULL
    WHERE id = p_id
      AND CASE WHEN p_token IS NULL THEN status = 'sending'
               ELSE status <> 'sent' AND claim_token = p_token END;
    RETURN jsonb_build_object('ok', FOUND);
END;
$$;

-- A stale run (token no longer current, or lease already counted) changes nothing.
CREATE OR REPLACE FUNCTION mark_notification_failed(
    p_id bigint,
    p_error text,
    p_now timestamptz DEFAULT clock_timestamp(),
    p_token uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_attempts integer;
    v_incident bigint;
BEGIN
    UPDATE notifications
    SET status = 'pending',
        attempts = attempts + 1,
        claimed_at = NULL,
        -- 15 s, 30 s, 60 s, ... capped at 10 minutes
        next_attempt_at = p_now + make_interval(secs => least(15 * power(2, least(attempts, 10)), 600)),
        -- an HTTP error text can contain the bot token or other secrets
        last_error = left(mask_secrets(left(p_error, 5000)), 500)
    WHERE id = p_id AND status = 'sending' AND (p_token IS NULL OR claim_token = p_token)
    RETURNING attempts, incident_id INTO v_attempts, v_incident;

    RETURN jsonb_build_object('attempts', v_attempts,
                              'escalate', coalesce(v_attempts = 5, false),
                              'incident_id', v_incident);
END;
$$;

-- Incidents whose alert or recovery has failed 5 times and was not escalated
-- yet. The marker is stored, so a run that dies before escalating loses nothing:
-- the next run picks it up.
CREATE OR REPLACE FUNCTION claim_escalations(p_now timestamptz DEFAULT clock_timestamp())
RETURNS jsonb LANGUAGE sql AS $$
    WITH due AS (
        SELECT id FROM notifications
        WHERE status <> 'sent' AND attempts >= 5 AND escalated_at IS NULL
        FOR UPDATE SKIP LOCKED
    ), marked AS (
        UPDATE notifications n SET escalated_at = p_now
        FROM due WHERE n.id = due.id
        RETURNING n.incident_id
    )
    SELECT jsonb_build_object('incidents',
               coalesce(jsonb_agg(DISTINCT incident_id ORDER BY incident_id), '[]'::jsonb))
    FROM marked;
$$;

-- -----------------------------------------------------------------------------
-- AI analysis
-- -----------------------------------------------------------------------------

-- Times go to the model in site time, the same as the "Started" line of the alert.
CREATE OR REPLACE FUNCTION get_incident_context(p_incident_id bigint)
RETURNS jsonb LANGUAGE plpgsql STABLE SET timezone = 'Europe/Warsaw' AS $$
DECLARE
    inc       incidents%ROWTYPE;
    v_line    text;
    c         jsonb;
    v_buckets jsonb;
BEGIN
    SELECT jsonb_object_agg(key, value) INTO c FROM app_config;
    SELECT * INTO inc FROM incidents WHERE id = p_incident_id;

    IF inc.id IS NULL THEN
        RETURN jsonb_build_object('incident_id', p_incident_id, 'found', false, 'ai_enabled', false);
    END IF;

    SELECT line_name INTO v_line FROM meters WHERE meter_id = inc.meter_id;

    SELECT coalesce(jsonb_agg(to_jsonb(b) ORDER BY b.minute), '[]'::jsonb) INTO v_buckets
    FROM (
        SELECT time_bucket(INTERVAL '1 minute', ts) AS minute,
               round(avg(v_l1)::numeric, 1) AS v_l1_avg,
               round(min(v_l1)::numeric, 1) AS v_l1_min,
               round(max(v_l1)::numeric, 1) AS v_l1_max,
               round(avg(v_l2)::numeric, 1) AS v_l2_avg,
               round(min(v_l2)::numeric, 1) AS v_l2_min,
               round(max(v_l2)::numeric, 1) AS v_l2_max,
               round(avg(v_l3)::numeric, 1) AS v_l3_avg,
               round(min(v_l3)::numeric, 1) AS v_l3_min,
               round(max(v_l3)::numeric, 1) AS v_l3_max,
               round(avg(p_kw)::numeric, 2) AS p_kw_avg,
               round(min(p_kw)::numeric, 2) AS p_kw_min,
               round(max(p_kw)::numeric, 2) AS p_kw_max,
               round(avg((i_l1 + i_l2 + i_l3) / 3)::numeric, 1) AS current_a_avg,
               count(*) AS samples
        FROM meter_readings
        WHERE meter_id = inc.meter_id
          AND ts > inc.detected_at - INTERVAL '30 minutes'
          AND ts <= inc.detected_at
        GROUP BY 1
    ) AS b;

    RETURN jsonb_build_object(
        'incident_id', inc.id,
        'found', true,
        'meter_id', inc.meter_id,
        'line_name', v_line,
        'type', inc.type,
        'started_at', inc.started_at,
        'values_at_detection', inc.open_values - 'ts',
        'baseline_mean_kw', round(inc.baseline_mean::numeric, 2),
        'baseline_sigma_kw', round(inc.baseline_sigma::numeric, 2),
        'limits', jsonb_build_object(
            'voltage_min_v', (c ->> 'v_min')::numeric,
            'voltage_max_v', (c ->> 'v_max')::numeric,
            'phase_loss_v', (c ->> 'phase_loss_v')::numeric,
            'frozen_identical_readings', (c ->> 'frozen_n')::integer,
            'no_data_timeout_s', (c ->> 'no_data_timeout_s')::integer),
        'last_30_minutes', v_buckets,
        'ai_enabled', coalesce(c ->> 'ai_enabled', 'false') = 'true');
END;
$$;

CREATE OR REPLACE FUNCTION save_ai_result(
    p_incident_id bigint,
    p_status text,
    p_severity text DEFAULT NULL,
    p_cause text DEFAULT NULL,
    p_recommendation text DEFAULT NULL,
    p_model text DEFAULT NULL,
    p_http_status integer DEFAULT NULL,
    p_in_tokens integer DEFAULT NULL,
    p_out_tokens integer DEFAULT NULL,
    p_latency_ms integer DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_status text := coalesce(p_status, 'error');
    v_found  boolean;
BEGIN
    IF v_status NOT IN ('ok', 'invalid', 'error', 'disabled') THEN
        v_status := 'error';
    END IF;
    IF v_status = 'ok' AND (p_severity IS NULL OR p_severity NOT IN ('low', 'medium', 'high')
                            OR coalesce(p_cause, '') = '' OR coalesce(p_recommendation, '') = '') THEN
        v_status := 'invalid';
    END IF;

    UPDATE incidents
    SET ai_status      = v_status,
        severity       = CASE WHEN v_status = 'ok' THEN p_severity END,
        probable_cause = CASE WHEN v_status = 'ok' THEN left(p_cause, 500) END,
        recommendation = CASE WHEN v_status = 'ok' THEN left(p_recommendation, 500) END
    WHERE id = p_incident_id;
    v_found := FOUND;

    IF v_found AND v_status <> 'disabled' THEN   -- no call was made when disabled
        INSERT INTO ai_calls (incident_id, model, http_status, result,
                              input_tokens, output_tokens, latency_ms)
        VALUES (p_incident_id, p_model, p_http_status, v_status,
                p_in_tokens, p_out_tokens, p_latency_ms);
    END IF;

    RETURN jsonb_build_object('ok', v_found);
END;
$$;

-- Manual close (for example after a permanent, legitimate load change).
CREATE OR REPLACE FUNCTION close_incident(
    p_incident_id bigint,
    p_now timestamptz DEFAULT clock_timestamp())
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_meter text;
    v_type  text;
BEGIN
    SELECT meter_id INTO v_meter FROM incidents WHERE id = p_incident_id;
    IF v_meter IS NULL THEN
        RETURN jsonb_build_object('ok', false);
    END IF;

    PERFORM _lock_meter(v_meter);

    UPDATE incidents
    SET status = 'resolved', resolution = 'manual', resolved_at = greatest(p_now, started_at)
    WHERE id = p_incident_id AND status = 'open'
    RETURNING type INTO v_type;

    IF v_type IS NULL THEN
        RETURN jsonb_build_object('ok', false);
    END IF;

    UPDATE detector_state SET bad_streak = 0, good_streak = 0, first_bad_ts = NULL
    WHERE meter_id = v_meter AND type = v_type;

    -- Forget the old load level, otherwise the new one reopens the incident at once.
    -- The power detector warms up again on the following samples.
    IF v_type = 'power_anomaly' THEN
        UPDATE meter_readings SET baseline_eligible = false
        WHERE meter_id = v_meter
          AND baseline_eligible
          AND ts > p_now - (SELECT make_interval(mins => value::integer)
                            FROM app_config WHERE key = 'power_window_min');
    END IF;

    RETURN jsonb_build_object('ok', true);
END;
$$;

-- -----------------------------------------------------------------------------
-- Error handler support
-- -----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION register_error(
    p_workflow text,
    p_node text,
    p_message text,
    p_execution_id text DEFAULT NULL,
    p_source text DEFAULT 'execution',
    p_environment text DEFAULT NULL,
    p_now timestamptz DEFAULT clock_timestamp())
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_workflow    text := coalesce(nullif(p_workflow, ''), 'unknown');
    v_node        text := coalesce(nullif(p_node, ''), 'unknown');
    v_message     text := left(coalesce(nullif(p_message, ''), 'unknown'), 500);
    v_fingerprint text;
    v_error_id    bigint;
    v_window_id   bigint;
    v_minutes     double precision;
    v_action      text;
BEGIN
    -- variable parts (UUIDs, long numbers) must not defeat deduplication
    v_fingerprint := md5(v_workflow || '|' || v_node || '|' || left(
        regexp_replace(
            regexp_replace(v_message,
                '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}',
                '#', 'g'),
            '\d{4,}', '#', 'g'),
        120));

    PERFORM pg_advisory_xact_lock(hashtextextended('error:' || v_fingerprint, 0));

    INSERT INTO error_log (ts, workflow_name, node_name, error_message, execution_id,
                           fingerprint, source, environment)
    VALUES (p_now, v_workflow, v_node, v_message, nullif(p_execution_id, ''),
            v_fingerprint,
            CASE WHEN p_source = 'trigger' THEN 'trigger' ELSE 'execution' END,
            p_environment)
    RETURNING id INTO v_error_id;

    SELECT id INTO v_window_id
    FROM error_windows
    WHERE fingerprint = v_fingerprint AND window_end > p_now AND NOT released
    ORDER BY window_end DESC
    LIMIT 1;

    IF v_window_id IS NOT NULL THEN
        UPDATE error_windows SET occurrences = occurrences + 1, last_error_id = v_error_id
        WHERE id = v_window_id;
        v_action := 'suppress';
    ELSE
        SELECT value::double precision INTO v_minutes FROM app_config WHERE key = 'error_window_min';
        INSERT INTO error_windows (fingerprint, window_start, window_end, last_error_id)
        VALUES (v_fingerprint, p_now,
                p_now + make_interval(secs => coalesce(v_minutes, 15) * 60), v_error_id)
        RETURNING id INTO v_window_id;
        v_action := 'notify';
    END IF;

    RETURN jsonb_build_object('action', v_action, 'error_id', v_error_id,
                              'window_id', v_window_id, 'fingerprint', v_fingerprint);
END;
$$;

CREATE OR REPLACE FUNCTION mark_error_notified(p_error_id bigint, p_window_id bigint, p_channel text)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    UPDATE error_log SET notified = true, channel = p_channel WHERE id = p_error_id;
    RETURN jsonb_build_object('ok', FOUND);
END;
$$;

CREATE OR REPLACE FUNCTION release_error_window(p_window_id bigint)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    UPDATE error_windows SET released = true WHERE id = p_window_id;
    RETURN jsonb_build_object('ok', FOUND);
END;
$$;

CREATE OR REPLACE FUNCTION claim_error_summaries(p_now timestamptz DEFAULT clock_timestamp())
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_summaries jsonb;
BEGIN
    WITH due AS (
        -- released windows too: their repeats were counted but never announced
        SELECT id FROM error_windows
        WHERE window_end <= p_now
          AND occurrences > 1
          AND summary_sent_at IS NULL
          AND (summary_claimed_at IS NULL OR summary_claimed_at <= p_now - INTERVAL '5 minutes')
        ORDER BY id
        FOR UPDATE SKIP LOCKED
    ), claimed AS (
        UPDATE error_windows w SET summary_claimed_at = p_now
        FROM due WHERE w.id = due.id
        RETURNING w.*
    )
    SELECT coalesce(jsonb_agg(jsonb_build_object(
               'window_id', c.id,
               'workflow_name', e.workflow_name,
               'node_name', e.node_name,
               'error_message', e.error_message,
               'occurrences', c.occurrences,
               'window_start', c.window_start,
               'window_end', c.window_end,
               'last_execution_id', e.execution_id) ORDER BY c.id), '[]'::jsonb)
    INTO v_summaries
    FROM claimed c
    LEFT JOIN error_log e ON e.id = c.last_error_id;

    RETURN jsonb_build_object('summaries', v_summaries);
END;
$$;

CREATE OR REPLACE FUNCTION mark_summary_sent(
    p_window_id bigint,
    p_channel text,
    p_now timestamptz DEFAULT clock_timestamp())
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    UPDATE error_windows SET summary_sent_at = p_now, summary_channel = p_channel
    WHERE id = p_window_id AND summary_sent_at IS NULL;
    RETURN jsonb_build_object('ok', FOUND);
END;
$$;

CREATE OR REPLACE FUNCTION get_error_digest(
    p_hours integer DEFAULT 24,
    p_now timestamptz DEFAULT clock_timestamp())
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH recent AS (
        SELECT * FROM error_log
        WHERE ts > p_now - make_interval(hours => p_hours) AND ts <= p_now
    )
    SELECT jsonb_build_object(
        'total', (SELECT count(*) FROM recent),
        'by_workflow', (SELECT coalesce(jsonb_agg(to_jsonb(w) ORDER BY w.count DESC, w.workflow_name), '[]'::jsonb)
                        FROM (SELECT workflow_name, count(*) AS count
                              FROM recent GROUP BY workflow_name) w),
        'top', (SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY t.count DESC, t.fingerprint), '[]'::jsonb)
                FROM (SELECT fingerprint,
                             max(workflow_name) AS workflow_name,
                             max(node_name) AS node_name,
                             max(error_message) AS error_message,
                             count(*) AS count
                      FROM recent GROUP BY fingerprint
                      ORDER BY count(*) DESC, fingerprint LIMIT 3) t));
$$;

-- -----------------------------------------------------------------------------
-- Continuous aggregates
-- -----------------------------------------------------------------------------

CREATE MATERIALIZED VIEW IF NOT EXISTS readings_1m
WITH (timescaledb.continuous, timescaledb.materialized_only = false) AS
SELECT time_bucket(INTERVAL '1 minute', ts) AS bucket,
       meter_id,
       avg(v_l1) AS v_l1_avg, min(v_l1) AS v_l1_min, max(v_l1) AS v_l1_max,
       avg(v_l2) AS v_l2_avg, min(v_l2) AS v_l2_min, max(v_l2) AS v_l2_max,
       avg(v_l3) AS v_l3_avg, min(v_l3) AS v_l3_min, max(v_l3) AS v_l3_max,
       avg(p_kw) AS p_kw_avg, min(p_kw) AS p_kw_min, max(p_kw) AS p_kw_max,
       avg(i_l1) AS i_l1_avg, avg(i_l2) AS i_l2_avg, avg(i_l3) AS i_l3_avg,
       first(energy_kwh, ts) AS energy_first,
       last(energy_kwh, ts) AS energy_last,
       count(*) AS samples
FROM meter_readings
GROUP BY 1, 2
WITH NO DATA;

CREATE MATERIALIZED VIEW IF NOT EXISTS readings_1h
WITH (timescaledb.continuous, timescaledb.materialized_only = false) AS
SELECT time_bucket(INTERVAL '1 hour', bucket) AS bucket,
       meter_id,
       -- averages are weighted by the number of raw samples
       sum(v_l1_avg * samples) / sum(samples) AS v_l1_avg, min(v_l1_min) AS v_l1_min, max(v_l1_max) AS v_l1_max,
       sum(v_l2_avg * samples) / sum(samples) AS v_l2_avg, min(v_l2_min) AS v_l2_min, max(v_l2_max) AS v_l2_max,
       sum(v_l3_avg * samples) / sum(samples) AS v_l3_avg, min(v_l3_min) AS v_l3_min, max(v_l3_max) AS v_l3_max,
       sum(p_kw_avg * samples) / sum(samples) AS p_kw_avg, min(p_kw_min) AS p_kw_min, max(p_kw_max) AS p_kw_max,
       sum(i_l1_avg * samples) / sum(samples) AS i_l1_avg,
       sum(i_l2_avg * samples) / sum(samples) AS i_l2_avg,
       sum(i_l3_avg * samples) / sum(samples) AS i_l3_avg,
       first(energy_first, bucket) AS energy_first,
       last(energy_last, bucket) AS energy_last,
       sum(samples) AS samples
FROM readings_1m
GROUP BY 1, 2
WITH NO DATA;

-- Refresh windows stay well inside the retention of their source, so dropped
-- raw chunks never erase aggregated history. They cover the 24 h of lateness
-- that ingest_message accepts.
SELECT add_continuous_aggregate_policy('readings_1m',
    start_offset => INTERVAL '2 days', end_offset => INTERVAL '1 minute',
    schedule_interval => INTERVAL '1 minute', if_not_exists => TRUE);
SELECT add_continuous_aggregate_policy('readings_1h',
    start_offset => INTERVAL '3 days', end_offset => INTERVAL '1 hour',
    schedule_interval => INTERVAL '15 minutes', if_not_exists => TRUE);

SELECT add_retention_policy('meter_readings', INTERVAL '7 days', if_not_exists => TRUE);
SELECT add_retention_policy('readings_1m', INTERVAL '30 days', if_not_exists => TRUE);
SELECT add_retention_policy('readings_1h', INTERVAL '365 days', if_not_exists => TRUE);

CREATE OR REPLACE PROCEDURE purge_rejected_messages(job_id integer, config jsonb)
LANGUAGE sql AS $$
    DELETE FROM rejected_messages WHERE received_at < now() - INTERVAL '30 days';
$$;

SELECT add_job('purge_rejected_messages', INTERVAL '1 day')
WHERE NOT EXISTS (SELECT 1 FROM timescaledb_information.jobs
                  WHERE proc_name = 'purge_rejected_messages');

-- -----------------------------------------------------------------------------
-- Daily report (kWh per line from the hourly aggregate, day in Europe/Warsaw)
-- -----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION get_daily_report(p_date date)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH bounds AS (
        SELECT p_date::timestamp AT TIME ZONE 'Europe/Warsaw'       AS day_start,
               (p_date + 1)::timestamp AT TIME ZONE 'Europe/Warsaw' AS day_end
    ), energy AS (
        SELECT h.meter_id,
               last(h.energy_last, h.bucket) - first(h.energy_first, h.bucket) AS kwh
        FROM readings_1h h, bounds b
        WHERE h.bucket >= b.day_start AND h.bucket < b.day_end
        GROUP BY h.meter_id
    ), day_incidents AS (
        SELECT i.* FROM incidents i, bounds b
        WHERE i.started_at >= b.day_start AND i.started_at < b.day_end
    )
    SELECT jsonb_build_object(
        'date', p_date,
        'lines', (SELECT coalesce(jsonb_agg(jsonb_build_object(
                             'meter_id', e.meter_id, 'line_name', m.line_name,
                             'kwh', round(e.kwh::numeric, 1)) ORDER BY e.meter_id), '[]'::jsonb)
                  FROM energy e JOIN meters m USING (meter_id)),
        'incidents_by_type', (SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY t.count DESC, t.type), '[]'::jsonb)
                              FROM (SELECT type, count(*) AS count FROM day_incidents GROUP BY type) t),
        'top_meters', (SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY t.count DESC, t.meter_id), '[]'::jsonb)
                       FROM (SELECT d.meter_id, m.line_name, count(*) AS count
                             FROM day_incidents d JOIN meters m USING (meter_id)
                             GROUP BY d.meter_id, m.line_name
                             ORDER BY count(*) DESC, d.meter_id LIMIT 3) t));
$$;

-- -----------------------------------------------------------------------------
-- Privileges
-- -----------------------------------------------------------------------------

-- PostgreSQL grants EXECUTE on new functions to everyone; take that back for
-- the application's own routines (extension functions are left alone).
DO $$
DECLARE
    f regprocedure;
BEGIN
    FOR f IN
        SELECT p.oid::regprocedure
        FROM pg_proc p
        WHERE p.pronamespace = 'public'::regnamespace
          AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
    LOOP
        EXECUTE format('REVOKE ALL ON ROUTINE %s FROM PUBLIC', f);
        EXECUTE format('GRANT EXECUTE ON ROUTINE %s TO smm_app', f);
    END LOOP;
END;
$$;

-- Anonymous dashboard viewers send their own SQL as smm_grafana_ro. Without
-- these, that role cannot take advisory locks (which would stall ingestion) or
-- create and write large objects. Applies to this database only.
DO $$
DECLARE
    f regprocedure;
BEGIN
    FOR f IN
        SELECT p.oid::regprocedure
        FROM pg_proc p
        WHERE p.pronamespace = 'pg_catalog'::regnamespace
          AND (p.proname LIKE 'pg\_advisory%' OR p.proname LIKE 'pg\_try\_advisory%'
               OR p.proname IN ('lo_creat', 'lo_create', 'lo_from_bytea', 'lo_put', 'lowrite',
                                'lo_truncate', 'lo_truncate64', 'lo_unlink'))
    LOOP
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC', f);
    END LOOP;
END;
$$;
-- the only one the application itself calls (_lock_meter, register_error)
GRANT EXECUTE ON FUNCTION pg_catalog.pg_advisory_xact_lock(bigint) TO smm_app;

GRANT USAGE ON SCHEMA public TO smm_app, smm_grafana_ro;

-- used by the workflows, db-config and the test harness
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO smm_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO smm_app;

-- Anonymous dashboard viewers can send their own SQL through the datasource,
-- so Grafana only sees what the dashboard needs.
GRANT SELECT ON meters, meter_readings, meter_state, incidents, rejected_messages,
                readings_1m, readings_1h
    TO smm_grafana_ro;
