#!/usr/bin/env bash
# Build workloads/readers_bolt/*.sql from workloads/readers/*.sql: the SAME statement wrapped in bolt.query(), pg_bolt's
# explicit GPU entry point. The transparent planner hook did not engage in our tests (no pg_bolt plan node, tier "Hybrid").
PHASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
mkdir -p "$PHASE_DIR/workloads/readers_bolt"
for f in "$PHASE_DIR"/workloads/readers/*.sql; do
    sql=$(grep -v '^--' "$f" | tr '\n' ' ' | sed 's/;[[:space:]]*$//')
    printf 'SELECT * FROM bolt.query($q$%s$q$);\n' "$sql" > "$PHASE_DIR/workloads/readers_bolt/$(basename "$f")"
done
