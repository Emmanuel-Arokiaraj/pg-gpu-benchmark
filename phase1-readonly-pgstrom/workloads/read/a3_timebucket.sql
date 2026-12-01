-- Expression grouping: hour-of-day x service with filtered counts and sums.
SELECT extract(hour FROM ts)::int AS hr, service_id, count(*) AS n,
       count(*) FILTER (WHERE status_code >= 500) AS errs, sum(latency_ms) AS lat_sum
FROM :tbl GROUP BY 1, 2 ORDER BY 1, 2;
