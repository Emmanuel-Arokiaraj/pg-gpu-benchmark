# One image for BOTH instances. The CPU instance does not preload pg_strom
# (docker/conf/role-cpu.conf); everything else is identical.
# Build context is the repository root (see compose.yml and ../.dockerignore).
ARG CUDA_IMAGE=nvidia/cuda:13.2.1-devel-ubuntu24.04
FROM ${CUDA_IMAGE}

# PG-Strom commit or tag. 0beff1d fixes upstream issue #1059 (nvcc mis-optimised __Fetch(),
# which caused CUDA_ERROR_MISALIGNED_ADDRESS and a wedged GPU service under parallel GpuScan).
ARG PGSTROM_REF=0beff1d49d468f320d2e35852117143e788f42dd
ARG BUILD_JOBS=8
# PG-Strom master requires libarrow/libparquet >= 23 (arrow_meta.cpp); pin an exact version.
ARG ARROW_VERSION=23.0.1-1

RUN apt-get update \
    && apt-get install -y --no-install-recommends postgresql-common \
    && printf 'create_main_cluster = false\n' > /etc/postgresql-common/createcluster.conf \
    && apt-get install -y --no-install-recommends \
        build-essential ca-certificates clang-18 curl git llvm-18 \
        libelf-dev libnuma-dev libssl-dev liblz4-dev libzstd-dev zlib1g-dev \
        libcurl4-openssl-dev ruby procps \
        postgresql-16 postgresql-server-dev-16 \
    && rm -rf /var/lib/apt/lists/*

# arrow_fdw / parquet support needs the Apache Arrow C++ headers (not packaged by Ubuntu).
RUN curl -fsSL -o /tmp/arrow-apt.deb \
        https://packages.apache.org/artifactory/arrow/ubuntu/apache-arrow-apt-source-latest-noble.deb \
    && apt-get update \
    && apt-get install -y --no-install-recommends /tmp/arrow-apt.deb \
    && apt-get update \
    && apt-get install -y --no-install-recommends libarrow-dev=${ARROW_VERSION} libparquet-dev=${ARROW_VERSION} \
    && rm -f /tmp/arrow-apt.deb && rm -rf /var/lib/apt/lists/*

COPY phase1-readonly-pgstrom/docker/patches /tmp/patches
# Patches are applied on top of the pinned commit (see docker/patches/*.patch for why).
RUN git clone https://github.com/heterodb/pg-strom.git /tmp/pg-strom \
    && git -C /tmp/pg-strom checkout "${PGSTROM_REF}" \
    && for p in /tmp/patches/*.patch; do git -C /tmp/pg-strom apply "$p"; done \
    && git -C /tmp/pg-strom rev-parse HEAD > /usr/local/share/pg-strom-commit \
    && make -C /tmp/pg-strom/src -j"${BUILD_JOBS}" PG_CONFIG=/usr/lib/postgresql/16/bin/pg_config \
    && make -C /tmp/pg-strom/src PG_CONFIG=/usr/lib/postgresql/16/bin/pg_config install \
    && rm -rf /tmp/pg-strom

ENV PATH="/usr/lib/postgresql/16/bin:/usr/local/cuda/bin:${PATH}"
ENV PGDATA=/var/lib/postgresql/data/pgdata

COPY common/docker/conf/common.conf /etc/pgbench/common.conf
COPY common/docker/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh \
    && install -d -o postgres -g postgres -m 0700 /var/lib/postgresql/data

USER postgres
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
