\set svc random(0, 63)
\set sc random(1, 100)
INSERT INTO api_logs_live (ts, service_id, endpoint_id, method_id, status_code, latency_ms, bytes_out, user_id, region_id, path)
VALUES (clock_timestamp(), :svc, :svc * 8 + (:sc % 8), 0, CASE WHEN :sc <= 15 THEN 500 ELSE 200 END, 10 + :sc, 1000 + :sc, :sc, 1, '/live/' || :sc);
