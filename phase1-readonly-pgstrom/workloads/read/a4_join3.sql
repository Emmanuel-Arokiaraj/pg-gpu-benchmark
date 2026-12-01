-- Three-table join with filter and several aggregates.
SELECT s.tier, e.group_id, count(*) AS n, sum(l.bytes_out) AS bytes, round(avg(l.latency_ms), 2) AS avg_lat
FROM :tbl l JOIN endpoints e USING (endpoint_id) JOIN services s ON s.service_id = e.service_id
WHERE l.status_code >= 400 AND l.latency_ms > 50
GROUP BY s.tier, e.group_id ORDER BY s.tier, e.group_id;
