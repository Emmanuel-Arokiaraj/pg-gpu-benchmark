# Phase 3 image: PostgreSQL 16 + pgvector + VectorChord + PGPU (GPU k-means for VectorChord index builds).
# Build context is the repository root.
#
# Deviations from the upstream PGPU build, all disclosed in REPORT.md:
#   1. PGPU v2.0.0 depends on a pgrx fork (github.com/EnterpriseDB/pgrx, branch develop-v0.16.1-edb) that is not publicly
#      readable. PGPU does not use the fork's EPAS/PGE features, so it is built against upstream pgrx 0.16.1 instead.
#      Cargo.lock is dropped because it pins the fork.
#   2. PGPU is built for PostgreSQL 16 (feature pg16); its own scripts target PG 18. Both arms run PG 16.
#   3. PGPU maps distance_operator 'cos' to the operator class vector_cos_ops, which does not exist (VectorChord's is
#      vector_cosine_ops), so every 'cos' build fails after the GPU step. One line is patched below.
#   4. cuVS comes from the RAPIDS conda packages (libcuvs 25.12, CUDA 13), as the PGPU build script's TODO suggests.
ARG CUDA_IMAGE=nvidia/cuda:13.1.1-devel-ubuntu24.04
FROM ${CUDA_IMAGE}

ARG PGVECTOR_REF=v0.8.7
ARG VCHORD_VERSION=1.1.1
ARG PGPU_REF=v2.0.0
ARG PGRX_VERSION=0.16.1
ARG LIBCUVS_VERSION=25.12
ARG CUDA_ARCH=120

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl git build-essential clang libclang-dev pkg-config libssl-dev python3-pip bzip2 \
        postgresql-common \
    && printf 'create_main_cluster = false\n' > /etc/postgresql-common/createcluster.conf \
    && apt-get install -y --no-install-recommends postgresql-16 postgresql-server-dev-16 \
    && rm -rf /var/lib/apt/lists/*
# cuvs-sys needs CMake >= 3.30.4 (Ubuntu 24.04 ships 3.28)
RUN pip3 install --break-system-packages 'cmake>=3.30.4' ninja
ENV RUSTUP_HOME=/opt/rust/rustup CARGO_HOME=/opt/rust/cargo PATH=/opt/rust/cargo/bin:/usr/lib/postgresql/16/bin:/usr/local/cuda/bin:$PATH
RUN curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable \
    && rustc --version > /usr/local/share/rustc-version

# pgvector (CPU baselines: HNSW and IVFFlat)
RUN git clone --branch "${PGVECTOR_REF}" --depth 1 https://github.com/pgvector/pgvector.git /tmp/pgvector \
    && make -C /tmp/pgvector -j8 && make -C /tmp/pgvector install && git -C /tmp/pgvector rev-parse HEAD > /usr/local/share/pgvector-commit \
    && rm -rf /tmp/pgvector

# VectorChord: the project's prebuilt PostgreSQL 16 package
RUN curl -fsSL -o /tmp/vchord.deb "https://github.com/tensorchord/VectorChord/releases/download/${VCHORD_VERSION}/postgresql-16-vchord_${VCHORD_VERSION}-1_amd64.deb" \
    && dpkg -i /tmp/vchord.deb && rm /tmp/vchord.deb \
    && (dpkg -s postgresql-16-vchord | grep -E '^(Package|Version)'; ls /usr/lib/postgresql/16/lib | grep -i vchord) > /usr/local/share/vchord-info

# NVIDIA cuVS (libcuvs + C API) from the RAPIDS conda channel, CUDA 13
RUN curl -fsSL https://micro.mamba.pm/api/micromamba/linux-64/latest | tar -xj -C /usr/local bin/micromamba \
    && micromamba create -y -q -p /opt/cuvs -c rapidsai -c conda-forge "libcuvs=${LIBCUVS_VERSION}" "cuda-version=13.1" \
    && micromamba list -p /opt/cuvs 2>/dev/null | grep -E 'libcuvs|libraft|librmm|cuda-version' > /usr/local/share/cuvs-info \
    && micromamba clean -a -y -q \
    && echo /opt/cuvs/lib > /etc/ld.so.conf.d/cuvs.conf && ldconfig

# PGPU, built for PG 16 against upstream pgrx
RUN cargo install cargo-pgrx --version "=${PGRX_VERSION}" --locked
RUN git clone --branch "${PGPU_REF}" --depth 1 https://github.com/EnterpriseDB/pgpu.git /tmp/pgpu \
    && git -C /tmp/pgpu rev-parse HEAD > /usr/local/share/pgpu-commit
RUN cd /tmp/pgpu \
    && sed -i -E "s|^(pgrx(-tests)?) = \{ git = \"https://github.com/EnterpriseDB/pgrx\"[^}]*default-features = false \}|\1 = { version = \"=${PGRX_VERSION}\", default-features = false }|" Cargo.toml \
    && sed -i -E '/^(EPAS|PGE) = /d' Cargo.toml \
    && rm -f Cargo.lock \
    && sed -i 's|let index_metric_type = format!("vector_{distance_operator}_ops");|let index_metric_type = format!("vector_{}_ops", if distance_operator == "cos" { "cosine" } else { distance_operator.as_str() });|' vectorchord-indexing/src/vectorchord_index.rs \
    && grep -n 'let index_metric_type' vectorchord-indexing/src/vectorchord_index.rs \
    && grep -nE '^(pgrx|pgrx-tests|cuvs) ' Cargo.toml
RUN cd /tmp/pgpu \
    && cargo pgrx init --pg16 /usr/lib/postgresql/16/bin/pg_config \
    && CMAKE_PREFIX_PATH=/opt/cuvs CUDAARCHS=${CUDA_ARCH} CUDA_HOME=/usr/local/cuda LD_LIBRARY_PATH=/opt/cuvs/lib BINDGEN_EXTRA_CLANG_ARGS="-I/usr/local/cuda/include" RUSTFLAGS="-L native=/opt/cuvs/lib -L native=/usr/local/cuda/lib64" LIBRARY_PATH=/opt/cuvs/lib:/usr/local/cuda/lib64 \
       cargo pgrx install --release --no-default-features --features pg16 --pg-config /usr/lib/postgresql/16/bin/pg_config \
    && ls /usr/lib/postgresql/16/lib | grep -i pgpu && rm -rf /tmp/pgpu/target /root/.cargo/registry /opt/rust/cargo/registry /opt/rust/cargo/git

ENV PGDATA=/var/lib/postgresql/data/pgdata
COPY common/docker/conf/common.conf /etc/pgbench/common.conf
COPY common/docker/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh && install -d -o postgres -g postgres -m 0700 /var/lib/postgresql/data
USER postgres
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
