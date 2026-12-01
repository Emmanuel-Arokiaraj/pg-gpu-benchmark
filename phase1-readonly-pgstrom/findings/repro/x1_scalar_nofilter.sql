\set off random(0, 1900000)
SELECT count(*) AS n, max(latency_ms) AS max_lat, sum(bytes_out) AS bytes FROM :tbl
WHERE ts >= timestamptz '2026-01-01+00' + :off * interval '1 second' AND ts < timestamptz '2026-01-01+00' + (:off + 604800) * interval '1 second' AND latency_ms > 200;
