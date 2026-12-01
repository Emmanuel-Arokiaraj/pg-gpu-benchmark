#!/usr/bin/env bash
# initdb on first start, include the shared + role-specific config, run postgres.
set -Eeuo pipefail

if [[ ! -s "$PGDATA/PG_VERSION" ]]; then
    pwfile=$(mktemp)
    printf '%s' "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}" > "$pwfile"
    initdb --username=postgres --pwfile="$pwfile" \
        --auth-local=peer --auth-host=scram-sha-256 --encoding=UTF8 --locale=C.UTF-8
    rm -f "$pwfile"
    {
        echo "include '/etc/pgbench/common.conf'"
        echo "include_if_exists '/etc/pgbench/role.conf'"
    } >> "$PGDATA/postgresql.conf"
    echo "host all all 0.0.0.0/0 scram-sha-256" >> "$PGDATA/pg_hba.conf"
fi

exec postgres "$@"
