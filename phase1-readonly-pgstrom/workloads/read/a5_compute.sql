-- Compute-heavy per-row arithmetic (sqrt, power, mod, CASE) summed per group.
SELECT service_id,
       round((sum(sqrt(latency_ms::float8 + 1.0) * power((bytes_out % 1000)::float8 + 1.0, 0.5)
                  + CASE WHEN status_code >= 500 THEN 3.0 WHEN status_code >= 400 THEN 1.5 ELSE 0.2 END
                    * (latency_ms % 97)::float8) / 1e6)::numeric, 2) AS score
FROM :tbl GROUP BY service_id ORDER BY service_id;
