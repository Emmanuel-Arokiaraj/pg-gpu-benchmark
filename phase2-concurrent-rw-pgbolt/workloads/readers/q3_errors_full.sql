-- Reader 1: full-table group-by with a conditional count. Written in the SQL subset pg_bolt supports; every arm runs this exact SQL.
SELECT service_id, count(*) AS total, sum(CASE WHEN status_code >= 500 THEN 1 ELSE 0 END) AS errs, avg(latency_ms) AS avg_lat FROM api_logs_live GROUP BY service_id ORDER BY service_id;
