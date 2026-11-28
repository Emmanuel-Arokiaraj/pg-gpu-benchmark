# pg-gpu-benchmark

A PostgreSQL experiment that starts with about **2 million application log records**. Run the same workloads with PostgreSQL's native CPU execution and with a GPU extension enabled. Measure how each setup responds to concurrent reads and writes, where throughput stops scaling, and how it behaves when resources run short.

## What stays in PostgreSQL

SQL and database-side routines handle data preparation, queries, mutations, transactions, stream processing, and event handling. Clients such as `psql` and `pgbench` submit SQL, generate concurrent load, and record timings. Host and GPU metrics provide additional observations.

## Planned workloads

| Workload | Experiment | What to measure |
| --- | --- | --- |
| Concurrent reads | Fetch recent logs by service or severity, scan wider time ranges, and aggregate error counts while increasing the number of clients | Throughput, p50 and p95 latency, and which queries use the GPU |
| Mixed reads and mutations | Keep log queries running while other sessions insert new logs, update processing status, or delete expired rows | Read and write latency, throughput, lock waits, and timeouts |
| Transactions | Run concurrent multi-statement transactions that update processing state and write an event. Exercise commits, rollbacks, and competing updates | Committed transactions per second, aborts, deadlocks, and consistency after rollback |
| Streams | Append logs continuously and process new rows in incremental batches inside PostgreSQL | Ingest and processing throughput, processing lag, and backlog |
| Events | Record selected events in the same transaction as the source change and process the committed events inside PostgreSQL | Commit-to-processing latency, pending events, and recovery after a processing failure |

## Benchmark method

1. Load about 2 million log records and record the row count, table and index sizes, and log distribution. Use the same starting snapshot for both configurations and restore it between runs that mutate data.
2. Start with a single client, then increase concurrency in steps. Run read-only and mixed read/write workloads at each step. Keep the host, PostgreSQL version, data, indexes, and client load the same. Record the settings required for GPU execution.
3. Capture execution plans to verify GPU offload. Record which operations still run on the CPU and whether the extension reports fallback or errors under load.
4. Repeat each run. Report warm and cold runs separately when cache state can be controlled. Compare results for the same inputs and check database invariants after concurrent mutations and rollbacks.
5. Record the CPU, GPU, memory, storage, driver, and extension versions alongside benchmark results. For elapsed-time comparisons, calculate speedup as CPU baseline time divided by GPU-enabled time.

## Saturation and failure

Track throughput, p95 and p99 latency, and error rates as concurrency rises. Record where throughput levels off and where timeouts, transaction aborts, or query failures first appear. Compare those points against CPU utilization, RAM, disk I/O, lock waits, GPU utilization, and GPU memory usage. After reducing the load, check whether queries recover and whether stream and event backlogs drain.

## Status

Experimental. The GPU extension, runnable SQL suite, and benchmark results are pending.

## License

MIT for the project's own code. Third-party extensions and tools retain their respective licenses.
