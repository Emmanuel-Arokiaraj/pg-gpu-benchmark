-- Scale table. Run with: psql -v rows=50000000 -f 20_load_big.sql
-- One transaction on a table created in it: with wal_level=minimal the heap load is not
-- WAL-logged (small disk footprint, fast load). Deterministic: same rows every time.
\set chunk 5000000
BEGIN;
SET LOCAL synchronous_commit = off;
TRUNCATE api_logs;
SELECT format('INSERT INTO api_logs SELECT * FROM gen_api_logs(%s, %s, %s)',
              g, least(g + :chunk - 1, :rows), :rows)
FROM generate_series(1, :rows, :chunk) g
\gexec
COMMIT;

\timing on
ALTER TABLE api_logs ADD PRIMARY KEY (id);
CREATE INDEX api_logs_ts     ON api_logs (ts);
CREATE INDEX api_logs_svc_ts ON api_logs (service_id, ts);
CREATE INDEX api_logs_st_ts  ON api_logs (status_code, ts);
VACUUM (FREEZE, ANALYZE) api_logs;
VACUUM (FREEZE, ANALYZE) services;
VACUUM (FREEZE, ANALYZE) endpoints;
