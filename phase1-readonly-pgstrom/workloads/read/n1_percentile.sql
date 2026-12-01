-- Negative probe: percentile_cont has no GPU implementation; expected to stay on the CPU.
SELECT service_id, round((percentile_cont(0.95) WITHIN GROUP (ORDER BY latency_ms))::numeric, 1) AS p95
FROM :tbl GROUP BY service_id ORDER BY service_id;
