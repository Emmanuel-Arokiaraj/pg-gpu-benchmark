SELECT count(*) AS n, sum(bytes_out) AS bytes FROM :tbl WHERE latency_ms > 200 AND bytes_out % 7 = 3;
