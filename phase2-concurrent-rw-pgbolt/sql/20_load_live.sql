-- Mutable table for Phase 2. psql -v live_rows=10000000 -f 20_load_live.sql
CREATE TABLE api_logs_live (LIKE api_logs INCLUDING DEFAULTS);
INSERT INTO api_logs_live SELECT * FROM gen_api_logs(1, :live_rows, :live_rows);
ALTER TABLE api_logs_live ADD PRIMARY KEY (id);
CREATE INDEX api_logs_live_ts     ON api_logs_live (ts);
CREATE INDEX api_logs_live_svc_ts ON api_logs_live (service_id, ts);
CREATE SEQUENCE api_logs_live_id_seq START 1000000000;
ALTER TABLE api_logs_live ALTER COLUMN id SET DEFAULT nextval('api_logs_live_id_seq');
VACUUM (FREEZE, ANALYZE) api_logs_live;
VACUUM (FREEZE, ANALYZE) services; VACUUM (FREEZE, ANALYZE) endpoints;
