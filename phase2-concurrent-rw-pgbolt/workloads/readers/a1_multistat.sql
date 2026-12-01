-- Reader 2: many aggregates in one scan.
SELECT service_id, count(*) AS n, sum(bytes_out) AS bytes, avg(latency_ms) AS avg_lat, min(latency_ms) AS min_lat, max(latency_ms) AS max_lat, stddev_samp(latency_ms) AS sd_lat FROM api_logs_live GROUP BY service_id ORDER BY service_id;
