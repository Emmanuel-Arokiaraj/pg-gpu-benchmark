# Phase 2 image: PostgreSQL 16 + pg_bolt (GPU snapshot cache). One image for BOTH arms; the CPU arm
# just does not preload pg_bolt. UNTESTED until Gate 2.0 (scripts/00-verify-pgbolt.sh) has run once.
# Build context is the repository root.
ARG CUDA_IMAGE=nvidia/cuda:12.9.2-devel-ubuntu24.04
FROM ${CUDA_IMAGE}

ARG PGBOLT_REF=v0.2.0
# pg_bolt's Cargo.toml needs craton-bolt "0.12.0" (semver-compatible 0.12.x) at ../bolt; its README
# mentions 0.13.0, which would NOT satisfy that requirement. The sources are the crates.io package.
ARG CRATON_BOLT_VERSION=0.12.1
ARG PGRX_VERSION=0.19.4
# cargo-pgrx 0.19.4 needs rustc >= 1.96, so the 1.85 that pg-bolt declares as minimum is too old. Upstream's own Dockerfile uses stable.
ARG RUST_VERSION=stable

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl git build-essential clang libclang-dev pkg-config libssl-dev \
        postgresql-common \
    && printf 'create_main_cluster = false\n' > /etc/postgresql-common/createcluster.conf \
    && apt-get install -y --no-install-recommends postgresql-16 postgresql-server-dev-16 \
    && rm -rf /var/lib/apt/lists/*

ENV RUSTUP_HOME=/opt/rust/rustup CARGO_HOME=/opt/rust/cargo PATH=/opt/rust/cargo/bin:/usr/lib/postgresql/16/bin:/usr/local/cuda/bin:$PATH
RUN curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain ${RUST_VERSION} \
    && rustc --version > /usr/local/share/rustc-version

WORKDIR /ws
RUN mkdir bolt && curl -fsSL "https://crates.io/api/v1/crates/craton-bolt/${CRATON_BOLT_VERSION}/download" | tar xz --strip-components=1 -C bolt
RUN git clone --branch "${PGBOLT_REF}" --depth 1 https://github.com/craton-co/pg-bolt.git pg_bolt \
    && git -C pg_bolt rev-parse HEAD > /usr/local/share/pg-bolt-commit
RUN cargo install cargo-pgrx --version ${PGRX_VERSION} --locked \
    && cargo pgrx init --pg16 /usr/lib/postgresql/16/bin/pg_config
RUN cd pg_bolt && cargo pgrx install --release --pg-config /usr/lib/postgresql/16/bin/pg_config \
        --no-default-features --features "pg16 cuda"

ENV PGDATA=/var/lib/postgresql/data/pgdata
COPY common/docker/conf/common.conf /etc/pgbench/common.conf
COPY common/docker/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh && install -d -o postgres -g postgres -m 0700 /var/lib/postgresql/data
USER postgres
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
