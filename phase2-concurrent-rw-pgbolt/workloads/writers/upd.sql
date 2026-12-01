\set id random(1, :live_rows)
UPDATE api_logs_live SET status_code = CASE WHEN status_code = 200 THEN 201 ELSE 200 END, latency_ms = latency_ms + 1 WHERE id = :id;
