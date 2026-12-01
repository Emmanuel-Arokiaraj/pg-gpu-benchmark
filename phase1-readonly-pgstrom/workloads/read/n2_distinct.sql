-- Negative probe: count(DISTINCT) has no GPU implementation; expected to stay on the CPU.
SELECT region_id, count(DISTINCT user_id) AS users FROM :tbl GROUP BY region_id ORDER BY region_id;
