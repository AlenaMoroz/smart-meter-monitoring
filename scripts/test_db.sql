-- =============================================================================
-- SQL tests for db/init.sql (design section 4.6 and check A1, A4).
--
-- Run as a superuser against a FRESH, THROWAWAY database that has db/init.sql applied:
--     psql -U postgres -d smm_metering -f test_db.sql
-- The script refuses to run when the database already holds data.
-- Time is controlled through the p_now argument of the functions.
-- Concurrency tests use dblink over the server's local socket (trust auth).
-- =============================================================================

\set ON_ERROR_STOP on
\set QUIET on
\pset pager off
SET client_min_messages = notice;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM meter_readings) OR EXISTS (SELECT 1 FROM incidents)
       OR EXISTS (SELECT 1 FROM error_log) OR EXISTS (SELECT 1 FROM rejected_messages) THEN
        RAISE EXCEPTION 'test_db.sql needs an empty throwaway database';
    END IF;
END;
$$;

CREATE EXTENSION IF NOT EXISTS dblink;
CREATE SCHEMA testkit;

CREATE TABLE testkit.results (n serial, name text);
CREATE TABLE testkit.clock (t0 timestamptz);
INSERT INTO testkit.clock VALUES (date_trunc('minute', now()) - INTERVAL '6 hours');

CREATE FUNCTION testkit.t(p_offset_s double precision) RETURNS timestamptz LANGUAGE sql AS
$$ SELECT t0 + make_interval(secs => p_offset_s) FROM testkit.clock $$;

