-- =============================================================================
-- Roles and database of this case on a SHARED PostgreSQL server.
--
-- Run by scripts/setup.ps1 with psql inside the PostgreSQL container, as a
-- superuser, connected to the "postgres" database. Idempotent.
--
-- psql variables set by the caller:
--   smm_app_pw, smm_grafana_pw   passwords of the two roles
-- The name of n8n's own database is read from the POSTGRES_DB variable of the
-- container.
--
-- Every object created here has the "smm" prefix; nothing else is changed except
-- the CONNECT privilege of PUBLIC on the n8n database (see the end).
-- =============================================================================

\set ON_ERROR_STOP on
\set QUIET on

-- do not write the password statements to the server log
SET log_statement = 'none';
SET log_min_error_statement = 'panic';

SELECT 'CREATE ROLE smm_app LOGIN'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'smm_app')
\gexec
SELECT 'CREATE ROLE smm_grafana_ro LOGIN'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'smm_grafana_ro')
\gexec

-- set on every run, so a changed .env takes effect
ALTER ROLE smm_app PASSWORD :'smm_app_pw';
ALTER ROLE smm_grafana_ro PASSWORD :'smm_grafana_pw';

ALTER ROLE smm_grafana_ro SET default_transaction_read_only = on;
ALTER ROLE smm_grafana_ro SET statement_timeout = '15s';
-- the server is shared; the datasource itself uses at most 5 (maxOpenConns)
ALTER ROLE smm_grafana_ro CONNECTION LIMIT 10;

-- template0: independent of whatever the shared server put into template1
SELECT 'CREATE DATABASE smm_metering TEMPLATE template0 ENCODING ''UTF8'''
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'smm_metering')
\gexec

REVOKE ALL ON DATABASE smm_metering FROM PUBLIC;
GRANT CONNECT ON DATABASE smm_metering TO smm_app, smm_grafana_ro;

-- n8n's database holds workflows, credentials and execution data of every
-- project on this instance. By default any role may connect to a database, so
-- take that away from PUBLIC. The owner and superusers are not affected. Another
-- non-superuser role that relied on the default would need an explicit GRANT.
\getenv n8n_db POSTGRES_DB
REVOKE CONNECT ON DATABASE :"n8n_db" FROM PUBLIC;

SELECT has_database_privilege('smm_app', :'n8n_db', 'CONNECT')
    OR has_database_privilege('smm_grafana_ro', :'n8n_db', 'CONNECT') AS smm_reaches_n8n
\gset
\if :smm_reaches_n8n
DO $$ BEGIN RAISE EXCEPTION 'smm roles can still connect to the n8n database'; END $$;
\endif
