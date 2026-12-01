-- expire the oldest rows, skipping rows other sessions hold
DELETE FROM api_logs_live WHERE id IN (SELECT id FROM api_logs_live ORDER BY ts LIMIT 5 FOR UPDATE SKIP LOCKED);