CREATE FUNCTION testkit.ok(p_cond boolean, p_name text, p_info text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF p_cond IS NOT TRUE THEN
        RAISE EXCEPTION 'FAIL: % %', p_name, coalesce('-> ' || p_info, '');
    END IF;
    INSERT INTO testkit.results (name) VALUES (p_name);
    RAISE NOTICE 'PASS: %', p_name;
END;
$$;

CREATE FUNCTION testkit.b64(p_text text) RETURNS text LANGUAGE sql AS
$$ SELECT replace(encode(convert_to(p_text, 'UTF8'), 'base64'), E'\n', '') $$;

CREATE FUNCTION testkit.doc(p_meter text, p_ts timestamptz,
    v1 numeric, v2 numeric, v3 numeric,
    i1 numeric, i2 numeric, i3 numeric,
    p numeric, e numeric) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object(
        'schema_version', 1,
        'meter_id', p_meter,
        'ts', to_char(p_ts AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
        'voltage_v', jsonb_build_object('l1', v1, 'l2', v2, 'l3', v3),
        'current_a', jsonb_build_object('l1', i1, 'l2', i2, 'l3', i3),
        'active_power_kw', p,
        'energy_kwh', e)
$$;

CREATE FUNCTION testkit.send_doc(p_meter text, p_doc jsonb, p_now timestamptz)
RETURNS jsonb LANGUAGE sql AS
$$ SELECT ingest_message('meters/' || p_meter || '/telemetry', testkit.b64(p_doc::text), p_now) $$;

-- Simulator-like sample number k. Anomaly names follow design 7.2.
CREATE FUNCTION testkit.sample(p_meter text, p_ts timestamptz, k integer, p_anomaly text DEFAULT 'none')
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v1 numeric := round((230 + 1.5 * sin(k * 1.7))::numeric, 2);
    v2 numeric := round((230 + 1.5 * sin(k * 2.9))::numeric, 2);
    v3 numeric := round((230 + 1.5 * sin(k * 0.7))::numeric, 2);
    p  numeric := round((40 + 0.5 * sin(k * 2.3))::numeric, 3);
    i1 numeric; i2 numeric; i3 numeric;
    e  numeric := 1000 + k * 0.0556;
BEGIN
    i1 := round(p * 1000 / (3 * 230 * 0.95) + (0.2 * sin(k * 1.1))::numeric, 3);
    i2 := round(p * 1000 / (3 * 230 * 0.95) + (0.2 * sin(k * 1.9))::numeric, 3);
    i3 := round(p * 1000 / (3 * 230 * 0.95) + (0.2 * sin(k * 3.1))::numeric, 3);
    IF p_anomaly = 'power_spike' THEN
        p := p * 2.2; i1 := i1 * 2.2; i2 := i2 * 2.2; i3 := i3 * 2.2;
    ELSIF p_anomaly = 'voltage_sag' THEN
        v1 := v1 * 0.85; v2 := v2 * 0.85; v3 := v3 * 0.85;
        i1 := round(i1 / 0.85, 3); i2 := round(i2 / 0.85, 3); i3 := round(i3 / 0.85, 3);
    ELSIF p_anomaly = 'phase_loss' THEN
        v2 := round((1 + sin(k))::numeric, 2); i2 := 0; p := p * 0.67;
    END IF;
    RETURN testkit.send_doc(p_meter,
        testkit.doc(p_meter, p_ts, v1, v2, v3, i1, i2, i3, p, e), p_ts + INTERVAL '200 ms');
END;
$$;

-- Fixed-value sample for boundary tests (currents vary with k, so never "frozen").
CREATE FUNCTION testkit.volt(p_meter text, p_ts timestamptz, k integer,
                             v1 numeric, v2 numeric DEFAULT 230, v3 numeric DEFAULT 230,
                             p numeric DEFAULT 40)
RETURNS text LANGUAGE sql AS $$
    SELECT coalesce(string_agg((e ->> 'kind') || ':' || (e ->> 'type'), ',' ORDER BY e ->> 'type'), '')
    FROM jsonb_array_elements(testkit.send_doc(p_meter,
            testkit.doc(p_meter, p_ts, v1, v2, v3, 60 + k * 0.001, 60, 60, p, 1000 + k * 0.05),
            p_ts + INTERVAL '200 ms') -> 'events') e
$$;

CREATE FUNCTION testkit.add_meter(p_meter text) RETURNS void LANGUAGE sql AS
$$ INSERT INTO meters (meter_id, line_name) VALUES (p_meter, 'Test ' || p_meter) ON CONFLICT DO NOTHING $$;

GRANT USAGE, CREATE ON SCHEMA testkit TO smm_app;
GRANT ALL ON ALL TABLES IN SCHEMA testkit TO smm_app;
GRANT ALL ON ALL SEQUENCES IN SCHEMA testkit TO smm_app;

-- Everything the workflows do is tested with the workflow role.
SET ROLE smm_app;

-- =============================================================================
\echo '--- 1. Five anomaly scenarios (design 4.6): exactly one alert and one recovery'
-- =============================================================================

-- 36 warm-up samples, 12 anomalous (S1..S12), 18 normal (S13..S30).
-- Returns the list of events as "S<n> kind type".
CREATE FUNCTION testkit.scenario(p_meter text, p_anomaly text, p_t0 double precision)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    k integer; r jsonb; e jsonb; log text[] := '{}';
    frozen_doc jsonb;
    v_at timestamptz;
BEGIN
    FOR k IN 1 .. 66 LOOP
        v_at := testkit.t(p_t0 + k * 5);
        IF p_anomaly = 'frozen' AND k BETWEEN 37 AND 48 THEN
            -- repeat the last normal sample exactly, only ts moves
            SELECT testkit.doc(p_meter, v_at, v_l1::numeric, v_l2::numeric, v_l3::numeric,
                               i_l1::numeric, i_l2::numeric, i_l3::numeric,
                               p_kw::numeric, energy_kwh::numeric)
            INTO frozen_doc
            FROM meter_readings
            WHERE meter_id = p_meter AND meter_readings.ts = testkit.t(p_t0 + 36 * 5);
            r := testkit.send_doc(p_meter, frozen_doc, v_at + INTERVAL '200 ms');
        ELSE
            r := testkit.sample(p_meter, v_at, k,
                                CASE WHEN k BETWEEN 37 AND 48 THEN p_anomaly ELSE 'none' END);
        END IF;
        IF r ->> 'status' <> 'accepted' THEN
            RAISE EXCEPTION 'sample % of % not accepted: %', k, p_anomaly, r;
        END IF;
        FOR e IN SELECT * FROM jsonb_array_elements(r -> 'events') LOOP
            log := log || format('S%s %s %s', k - 36, e ->> 'kind', e ->> 'type');
        END LOOP;
    END LOOP;
    RETURN array_to_string(log, '; ');
END;
$$;

CREATE FUNCTION testkit.check_one(p_meter text, p_type text, p_scenario text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM testkit.ok(
        (SELECT count(*) = 1 AND bool_and(type = p_type AND status = 'resolved' AND resolution = 'recovered')
         FROM incidents WHERE meter_id = p_meter),
        p_scenario || ': exactly one incident of type ' || p_type || ', recovered');
    PERFORM testkit.ok(
        (SELECT count(*) FILTER (WHERE n.kind = 'alert') = 1 AND count(*) FILTER (WHERE n.kind = 'recovery') = 1
         FROM notifications n JOIN incidents i ON i.id = n.incident_id WHERE i.meter_id = p_meter),
        p_scenario || ': exactly one alert and one recovery in the outbox');
END;
$$;

DO $$
DECLARE r text;
BEGIN
    r := testkit.scenario('meter-01', 'power_spike', 0);
    PERFORM testkit.ok(r = 'S2 alert power_anomaly; S15 recovery power_anomaly', 'power spike: alert at S2, recovery at S15', r);
    PERFORM testkit.check_one('meter-01', 'power_anomaly', 'power spike');

    r := testkit.scenario('meter-02', 'voltage_sag', 0);
    PERFORM testkit.ok(r = 'S1 alert voltage_out_of_range; S15 recovery voltage_out_of_range', 'voltage sag: alert at S1, recovery at S15', r);
    PERFORM testkit.check_one('meter-02', 'voltage_out_of_range', 'voltage sag');

    r := testkit.scenario('meter-03', 'phase_loss', 0);
    PERFORM testkit.ok(r = 'S1 alert phase_loss; S15 recovery phase_loss', 'phase loss: alert at S1, recovery at S15', r);
    PERFORM testkit.check_one('meter-03', 'phase_loss', 'phase loss');

    r := testkit.scenario('meter-04', 'frozen', 0);
    PERFORM testkit.ok(r = 'S5 alert frozen_meter; S15 recovery frozen_meter', 'frozen meter: alert at S5, recovery at S15', r);
    PERFORM testkit.check_one('meter-04', 'frozen_meter', 'frozen meter');
END;
$$;

-- Scenario 5: data gap of 90 s on meter-05, checker every 15 s the whole time.
DO $$
DECLARE
    k integer; s integer; r jsonb; e jsonb; log text[] := '{}';
BEGIN
    UPDATE meters SET active = false WHERE meter_id <> 'meter-05';
    -- samples at 5..180 s, silence, then again from 270 s
    FOR s IN SELECT generate_series(1, 360) LOOP
        IF s % 5 = 0 AND (s <= 180 OR s >= 270) THEN
            r := testkit.sample('meter-05', testkit.t(s), s / 5);
            FOR e IN SELECT * FROM jsonb_array_elements(r -> 'events') LOOP
                log := log || format('t%s %s %s', s, e ->> 'kind', e ->> 'type');
            END LOOP;
        END IF;
        IF s % 15 = 1 THEN
            r := check_missing_data(testkit.t(s));
            FOR e IN SELECT * FROM jsonb_array_elements(r -> 'events') LOOP
                log := log || format('t%s %s %s', s, e ->> 'kind', e ->> 'type');
            END LOOP;
        END IF;
    END LOOP;
    UPDATE meters SET active = true;
    PERFORM testkit.ok(array_to_string(log, '; ') = 't226 alert no_data; t280 recovery no_data',
        'data gap: one alert 46 s after the last message, recovery on the third new sample',
        array_to_string(log, '; '));
    PERFORM testkit.check_one('meter-05', 'no_data', 'data gap');
END;
$$;

-- =============================================================================
\echo '--- 2. Duplicate and late messages'
-- =============================================================================
DO $$
DECLARE r jsonb; n bigint; st meter_state%ROWTYPE;
BEGIN
    PERFORM testkit.add_meter('t-dup');
    r := testkit.sample('t-dup', testkit.t(1000), 1, 'voltage_sag');
    PERFORM testkit.ok(r ->> 'status' = 'accepted' AND jsonb_array_length(r -> 'events') = 1, 'first copy accepted with one event');
    r := testkit.sample('t-dup', testkit.t(1000), 1, 'voltage_sag');
    PERFORM testkit.ok(r ->> 'status' = 'duplicate' AND r -> 'events' = '[]'::jsonb, 'redelivery returns duplicate without events');
    SELECT count(*) INTO n FROM meter_readings WHERE meter_id = 't-dup';
    PERFORM testkit.ok(n = 1, 'duplicate not stored twice');

    PERFORM testkit.sample('t-dup', testkit.t(1020), 3);
    SELECT * INTO st FROM meter_state WHERE meter_id = 't-dup';
    r := testkit.sample('t-dup', testkit.t(1010), 2);
    PERFORM testkit.ok(r ->> 'status' = 'late', 'older sample returns late');
    PERFORM testkit.ok((SELECT NOT baseline_eligible FROM meter_readings WHERE meter_id = 't-dup' AND ts = testkit.t(1010)),
        'late sample stored but excluded from the baseline');
    PERFORM testkit.ok((SELECT (s.last_ts, s.signature, s.identical_count) = (st.last_ts, st.signature, st.identical_count)
                               AND s.last_received_at >= st.last_received_at
                        FROM meter_state s WHERE meter_id = 't-dup'),
        'late sample changes only the receive time');
END;
$$;

-- =============================================================================
\echo '--- 3. Rejected messages: every reason code, never an error'
-- =============================================================================
DO $$
DECLARE
    now_ timestamptz := testkit.t(2000);
    base jsonb;
    c record;
    r jsonb;
    n_before bigint;
    topic text := 'meters/meter-06/telemetry';
BEGIN
    base := testkit.doc('meter-06', now_, 230, 230, 230, 60, 60, 60, 40, 1000);
    SELECT count(*) INTO n_before FROM rejected_messages;

    FOR c IN
        SELECT * FROM (VALUES
            ('10 KB payload',        topic, testkit.b64(repeat('x', 10240)),                         'payload_too_large'),
            ('not JSON',             topic, testkit.b64('hello {'),                                   'invalid_json'),
            ('JSON array',           topic, testkit.b64('[1,2]'),                                     'invalid_json'),
            ('empty payload',        topic, '',                                                       'invalid_json'),
            ('NULL payload',         topic, NULL,                                                     'invalid_json'),
            ('not base64',           topic, '!!!***',                                                 'invalid_json'),
            ('NUL bytes',            topic, encode('\x007b7d00'::bytea, 'base64'),                    'invalid_json'),
            ('invalid UTF-8',        topic, encode('\xfffefd'::bytea, 'base64'),                      'invalid_json'),
            ('\u0000 escape',        topic, testkit.b64('{"meter_id":"\u0000"}'),                     'invalid_json'),
            ('missing field',        topic, testkit.b64((base - 'energy_kwh')::text),                 'missing_field'),
            ('missing phase',        topic, testkit.b64((base #- '{voltage_v,l2}')::text),            'missing_field'),
            ('null field',           topic, testkit.b64(jsonb_set(base, '{active_power_kw}', 'null')::text), 'missing_field'),
            ('voltage not object',   topic, testkit.b64(jsonb_set(base, '{voltage_v}', '230')::text), 'missing_field'),
            ('string number',        topic, testkit.b64(jsonb_set(base, '{active_power_kw}', '"40"')::text), 'wrong_type'),
            ('boolean number',       topic, testkit.b64(jsonb_set(base, '{current_a,l1}', 'true')::text), 'wrong_type'),
            ('numeric meter_id',     topic, testkit.b64(jsonb_set(base, '{meter_id}', '6')::text),    'wrong_type'),
            ('numeric ts',           topic, testkit.b64(jsonb_set(base, '{ts}', '1700000000')::text), 'wrong_type'),
            ('version 2',            topic, testkit.b64(jsonb_set(base, '{schema_version}', '2')::text), 'unsupported_version'),
            ('meter mismatch',       'meters/meter-07/telemetry', testkit.b64(base::text),            'meter_mismatch'),
            ('bad topic',            'foo/meter-06', testkit.b64(base::text),                         'meter_mismatch'),
            ('unknown meter',        'meters/meter-99/telemetry', testkit.b64(jsonb_set(base, '{meter_id}', '"meter-99"')::text), 'unknown_meter'),
            ('ts without zone',      topic, testkit.b64(jsonb_set(base, '{ts}', '"2026-01-01T10:00:00"')::text), 'bad_timestamp'),
            ('ts infinity',          topic, testkit.b64(jsonb_set(base, '{ts}', '"infinity"')::text), 'bad_timestamp'),
            ('ts month 13',          topic, testkit.b64(jsonb_set(base, '{ts}', '"2026-13-01T10:00:00Z"')::text), 'bad_timestamp'),
            ('ts in the future',     topic, testkit.b64(jsonb_set(base, '{ts}', to_jsonb(now_ + INTERVAL '61 s'))::text), 'bad_timestamp'),
            ('ts too old',           topic, testkit.b64(jsonb_set(base, '{ts}', to_jsonb(now_ - INTERVAL '24 h 1 s'))::text), 'bad_timestamp'),
            ('voltage 501',          topic, testkit.b64(jsonb_set(base, '{voltage_v,l1}', '501')::text), 'out_of_range'),
            ('negative current',     topic, testkit.b64(jsonb_set(base, '{current_a,l3}', '-1')::text), 'out_of_range'),
            ('power 1001',           topic, testkit.b64(jsonb_set(base, '{active_power_kw}', '1001')::text), 'out_of_range'),
            ('huge number',          topic, testkit.b64(jsonb_set(base, '{energy_kwh}', '1e400')::text), 'out_of_range')
        ) AS v(name, topic, payload, reason)
    LOOP
        r := ingest_message(c.topic, c.payload, now_);
        PERFORM testkit.ok(r ->> 'status' = 'rejected' AND r ->> 'reason' = c.reason,
            'rejected: ' || c.name || ' -> ' || c.reason, r::text);
    END LOOP;

    PERFORM testkit.ok((SELECT count(*) FROM rejected_messages) = n_before + 30, 'every rejected message is logged');
    PERFORM testkit.ok((SELECT max(length(payload)) <= 1000 FROM rejected_messages), 'stored payload truncated to 1000 characters');
    PERFORM testkit.ok(NOT EXISTS (SELECT 1 FROM meter_readings WHERE meter_id = 'meter-06'), 'nothing rejected reached meter_readings');

    r := ingest_message(topic, testkit.b64(((base - 'schema_version')
            || '{"extra":"ignored","note":"zażółć"}'::jsonb)::text), now_);
    PERFORM testkit.ok(r ->> 'status' = 'accepted', 'next valid reading (no version, extra and non-ASCII fields) is stored', r::text);
    r := ingest_message(topic, testkit.b64(jsonb_set(jsonb_set(base, '{ts}', to_jsonb(now_ + INTERVAL '1 s')),
            '{current_a,l1}', '1e-400')::text), now_ + INTERVAL '1 s');
    PERFORM testkit.ok(r ->> 'status' = 'accepted', 'denormal-small number does not raise', r::text);
    r := ingest_message(topic, testkit.b64(jsonb_set(base, '{ts}', '"2020-01-01T00:00:00+01:00"')::text), now_);
    PERFORM testkit.ok(r ->> 'reason' = 'bad_timestamp', 'offset notation is parsed');
END;
$$;

-- =============================================================================
\echo '--- 4. Thresholds, hysteresis, warm-up, baseline, frozen, suppression'
-- =============================================================================
DO $$
DECLARE r text; k integer := 0; v numeric; got text := '';
BEGIN
    PERFORM testkit.add_meter('t-hys');
    -- 207 and 253 are inside the limits
    r := testkit.volt('t-hys', testkit.t(3000), 1, 207) || testkit.volt('t-hys', testkit.t(3005), 2, 253);
    PERFORM testkit.ok(r = '', '207 V and 253 V do not open', r);
    r := testkit.volt('t-hys', testkit.t(3010), 3, 206.9);
    PERFORM testkit.ok(r = 'alert:voltage_out_of_range', '206.9 V opens', r);
    -- 209.9 is not "good"; 207 and 251 inside the hysteresis gap reset the streak
    k := 3;
    FOREACH v IN ARRAY ARRAY[209.9, 209.9, 209.9, 209.9, 210, 210, 207, 250, 250, 251, 210, 250] LOOP
        k := k + 1;
        got := got || testkit.volt('t-hys', testkit.t(3000 + k * 5), k, v);
    END LOOP;
    PERFORM testkit.ok(got = '', 'values in the hysteresis gap never complete a recovery', got);
    r := testkit.volt('t-hys', testkit.t(3000 + 16 * 5), 16, 230);
    PERFORM testkit.ok(r = 'recovery:voltage_out_of_range', 'third consecutive good value (210, 250, 230) recovers', r);
    r := testkit.volt('t-hys', testkit.t(3100), 20, 253.1);
    PERFORM testkit.ok(r = 'alert:voltage_out_of_range', '253.1 V opens', r);
END;
$$;

DO $$
DECLARE r text; k integer;
BEGIN
    PERFORM testkit.add_meter('t-warm');
    FOR k IN 1 .. 23 LOOP
        PERFORM testkit.sample('t-warm', testkit.t(4000 + k * 5), k);
    END LOOP;
    r := testkit.volt('t-warm', testkit.t(4120), 24, 230, 230, 230, 90);
    PERFORM testkit.ok(r = '' AND NOT EXISTS (SELECT 1 FROM incidents WHERE meter_id = 't-warm'),
        'warm-up: power detector silent with 23 samples', r);

    PERFORM testkit.add_meter('t-base');
    FOR k IN 1 .. 24 LOOP
        PERFORM testkit.sample('t-base', testkit.t(4000 + k * 5), k);
    END LOOP;
    -- single-sample inrush
    r := testkit.volt('t-base', testkit.t(4125), 25, 230, 230, 230, 90);
    PERFORM testkit.ok(r = '', 'one power spike sample does not open', r);
    PERFORM testkit.ok((SELECT NOT baseline_eligible FROM meter_readings WHERE meter_id = 't-base' AND ts = testkit.t(4125)),
        'unconfirmed spike sample is excluded from the baseline');
    PERFORM testkit.sample('t-base', testkit.t(4130), 26);
    r := testkit.volt('t-base', testkit.t(4135), 27, 230, 230, 230, 90);
    PERFORM testkit.ok(r = '', 'two spikes separated by a normal sample do not open', r);
    r := testkit.volt('t-base', testkit.t(4140), 28, 230, 230, 230, 90);
    PERFORM testkit.ok(r = 'alert:power_anomaly', 'two consecutive spikes open (warm-up complete)', r);
    PERFORM testkit.ok((SELECT baseline_mean BETWEEN 39 AND 41 AND baseline_sigma >= 0.05 * baseline_mean
                        FROM incidents WHERE meter_id = 't-base'), 'baseline snapshot stored with sigma floor');
    PERFORM testkit.ok((SELECT started_at = testkit.t(4135) FROM incidents WHERE meter_id = 't-base'),
        'started_at is the first bad sample');
END;
$$;

-- A permanent load change stays open until close_incident(), and does not reopen.
DO $$
DECLARE k integer; r text := ''; inc bigint; res jsonb;
BEGIN
    SELECT id INTO inc FROM incidents WHERE meter_id = 't-base' AND status = 'open';
    FOR k IN 29 .. 34 LOOP
        r := r || testkit.volt('t-base', testkit.t(4000 + k * 5), k, 230, 230, 230, 90);
    END LOOP;
    PERFORM testkit.ok(r = '', 'long anomaly produces no further alerts', r);
    res := close_incident(inc, testkit.t(4171));
    PERFORM testkit.ok((res ->> 'ok')::boolean, 'close_incident succeeds');
    FOR k IN 35 .. 70 LOOP
        r := r || testkit.volt('t-base', testkit.t(4000 + k * 5), k, 230, 230, 230, 90);
    END LOOP;
    PERFORM testkit.ok(r = '', 'new load level is learned after a manual close', r);
    PERFORM testkit.ok(NOT EXISTS (SELECT 1 FROM notifications WHERE incident_id = inc AND kind = 'recovery'),
        'manual close sends no recovery');
    PERFORM testkit.ok(NOT (close_incident(inc) ->> 'ok')::boolean, 'closing twice is a no-op');
END;
$$;

DO $$
DECLARE k integer; r jsonb; log text := ''; d jsonb; e text;
BEGIN
    -- frozen_n - 1 identical readings, then a different one
    PERFORM testkit.add_meter('t-frz');
    FOR k IN 1 .. 5 LOOP
        d := testkit.doc('t-frz', testkit.t(5000 + k * 5), 230, 230, 230, 60, 60, 60, 40, 1000);
        PERFORM testkit.send_doc('t-frz', d, testkit.t(5000 + k * 5));
    END LOOP;
    PERFORM testkit.volt('t-frz', testkit.t(5030), 6, 231);
    PERFORM testkit.ok(NOT EXISTS (SELECT 1 FROM incidents WHERE meter_id = 't-frz'), 'frozen_n - 1 repeats do not open');

    -- a gap longer than the timeout resets the repeat count
    FOR k IN 1 .. 5 LOOP
        d := testkit.doc('t-frz', testkit.t(5100 + k * 5), 230, 230, 230, 60, 60, 60, 40, 1000);
        PERFORM testkit.send_doc('t-frz', d, testkit.t(5100 + k * 5));
    END LOOP;
    d := testkit.doc('t-frz', testkit.t(5200), 230, 230, 230, 60, 60, 60, 40, 1000);
    PERFORM testkit.send_doc('t-frz', d, testkit.t(5200));
    PERFORM testkit.ok((SELECT identical_count = 1 FROM meter_state WHERE meter_id = 't-frz')
                       AND NOT EXISTS (SELECT 1 FROM incidents WHERE meter_id = 't-frz'),
        'silence resets the repeat count');

    -- a frozen reading with a dead phase is a phase loss, not a frozen meter
    PERFORM testkit.add_meter('t-dead');
    FOR k IN 1 .. 10 LOOP
        d := testkit.doc('t-dead', testkit.t(5300 + k * 5), 230, 0, 230, 60, 0, 60, 27, 1000);
        PERFORM testkit.send_doc('t-dead', d, testkit.t(5300 + k * 5));
    END LOOP;
    PERFORM testkit.ok((SELECT count(*) = 1 AND bool_and(type = 'phase_loss') FROM incidents WHERE meter_id = 't-dead'),
        'identical dead-phase readings give only phase_loss');

    -- a sag that deepens into phase loss: two incidents, two recoveries
    PERFORM testkit.add_meter('t-chg');
    log := testkit.volt('t-chg', testkit.t(5400), 1, 195, 195, 195)
        || '|' || testkit.volt('t-chg', testkit.t(5405), 2, 195, 0, 195);
    FOR k IN 3 .. 8 LOOP
        e := testkit.volt('t-chg', testkit.t(5400 + k * 5), k, 230);
        IF e <> '' THEN log := log || '|' || e; END IF;
    END LOOP;
    PERFORM testkit.ok(log = 'alert:voltage_out_of_range|alert:phase_loss|recovery:phase_loss|recovery:voltage_out_of_range',
        'type change creates a second incident and both recover', log);
END;
$$;

-- =============================================================================
\echo '--- 5. Monitor restart grace'
-- =============================================================================
DO $$
DECLARE r jsonb; k integer;
BEGIN
    UPDATE meters SET active = (meter_id IN ('meter-07', 'meter-08'));
    PERFORM testkit.sample('meter-07', testkit.t(6000), 1);
    PERFORM testkit.sample('meter-08', testkit.t(6000), 1);
    PERFORM check_missing_data(testkit.t(6001));
    -- checker was down for 5 minutes
    r := check_missing_data(testkit.t(6300));
    PERFORM testkit.ok((r ->> 'resumed')::boolean AND r -> 'events' = '[]'::jsonb, 'restarted checker grants a grace period', r::text);
    PERFORM check_missing_data(testkit.t(6315));
    PERFORM check_missing_data(testkit.t(6330));
    r := check_missing_data(testkit.t(6345));
    PERFORM testkit.ok(NOT (r ->> 'resumed')::boolean AND r -> 'events' = '[]'::jsonb, 'still quiet at exactly the timeout', r::text);
    r := check_missing_data(testkit.t(6360));
    PERFORM testkit.ok(jsonb_array_length(r -> 'events') = 2, 'one no_data alert per silent meter after the grace period', r::text);
    r := check_missing_data(testkit.t(6375));
    PERFORM testkit.ok(r -> 'events' = '[]'::jsonb, 'later runs do not repeat the alert', r::text);
    PERFORM testkit.ok(NOT EXISTS (SELECT 1 FROM incidents WHERE type = 'no_data' AND meter_id = 'meter-10'),
        'a meter that never sent data is not reported');

    -- an outage shorter than the timeout but longer than monitor_gap_s
    PERFORM testkit.add_meter('t-gap');
    UPDATE meters SET active = (meter_id = 't-gap');
    PERFORM testkit.sample('t-gap', testkit.t(6400), 1);
    PERFORM check_missing_data(testkit.t(6401));
    r := check_missing_data(testkit.t(6451));
    PERFORM testkit.ok((r ->> 'resumed')::boolean AND r -> 'events' = '[]'::jsonb,
        'a 50 s checker outage raises no false no_data', r::text);

    -- meter clock stepped back: every message is late, yet the meter is not silent
    PERFORM testkit.add_meter('t-clk');
    UPDATE meters SET active = (meter_id = 't-clk');
    PERFORM testkit.sample('t-clk', testkit.t(6600), 1);
    FOR k IN 1 .. 6 LOOP
        r := testkit.send_doc('t-clk',
                 testkit.doc('t-clk', testkit.t(6500 + k * 15), 230, 230, 230, 60, 60, 60, 40, 1000 + k),
                 testkit.t(6600 + k * 15));
        IF r ->> 'status' <> 'late' THEN
            RAISE EXCEPTION 'expected late: %', r;
        END IF;
        r := check_missing_data(testkit.t(6600 + k * 15 + 1));
        IF r -> 'events' <> '[]'::jsonb THEN
            RAISE EXCEPTION 'FAIL: late data raised no_data: %', r;
        END IF;
    END LOOP;
    PERFORM testkit.ok(NOT EXISTS (SELECT 1 FROM incidents WHERE meter_id = 't-clk'),
        'late-only data does not raise no_data');
    UPDATE meters SET active = true;
END;
$$;

-- Fleet watchdog (ingestion_down)
DO $$
DECLARE r jsonb; s integer; early boolean := false;
BEGIN
    PERFORM testkit.add_meter('t-wd');
    UPDATE meters SET active = (meter_id = 't-wd');
    -- (re)start of the checker, the only meter has never been seen
    FOR s IN 0 .. 12 LOOP
        r := check_missing_data(testkit.t(12000 + s * 15));
        early := early OR (r ->> 'ingestion_down')::boolean;
    END LOOP;
    PERFORM testkit.ok(NOT early, 'watchdog is silent during the 180 s startup grace', r::text);
    r := check_missing_data(testkit.t(12195));
    PERFORM testkit.ok((r ->> 'ingestion_down')::boolean, 'watchdog fires when no meter was ever heard', r::text);

    PERFORM testkit.sample('t-wd', testkit.t(12200), 1);
    r := check_missing_data(testkit.t(12210));
    PERFORM testkit.ok(NOT (r ->> 'ingestion_down')::boolean, 'one reporting meter clears the watchdog', r::text);
    PERFORM check_missing_data(testkit.t(12225));
    r := check_missing_data(testkit.t(12240));
    PERFORM testkit.ok(NOT (r ->> 'ingestion_down')::boolean, 'quiet for 40 s is not yet an outage', r::text);
    r := check_missing_data(testkit.t(12255));
    PERFORM testkit.ok((r ->> 'ingestion_down')::boolean
        AND EXISTS (SELECT 1 FROM incidents WHERE meter_id = 't-wd' AND type = 'no_data' AND status = 'open'),
        'in steady state it fires with the no_data alerts', r::text);

    UPDATE meters SET active = false;
    r := check_missing_data(testkit.t(12270));
    PERFORM testkit.ok(NOT (r ->> 'ingestion_down')::boolean, 'no active meters, nothing to report', r::text);
    UPDATE meters SET active = true;
    -- later sections use an earlier clock
    UPDATE monitor_heartbeat SET last_run_at = NULL, resumed_at = NULL;
END;
$$;

-- =============================================================================
\echo '--- 6. Notification outbox'
-- =============================================================================
DO $$
DECLARE
    r jsonb; a bigint; b bigint; inc bigint; k integer; stale uuid; token uuid;
    now_ timestamptz := now() + INTERVAL '1 hour';
    delays integer[] := '{}'; esc text := '';
BEGIN
    -- start from an empty outbox for exact assertions
    UPDATE notifications SET status = 'sent', sent_at = now_ WHERE status <> 'sent';
    PERFORM testkit.add_meter('t-box');
    PERFORM testkit.volt('t-box', testkit.t(7000), 1, 195, 195, 195);
    FOR k IN 2 .. 4 LOOP PERFORM testkit.volt('t-box', testkit.t(7000 + k * 5), k, 230); END LOOP;
    SELECT id INTO inc FROM incidents WHERE meter_id = 't-box';
    SELECT id INTO a FROM notifications WHERE incident_id = inc AND kind = 'alert';
    SELECT id INTO b FROM notifications WHERE incident_id = inc AND kind = 'recovery';

    r := claim_notification(now_);
    PERFORM testkit.ok((r #>> '{notification,id}')::bigint = a AND r #>> '{notification,kind}' = 'alert'
        AND r #>> '{notification,incident,meter_id}' = 't-box' AND r #>> '{notification,line_name}' = 'Test t-box'
        AND r #>> '{notification,grafana_url}' IS NOT NULL
        AND r #>> '{notification,incident,open_values,voltage_v,l1}' = '195',
        'claim returns the alert with incident, line and dashboard URL', r::text);
    r := claim_notification(now_);
    PERFORM testkit.ok(r -> 'notification' = 'null'::jsonb, 'recovery waits behind an unsent alert', r::text);

    FOR k IN 1 .. 8 LOOP
        r := mark_notification_failed(a, 'boom 123456789:' || 'AAHkexampleexampleexampleexample123', now_);
        esc := esc || CASE WHEN (r ->> 'escalate')::boolean THEN '1' ELSE '0' END;
        delays := delays || (SELECT extract(epoch FROM next_attempt_at - now_)::integer FROM notifications WHERE id = a);
        PERFORM testkit.ok(claim_notification(now_) -> 'notification' = 'null'::jsonb,
            'failed row is not claimable before next_attempt_at (attempt ' || k || ')');
        now_ := (SELECT next_attempt_at FROM notifications WHERE id = a);
        PERFORM claim_notification(now_);
    END LOOP;
    PERFORM testkit.ok(delays = ARRAY[15,30,60,120,240,480,600,600], 'backoff 15 s doubling, capped at 10 min', delays::text);
    PERFORM testkit.ok(esc = '00001000', 'escalate only at attempt 5', esc);
    PERFORM testkit.ok((SELECT last_error = 'boom [TOKEN]' FROM notifications WHERE id = a), 'bot token masked in last_error');

    -- row is "sending" now; lease expiry
    PERFORM testkit.ok(claim_notification(now_ + INTERVAL '119 s') -> 'notification' = 'null'::jsonb, 'lease held for 120 s');
    SELECT claim_token INTO stale FROM notifications WHERE id = a;
    r := claim_notification(now_ + INTERVAL '121 s');
    PERFORM testkit.ok(r -> 'notification' = 'null'::jsonb
        AND (SELECT status = 'pending' AND attempts = 9 AND last_error = 'send lease expired'
                    AND next_attempt_at = now_ + INTERVAL '121 s' + INTERVAL '600 s'
             FROM notifications WHERE id = a),
        'expired lease counts as a failed attempt with backoff', r::text);
    PERFORM mark_notification_failed(a, 'late failure', now_ + INTERVAL '122 s', stale);
    PERFORM testkit.ok((SELECT attempts = 9 FROM notifications WHERE id = a), 'stale run cannot count the attempt twice');

    r := claim_escalations(now_);
    PERFORM testkit.ok(r -> 'incidents' = jsonb_build_array(inc), 'escalation of 5+ failed attempts is claimed', r::text);
    PERFORM testkit.ok(claim_escalations(now_) -> 'incidents' = '[]'::jsonb
        AND (SELECT escalated_at IS NOT NULL FROM notifications WHERE id = a), 'escalation is claimed only once');

    now_ := (SELECT next_attempt_at FROM notifications WHERE id = a);
    r := claim_notification(now_);
    token := (r #>> '{notification,claim_token}')::uuid;
    PERFORM testkit.ok((r #>> '{notification,id}')::bigint = a AND token IS NOT NULL AND token <> stale,
        'every claim gets a new token', r::text);
    PERFORM mark_notification_failed(a, 'x', now_, stale);
    PERFORM testkit.ok(NOT (mark_notification_sent(a, '554', now_, stale) ->> 'ok')::boolean
        AND (SELECT status = 'sending' AND attempts = 9 FROM notifications WHERE id = a),
        'a stale token cannot mark a row claimed by another run');
    PERFORM testkit.ok((mark_notification_sent(a, '555', now_ + INTERVAL '1 s', token) ->> 'ok')::boolean, 'mark sent');
    PERFORM testkit.ok(NOT (mark_notification_sent(a, '556', now_) ->> 'ok')::boolean, 'mark sent only from sending');
    PERFORM testkit.ok(NOT (mark_notification_failed(a, 'x', now_) ->> 'escalate')::boolean
        AND (SELECT status = 'sent' FROM notifications WHERE id = a), 'sent row cannot fail afterwards');
    r := claim_notification(now_ + INTERVAL '123 s');
    PERFORM testkit.ok((r #>> '{notification,id}')::bigint = b AND r #>> '{notification,kind}' = 'recovery'
        AND r #>> '{notification,incident,resolve_values,voltage_v,l1}' = '230',
        'recovery claimable after the alert is sent', r::text);
    token := (r #>> '{notification,claim_token}')::uuid;
    -- the lease runs out, but nobody else claims the row before the send succeeds
    PERFORM claim_notification(now_ + INTERVAL '250 s');
    PERFORM testkit.ok((mark_notification_sent(b, '557', now_ + INTERVAL '251 s', token) ->> 'ok')::boolean,
        'late success of the last claimer is recorded, so it is not resent');

    -- a run that always dies: five expired leases escalate without any mark_failed
    PERFORM testkit.add_meter('t-hang');
    PERFORM testkit.volt('t-hang', testkit.t(7100), 1, 195, 195, 195);
    SELECT id INTO inc FROM incidents WHERE meter_id = 't-hang';
    now_ := now_ + INTERVAL '1 hour';
    FOR k IN 1 .. 5 LOOP
        PERFORM claim_notification(now_);
        now_ := now_ + INTERVAL '121 s';
        PERFORM claim_notification(now_);
        now_ := now_ + INTERVAL '10 min';
    END LOOP;
    r := claim_escalations(now_);
    PERFORM testkit.ok(r -> 'incidents' = jsonb_build_array(inc)
        AND (SELECT attempts = 5 FROM notifications WHERE incident_id = inc),
        'five expired leases escalate', r::text);
    UPDATE notifications SET status = 'sent', sent_at = now_ WHERE status <> 'sent';
END;
$$;

-- =============================================================================
\echo '--- 7. AI context and result'
-- =============================================================================
DO $$
DECLARE r jsonb; inc bigint;
BEGIN
    SELECT id INTO inc FROM incidents WHERE meter_id = 'meter-01';
    r := get_incident_context(inc);
    PERFORM testkit.ok(r ->> 'started_at' ~ '[+]0[12]:00$', 'AI context times are Europe/Warsaw');
    -- scenario clock: p_now of the opening sample is ts + 200 ms
    PERFORM testkit.ok(r ->> 'type' = 'power_anomaly' AND jsonb_array_length(r -> 'last_30_minutes') BETWEEN 3 AND 31
        AND r -> 'baseline_mean_kw' <> 'null'::jsonb AND NOT (r ->> 'ai_enabled')::boolean
        AND (r #>> '{last_30_minutes,0,samples}')::int > 0, 'incident context has 1-minute buckets and limits', r::text);
    PERFORM testkit.ok(octet_length(r::text) < 20000, 'context size is bounded');
    PERFORM testkit.ok(NOT (get_incident_context(-1) ->> 'found')::boolean, 'unknown incident does not raise');

    PERFORM save_ai_result(inc, 'ok', 'high', 'cause', 'act', 'm', 200, 100, 50, 900);
    PERFORM testkit.ok((SELECT ai_status = 'ok' AND severity = 'high' FROM incidents WHERE id = inc), 'valid AI result saved');
    PERFORM save_ai_result(inc, 'ok', 'catastrophic', 'cause', 'act', 'm', 200, 100, 50, 900);
    PERFORM testkit.ok((SELECT ai_status = 'invalid' AND severity IS NULL AND probable_cause IS NULL FROM incidents WHERE id = inc),
        'wrong enum is downgraded to invalid, not an error');
    PERFORM save_ai_result(inc, 'error', NULL, NULL, NULL, 'm', NULL, NULL, NULL, 15000);
    PERFORM save_ai_result(inc, 'disabled');
    PERFORM testkit.ok((SELECT count(*) = 3 FROM ai_calls WHERE incident_id = inc), 'one ai_calls row per real call, none when disabled');
END;
$$;

-- =============================================================================
\echo '--- 8. Error log, fingerprint dedup, summaries'
-- =============================================================================
DO $$
DECLARE r jsonb; first_ jsonb; k integer; actions text := ''; now_ timestamptz := now() - INTERVAL '2 hours';
BEGIN
    FOR k IN 1 .. 10 LOOP
        r := register_error('meter-ingest', 'Ingest Message',
             format('timeout on request %s id 3f2b8a10-1c2d-4e5f-8a9b-0c1d2e3f4a5b', 100000 + k),
             (900 + k)::text, 'execution', 'demo', now_ + make_interval(secs => k));
        IF k = 1 THEN first_ := r; END IF;
        actions := actions || left(r ->> 'action', 1);
    END LOOP;
    PERFORM testkit.ok(actions = 'nsssssssss', '10 identical errors: 1 notify, 9 suppress', actions);
    PERFORM testkit.ok((SELECT count(*) = 10 FROM error_log), '10 error_log rows');
    PERFORM mark_error_notified((first_ ->> 'error_id')::bigint, (first_ ->> 'window_id')::bigint, 'telegram');
    PERFORM testkit.ok(
        (SELECT count(*) = 1 FROM error_log WHERE notified AND channel = 'telegram'), 'only the confirmed row is notified');
    PERFORM testkit.ok(claim_error_summaries(now_ + INTERVAL '14 min') -> 'summaries' = '[]'::jsonb, 'no summary inside the window');
    r := claim_error_summaries(now_ + INTERVAL '16 min');
    PERFORM testkit.ok(jsonb_array_length(r -> 'summaries') = 1 AND (r #>> '{summaries,0,occurrences}')::int = 10
        AND r #>> '{summaries,0,last_execution_id}' = '910', 'one summary with N = 10', r::text);
    PERFORM testkit.ok(claim_error_summaries(now_ + INTERVAL '17 min') -> 'summaries' = '[]'::jsonb, 'claimed summary not re-claimed within 5 min');
    r := claim_error_summaries(now_ + INTERVAL '22 min');
    PERFORM testkit.ok(jsonb_array_length(r -> 'summaries') = 1, 'unsent summary claimed again after 5 min');
    PERFORM mark_summary_sent((r #>> '{summaries,0,window_id}')::bigint, 'email', now_ + INTERVAL '22 min');
    PERFORM testkit.ok(claim_error_summaries(now_ + INTERVAL '40 min') -> 'summaries' = '[]'::jsonb, 'sent summary never returns');

    r := register_error('meter-ingest', 'Ingest Message', 'other failure', NULL, 'execution', 'demo', now_ + INTERVAL '30 min');
    PERFORM testkit.ok(r ->> 'action' = 'notify', 'different message gets its own window');
    PERFORM release_error_window((r ->> 'window_id')::bigint);
    r := register_error('meter-ingest', 'Ingest Message', 'other failure', NULL, 'execution', 'demo', now_ + INTERVAL '31 min');
    PERFORM testkit.ok(r ->> 'action' = 'notify', 'after release the next occurrence notifies again');
    r := register_error(NULL, NULL, NULL, '', 'weird', NULL, now_ + INTERVAL '32 min');
    PERFORM testkit.ok(r ->> 'action' = 'notify', 'missing fields default to unknown');
    r := register_error('wf', '(trigger)', repeat('y', 5000), NULL, 'trigger', 'demo', now_ + INTERVAL '33 min');
    PERFORM testkit.ok((SELECT length(error_message) = 500 AND source = 'trigger' FROM error_log WHERE id = (r ->> 'error_id')::bigint),
        'trigger errors accepted, message truncated to 500');

    r := get_error_digest(24);
    PERFORM testkit.ok((r ->> 'total')::int = 14 AND jsonb_array_length(r -> 'top') = 3
        AND (r #>> '{top,0,count}')::int = 10, 'error digest totals and top 3', r::text);

    -- repeats counted before a release are still announced
    r := register_error('wf-rel', 'node', 'released failure', NULL, 'execution', 'demo', now_ + INTERVAL '40 min');
    PERFORM register_error('wf-rel', 'node', 'released failure', NULL, 'execution', 'demo', now_ + INTERVAL '41 min');
    PERFORM release_error_window((r ->> 'window_id')::bigint);
    r := claim_error_summaries(now_ + INTERVAL '60 min');
    PERFORM testkit.ok(EXISTS (SELECT 1 FROM jsonb_array_elements(r -> 'summaries') e
                               WHERE e ->> 'workflow_name' = 'wf-rel' AND (e ->> 'occurrences')::int = 2),
        'a released window with repeats gets a summary', r::text);

    PERFORM testkit.ok(
        mask_secrets('pwd=abc123 https://h/x?key=zzz999&a=1 password: "hunter2" Bearer abc.def '
                     || 'a.b@example.test +48 600 100 200 sk-test-bbbbbbbbbbbb postgres://u:p@db/x')
        = 'pwd=[SECRET] https://h/x?key=[SECRET]&a=1 password: "[SECRET]" Bearer [TOKEN] '
          || '[EMAIL] [PHONE] [KEY] postgres://[CREDENTIALS]@db/x',
        'mask_secrets covers the secret shapes',
        mask_secrets('pwd=abc123 https://h/x?key=zzz999&a=1 password: "hunter2" Bearer abc.def '
                     || 'a.b@example.test +48 600 100 200 sk-test-bbbbbbbbbbbb postgres://u:p@db/x'));
END;
$$;

RESET ROLE;

-- =============================================================================
\echo '--- 9. Concurrency (parallel sessions through dblink)'
-- =============================================================================
CREATE FUNCTION testkit.connect(n integer) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    FOR k IN 1 .. n LOOP
        PERFORM dblink_connect('c' || k, format('dbname=%s user=%s', current_database(), session_user));
    END LOOP;
END;
$$;

CREATE FUNCTION testkit.disconnect(n integer) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    FOR k IN 1 .. n LOOP
        PERFORM dblink_disconnect('c' || k);
    END LOOP;
END;
$$;

-- Fires all queries while the test holds the meter lock, waits until every
-- session is queued on it, then releases: the calls really run against each other.
CREATE FUNCTION testkit.race(p_meter text, p_queries text[]) RETURNS jsonb[] LANGUAGE plpgsql AS $$
DECLARE
    n integer := array_length(p_queries, 1);
    out_ jsonb[] := '{}';
    r jsonb;
    waiting integer := 0;
    tries integer := 0;
BEGIN
    PERFORM testkit.connect(n);
    PERFORM pg_advisory_lock(hashtextextended('meter:' || p_meter, 0));
    FOR k IN 1 .. n LOOP
        PERFORM dblink_send_query('c' || k, p_queries[k]);
    END LOOP;
    WHILE waiting < n AND tries < 500 LOOP
        PERFORM pg_sleep(0.01);
        SELECT count(*) INTO waiting FROM pg_locks WHERE NOT granted;
        tries := tries + 1;
    END LOOP;
    PERFORM pg_advisory_unlock(hashtextextended('meter:' || p_meter, 0));
    IF waiting < n THEN
        RAISE EXCEPTION 'only % of % sessions queued', waiting, n;
    END IF;
    FOR k IN 1 .. n LOOP
        SELECT res INTO r FROM dblink_get_result('c' || k) AS t(res jsonb);
        out_ := out_ || r;
    END LOOP;
    PERFORM testkit.disconnect(n);
    RETURN out_;
END;
$$;

CREATE FUNCTION testkit.query(p_meter text, p_ts timestamptz, p_volt numeric, k integer)
RETURNS text LANGUAGE sql AS $$
    SELECT format('SELECT ingest_message(%L, %L, %L)',
        'meters/' || p_meter || '/telemetry',
        testkit.b64(testkit.doc(p_meter, p_ts, p_volt, p_volt, p_volt, 60 + k * 0.001, 60, 60, 40, 1000 + k)::text),
        p_ts + INTERVAL '200 ms')
$$;

SELECT testkit.add_meter(m) FROM unnest(ARRAY['t-race1', 't-race2', 't-race3']) m;

DO $$
DECLARE res jsonb[]; q text[]; inc bigint;
BEGIN
    SELECT array_agg(testkit.query('t-race1', testkit.t(8000), 195, 1)) INTO q FROM generate_series(1, 8);
    res := testkit.race('t-race1', q);
    PERFORM testkit.ok((SELECT count(*) FILTER (WHERE x ->> 'status' = 'accepted') = 1
                           AND count(*) FILTER (WHERE x ->> 'status' = 'duplicate') = 7
                        FROM unnest(res) x), '8 parallel copies of one message: 1 accepted, 7 duplicate', res::text);
    PERFORM testkit.ok((SELECT count(*) = 1 FROM incidents WHERE meter_id = 't-race1'), 'one incident from the duplicate storm');

    SELECT array_agg(testkit.query('t-race2', testkit.t(8000 + k), 195, k)) INTO q FROM generate_series(1, 20) k;
    res := testkit.race('t-race2', q);
    PERFORM testkit.ok((SELECT count(*) FILTER (WHERE x ->> 'status' IN ('accepted', 'late')) = 20 FROM unnest(res) x)
        AND (SELECT count(*) = 20 FROM meter_readings WHERE meter_id = 't-race2'),
        '20 parallel bad messages for one meter: all stored, no errors', res::text);
    PERFORM testkit.ok((SELECT count(*) = 1 FROM incidents WHERE meter_id = 't-race2')
        AND (SELECT count(*) = 1 FROM notifications n JOIN incidents i ON i.id = n.incident_id WHERE i.meter_id = 't-race2'),
        'parallel bad messages open exactly one incident and one alert');
END;
$$;

DO $$
DECLARE res jsonb[]; q text[]; k integer;
BEGIN
    SELECT array_agg(testkit.query('t-race2', testkit.t(8100 + g), 230, g)) INTO q FROM generate_series(1, 20) g;
    res := testkit.race('t-race2', q);
    -- late samples do not count, so top up with three in-order ones
    FOR k IN 1 .. 3 LOOP
        PERFORM testkit.volt('t-race2', testkit.t(8130 + k), 200 + k, 230);
    END LOOP;
    PERFORM testkit.ok((SELECT count(*) = 1 AND bool_and(status = 'resolved') FROM incidents WHERE meter_id = 't-race2')
        AND (SELECT count(*) = 1 FROM notifications n JOIN incidents i ON i.id = n.incident_id
             WHERE i.meter_id = 't-race2' AND n.kind = 'recovery'),
        'parallel good messages close it with exactly one recovery');
END;
$$;

-- two checker runs racing with each other and with a returning meter
UPDATE meters SET active = (meter_id = 't-race3');
SELECT testkit.volt('t-race3', testkit.t(9000), 1, 230);
SELECT check_missing_data(testkit.t(9001));
SELECT check_missing_data(testkit.t(9020));
SELECT check_missing_data(testkit.t(9040));

DO $$
DECLARE res jsonb[]; n integer;
BEGIN
    PERFORM testkit.connect(2);
    PERFORM dblink_send_query('c1', format('SELECT check_missing_data(%L)', testkit.t(9060)));
    PERFORM dblink_send_query('c2', format('SELECT check_missing_data(%L)', testkit.t(9060)));
    SELECT sum(jsonb_array_length(res_.r -> 'events')) INTO n FROM (
        SELECT r FROM dblink_get_result('c1') AS a(r jsonb)
        UNION ALL
        SELECT r FROM dblink_get_result('c2') AS b(r jsonb)) res_;
    PERFORM testkit.disconnect(2);
    PERFORM testkit.ok(n = 1, 'two parallel checker runs open one no_data incident', n::text);

    res := testkit.race('t-race3', ARRAY[
        testkit.query('t-race3', testkit.t(9070), 230, 2),
        testkit.query('t-race3', testkit.t(9071), 230, 3),
        testkit.query('t-race3', testkit.t(9072), 230, 4)]);
END;
$$;
SELECT testkit.volt('t-race3', testkit.t(9076), 5, 230);
SELECT testkit.volt('t-race3', testkit.t(9081), 6, 230);
SELECT testkit.volt('t-race3', testkit.t(9086), 7, 230);
SELECT testkit.ok((SELECT count(*) = 1 AND bool_and(status = 'resolved') FROM incidents WHERE meter_id = 't-race3'),
    'returning meter recovers the single no_data incident');
UPDATE meters SET active = true;

-- A4: two dispatchers never claim the same notification
UPDATE notifications SET status = 'sent', sent_at = now() WHERE status <> 'sent';
SELECT testkit.add_meter('t-claim1'), testkit.add_meter('t-claim2');
SELECT testkit.volt('t-claim1', testkit.t(9500), 1, 195);
SELECT testkit.volt('t-claim2', testkit.t(9500), 1, 195);

DO $$
DECLARE a jsonb; b jsonb; c jsonb; at_ timestamptz := now() + INTERVAL '1 day';
BEGIN
    PERFORM testkit.connect(3);
    PERFORM dblink_exec('c1', 'BEGIN');
    PERFORM dblink_exec('c2', 'BEGIN');
    SELECT r INTO a FROM dblink('c1', format('SELECT claim_notification(%L)', at_)) AS t(r jsonb);
    SELECT r INTO b FROM dblink('c2', format('SELECT claim_notification(%L)', at_)) AS t(r jsonb);
    SELECT r INTO c FROM dblink('c3', format('SELECT claim_notification(%L)', at_)) AS t(r jsonb);
    PERFORM dblink_exec('c1', 'COMMIT');
    PERFORM dblink_exec('c2', 'COMMIT');
    PERFORM testkit.disconnect(3);
    PERFORM testkit.ok(a #>> '{notification,id}' <> b #>> '{notification,id}' AND c -> 'notification' = 'null'::jsonb,
        'concurrent claims never return the same row (SKIP LOCKED)', format('%s / %s / %s', a, b, c));
END;
$$;

-- parallel identical errors: exactly one "notify"
DO $$
DECLARE n integer := 0; r jsonb; q text;
BEGIN
    q := 'SELECT register_error(''wf-par'', ''node'', ''same failure'', NULL, ''execution'', ''demo'')';
    PERFORM testkit.connect(10);
    FOR k IN 1 .. 10 LOOP PERFORM dblink_send_query('c' || k, q); END LOOP;
    FOR k IN 1 .. 10 LOOP
        SELECT x INTO r FROM dblink_get_result('c' || k) AS t(x jsonb);
        IF r ->> 'action' = 'notify' THEN n := n + 1; END IF;
    END LOOP;
    PERFORM testkit.disconnect(10);
    PERFORM testkit.ok(n = 1 AND (SELECT occurrences = 10 FROM error_windows w JOIN error_log e ON e.id = w.last_error_id
                                  WHERE e.workflow_name = 'wf-par'),
        '10 parallel identical errors: 1 notify, window counts 10', n::text);
END;
$$;

-- =============================================================================
\echo '--- 10. Aggregates, daily report, schema guarantees, privileges'
-- =============================================================================

-- 2 hours yesterday (Europe/Warsaw), counter rising by exactly 24 kWh
SELECT testkit.add_meter('t-rep');
INSERT INTO meter_readings (ts, meter_id, received_at, v_l1, v_l2, v_l3, i_l1, i_l2, i_l3, p_kw, energy_kwh)
SELECT d, 't-rep', d, 230, 230, 230, 20, 20, 20, 12, 100 + extract(epoch FROM d - s) / 300
FROM (SELECT ((now() AT TIME ZONE 'Europe/Warsaw')::date - 1 + TIME '10:00') AT TIME ZONE 'Europe/Warsaw' AS s) b,
     generate_series(b.s, b.s + INTERVAL '2 hours', INTERVAL '1 minute') d;

CALL refresh_continuous_aggregate('readings_1m', NULL, NULL);
CALL refresh_continuous_aggregate('readings_1h', NULL, NULL);

SELECT testkit.ok(x ->> 'kwh' = '24.0', 'daily report: kWh from the cumulative counter via readings_1h', x::text)
FROM (SELECT l AS x FROM jsonb_array_elements(
        get_daily_report((now() AT TIME ZONE 'Europe/Warsaw')::date - 1) -> 'lines') l
      WHERE l ->> 'meter_id' = 't-rep') q;
SELECT testkit.ok(
    jsonb_array_length(get_daily_report((testkit.t(0) AT TIME ZONE 'Europe/Warsaw')::date) -> 'incidents_by_type') > 0
    AND jsonb_array_length(get_daily_report((testkit.t(0) AT TIME ZONE 'Europe/Warsaw')::date) -> 'top_meters') BETWEEN 1 AND 3,
    'daily report: incidents by type and top meters');
SELECT testkit.ok(
    (SELECT sum(samples) FROM readings_1m) = (SELECT count(*) FROM meter_readings)
    AND (SELECT sum(samples) FROM readings_1h) = (SELECT count(*) FROM meter_readings),
    'both continuous aggregates account for every raw sample');

SELECT testkit.ok((SELECT count(*) = 1 FROM timescaledb_information.hypertables WHERE hypertable_name = 'meter_readings'),
    'meter_readings is a hypertable');
SELECT testkit.ok(
    (SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name = 'policy_retention') = 3
    AND (SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name = 'policy_refresh_continuous_aggregate') = 2
    AND (SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name = 'purge_rejected_messages') = 1,
    '3 retention policies, 2 refresh policies, 1 purge job');

DO $$
BEGIN
    BEGIN
        INSERT INTO incidents (meter_id, type, started_at, detected_at)
        VALUES ('t-chg', 'frozen_meter', now(), now()), ('t-chg', 'frozen_meter', now(), now());
        PERFORM testkit.ok(false, 'second open incident of the same type is impossible');
    EXCEPTION WHEN unique_violation THEN
        PERFORM testkit.ok(true, 'second open incident of the same type is impossible');
    END;
END;
$$;

SET ROLE smm_grafana_ro;
DO $$
DECLARE denied integer := 0; q text;
BEGIN
    PERFORM count(*) FROM meter_readings;
    PERFORM count(*) FROM readings_1m;
    PERFORM count(*) FROM readings_1h;
    PERFORM count(*) FROM incidents i JOIN meters m USING (meter_id) JOIN meter_state s USING (meter_id);
    PERFORM count(*) FROM rejected_messages;
    FOREACH q IN ARRAY ARRAY[
        'SELECT ingest_message(''meters/meter-01/telemetry'', ''e30='')',
        'SELECT claim_notification()',
        'DELETE FROM incidents',
        'SELECT count(*) FROM error_log',
        'SELECT count(*) FROM app_config',
        'SELECT pg_advisory_lock(1)',
        'SELECT pg_try_advisory_xact_lock(1)',
        'SELECT lo_create(0)',
        'SELECT lo_from_bytea(0, ''x'')'] LOOP
        BEGIN
            EXECUTE q;
        EXCEPTION WHEN insufficient_privilege THEN
            denied := denied + 1;
        END;
    END LOOP;
    IF denied <> 9 THEN
        RAISE EXCEPTION 'FAIL: smm_grafana_ro privileges, % of 9 denied', denied;
    END IF;
    RAISE NOTICE 'PASS: smm_grafana_ro reads dashboard tables only and cannot call functions or write';
END;
$$;
RESET ROLE;

SELECT testkit.ok((SELECT rolconnlimit = 10 FROM pg_roles WHERE rolname = 'smm_grafana_ro')
    OR (SELECT rolconnlimit = -1 FROM pg_roles WHERE rolname = 'smm_grafana_ro'),
    'grafana role present (connection limit is set by bootstrap.sql)');

SELECT format('ALL TESTS PASSED: %s assertions (+1 privilege block)', count(*)) FROM testkit.results;

DROP SCHEMA testkit CASCADE;
DROP EXTENSION dblink;
