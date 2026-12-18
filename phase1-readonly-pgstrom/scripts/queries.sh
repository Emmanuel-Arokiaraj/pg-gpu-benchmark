# Query catalogue for Phase 1 (sourced by the other scripts).
# EXPECT_GPU: should PG-Strom run this query on the GPU? (checked by the offload gate)
QUERIES_MAIN="q1_recent q2_range q3_errors_full q4_join_group a1_multistat a2_highcard a3_timebucket a4_join3 a5_compute a6_topn"
QUERIES_PROBE="n1_percentile n2_distinct"
# Correctness probes: run by the offload gate only. A CPU/GPU mismatch is recorded as a finding (not a gate failure).
QUERIES_FINDINGS="c1_covariance"
declare -A EXPECT_GPU=(
  [q1_recent]=no  [q2_range]=yes [q3_errors_full]=yes [q4_join_group]=yes
  [a1_multistat]=yes [a2_highcard]=yes [a3_timebucket]=yes [a4_join3]=yes [a5_compute]=yes [a6_topn]=yes
  [n1_percentile]=no [n2_distinct]=no [c1_covariance]=yes
)
TABLES_ALL="api_logs_2m api_logs"

# Queries that crash PG-Strom's GPU service at 4+ concurrent clients on this stack (findings/002).
# The GPU variants run them at clients <= 2 only, plus one recorded crash probe. The CPU runs them everywhere.
QUERIES_GPU_UNSTABLE="q2_range n2_distinct"
GPU_UNSTABLE_CONC="1 2"
