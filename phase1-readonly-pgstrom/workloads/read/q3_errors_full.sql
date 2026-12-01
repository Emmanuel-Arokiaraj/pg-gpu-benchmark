-- Full-table error aggregate per service.
SELECT service_id, count(*) AS total, count(*) FILTER (WHERE status_code >= 500) AS errs,
       round(avg(latency_ms), 3) AS avg_lat
FROM :tbl GROUP BY service_id ORDER BY service_id;
