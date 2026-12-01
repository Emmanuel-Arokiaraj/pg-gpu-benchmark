-- High-cardinality GROUP BY (about 2M distinct users on the big table), top 100 by bytes.
SELECT user_id, count(*) AS n, sum(bytes_out) AS bytes, round(avg(latency_ms), 2) AS avg_lat
FROM :tbl GROUP BY user_id ORDER BY bytes DESC, user_id LIMIT 100;
