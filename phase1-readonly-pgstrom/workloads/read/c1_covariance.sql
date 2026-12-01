-- Correctness probe (not part of the speed matrix): covariance and correlation of two DIFFERENT columns.
-- PG-Strom 6.1/master returns uncentred values on the GPU (see findings/001). Gate records a mismatch as a finding.
SELECT service_id,
       round(corr(latency_ms::float8, bytes_out::float8)::numeric, 4) AS corr,
       round(covar_pop(latency_ms::float8, bytes_out::float8)::numeric, 1) AS covar_pop,
       round(regr_slope(latency_ms::float8, bytes_out::float8)::numeric, 6) AS slope
FROM :tbl GROUP BY service_id ORDER BY service_id;
