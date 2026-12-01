-- Recent logs of one service in a 1-hour window (index-friendly; GPU is not expected to help).
\set svc random(0, 63)
\set off random(0, 2500000)
SELECT id, ts, endpoint_id, status_code, latency_ms, path
FROM :tbl
WHERE service_id = :svc
  AND ts >= timestamptz '2026-01-01+00' + :off * interval '1 second'
  AND ts <  timestamptz '2026-01-01+00' + (:off + 3600) * interval '1 second'
ORDER BY ts DESC, id DESC LIMIT 100;
