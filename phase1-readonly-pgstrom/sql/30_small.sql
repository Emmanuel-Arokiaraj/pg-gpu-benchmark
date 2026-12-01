-- The ~2M-row baseline table (read-only in Phase 1). Run with: psql -v small_rows=2000000 -f 30_small.sql
CREATE TABLE api_logs_2m (LIKE api_logs INCLUDING DEFAULTS);
INSERT INTO api_logs_2m SELECT * FROM gen_api_logs(1, :small_rows, :small_rows);
ALTER TABLE api_logs_2m ADD PRIMARY KEY (id);
CREATE INDEX api_logs_2m_ts     ON api_logs_2m (ts);
CREATE INDEX api_logs_2m_svc_ts ON api_logs_2m (service_id, ts);
CREATE INDEX api_logs_2m_st_ts  ON api_logs_2m (status_code, ts);
VACUUM (FREEZE, ANALYZE) api_logs_2m;
