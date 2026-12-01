-- Many aggregates per group: count, sum, avg, min, max, stddev, variance (512 groups).
-- corr()/covar over two different columns is NOT here: PG-Strom returns wrong values (findings/001).
SELECT service_id, region_id, count(*) AS n, sum(bytes_out) AS bytes,
       round(avg(latency_ms), 3) AS avg_lat, min(latency_ms) AS min_lat, max(latency_ms) AS max_lat,
       round(stddev_samp(latency_ms)::numeric, 2) AS sd_lat, round(var_pop(latency_ms)::numeric, 1) AS var_lat
FROM :tbl GROUP BY service_id, region_id ORDER BY service_id, region_id;
