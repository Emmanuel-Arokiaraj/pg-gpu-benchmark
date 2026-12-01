-- Reader 3: arithmetic-heavy aggregate (CASE, modulo; sqrt/power are not supported by pg_bolt).
SELECT service_id, sum(CASE WHEN status_code >= 500 THEN 3 WHEN status_code >= 400 THEN 2 ELSE 1 END * (latency_ms % 97) + (bytes_out % 1000)) AS score FROM api_logs_live GROUP BY service_id ORDER BY service_id;
