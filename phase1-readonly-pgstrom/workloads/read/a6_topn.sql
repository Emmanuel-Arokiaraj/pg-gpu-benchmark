-- Top 20 endpoints by total bytes (group, sort, limit).
SELECT endpoint_id, sum(bytes_out) AS bytes, count(*) AS n
FROM :tbl WHERE status_code < 500 GROUP BY endpoint_id ORDER BY bytes DESC, endpoint_id LIMIT 20;
