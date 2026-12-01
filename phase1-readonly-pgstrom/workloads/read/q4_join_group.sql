-- Join to the endpoint dimension, group by endpoint group.
SELECT e.group_id, count(*) AS n, sum(l.bytes_out) AS bytes, round(avg(l.latency_ms), 3) AS avg_lat
FROM :tbl l JOIN endpoints e USING (endpoint_id)
WHERE l.status_code >= 400
GROUP BY e.group_id ORDER BY e.group_id;
