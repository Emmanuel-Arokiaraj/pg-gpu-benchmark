# Reader queries for Phase 2: single-table aggregates in the SQL subset pg_bolt supports (see README, "What pg_bolt can run").
# Every arm runs this exact SQL; the pg_bolt arm calls it through bolt.query() (workloads/readers_bolt, generated).
READERS="q3_errors_full a1_multistat a5_compute r4_filtered"
LIVE_TABLE=api_logs_live
