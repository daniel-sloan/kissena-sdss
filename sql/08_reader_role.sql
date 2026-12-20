-- =====================================================================
-- 08_reader_role.sql  ·  least-privilege role for the Flask API and the
-- static export (pattern from Lab 11's sdss_reader). Read-only on the
-- sdss schema and on the two DEP flood tables in staging; nothing else.
-- Re-runnable. Run as your own (owner) role, choosing a password:
--   psql -d kissena_sdss -v reader_pw="'choose-a-password'" -f sql/08_reader_role.sql
-- Keep the password out of the repo: put it in ~/.pgpass, e.g.
--   127.0.0.1:5432:kissena_sdss:kissena_reader:choose-a-password   (chmod 600 ~/.pgpass)
-- =====================================================================
\set ON_ERROR_STOP on

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'kissena_reader') THEN
        CREATE ROLE kissena_reader LOGIN;
    END IF;
END $$;
ALTER ROLE kissena_reader WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :reader_pw;

REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE kissena_sdss TO kissena_reader;
GRANT USAGE ON SCHEMA sdss, staging TO kissena_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA sdss TO kissena_reader;          -- tables and views
GRANT SELECT ON staging.dep_moderate, staging.dep_extreme TO kissena_reader;
ALTER DEFAULT PRIVILEGES IN SCHEMA sdss GRANT SELECT ON TABLES TO kissena_reader;

\echo '== Checks as kissena_reader (expect: reads work; writes fail)'
SET ROLE kissena_reader;
SELECT current_user, count(*) AS scenarios FROM sdss.scenario;
SELECT count(*) AS dep_moderate_rows FROM staging.dep_moderate;
DO $$
DECLARE ok TEXT := '';
BEGIN
    BEGIN CREATE TABLE sdss.hack_test (id INT);            ok := ok || 'CREATE allowed! ';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN UPDATE sdss.stakeholder_weights SET source_note = source_note WHERE false; ok := ok || 'UPDATE allowed! ';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN PERFORM 1 FROM staging.pluto LIMIT 1;             ok := ok || 'staging.pluto readable! ';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    IF ok = '' THEN RAISE NOTICE 'PASS: CREATE, UPDATE and other staging tables all denied';
    ELSE RAISE EXCEPTION 'FAIL: %', ok; END IF;
END $$;
RESET ROLE;
