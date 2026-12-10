-- Copies the settings from .env into the database. Run by scripts/setup.ps1
-- against "smm_metering". Idempotent.
--
-- psql variables set by the caller: no_data_timeout_s, error_window_min,
-- ai_enabled ('true' or 'false'; the API key itself never reaches the database)
-- and grafana_url.

\set ON_ERROR_STOP on
\set QUIET on

BEGIN;

-- the casts make a typo in .env fail here instead of breaking ingestion later
INSERT INTO app_config (key, value) VALUES
    ('no_data_timeout_s', (:'no_data_timeout_s'::integer)::text),
    ('error_window_min',  (:'error_window_min'::integer)::text),
    ('ai_enabled',        (:'ai_enabled'::boolean)::text),
    ('grafana_url',       rtrim(:'grafana_url', '/'))
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;

-- a shorter timeout would raise false "no data" after a restart of the checker
DO $$
DECLARE
    v_timeout integer;
    v_gap     integer;
BEGIN
    SELECT value::integer INTO v_timeout FROM app_config WHERE key = 'no_data_timeout_s';
    SELECT value::integer INTO v_gap FROM app_config WHERE key = 'monitor_gap_s';
    IF v_timeout <= v_gap THEN
        RAISE EXCEPTION 'NO_DATA_TIMEOUT_S (%) must be greater than monitor_gap_s (%)', v_timeout, v_gap;
    END IF;
END;
$$;

-- a meter that was deactivated by hand stays deactivated
INSERT INTO meters (meter_id, line_name, active)
SELECT 'meter-' || lpad(n::text, 2, '0'), 'Line ' || n, true
FROM generate_series(1, 10) AS n
ON CONFLICT (meter_id) DO UPDATE SET line_name = EXCLUDED.line_name;

COMMIT;
