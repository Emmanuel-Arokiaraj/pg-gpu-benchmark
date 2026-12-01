-- Reader 4: filtered aggregate on another grouping column.
SELECT region_id, count(*) AS n, sum(bytes_out) AS bytes, avg(latency_ms) AS avg_lat FROM api_logs_live WHERE status_code >= 400 AND latency_ms > 50 GROUP BY region_id ORDER BY region_id;
