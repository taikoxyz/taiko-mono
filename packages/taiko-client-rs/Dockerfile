# syntax=docker/dockerfile:1.20@sha256:26147acbda4f14c5add9946e2fd2ed543fc402884fd75146bd342a7f6271dc1d

ARG ALETHIA_RETH_IMAGE=execution-source
ARG TARGETARCH

FROM rust:1.99.0-bookworm AS execution-build
RUN apt-get update && apt-get install -y git libclang-dev pkg-config build-essential && \
    rm -rf /var/lib/apt/lists/*
WORKDIR /execution
RUN git init . && git remote add origin https://github.com/taikoxyz/alethia-reth.git && \
    git fetch --depth=1 origin f022efafb2517716c692f7c052f17d7e30f7d215 && \
    git checkout --detach FETCH_HEAD && \
    test "$(git rev-parse HEAD)" = f022efafb2517716c692f7c052f17d7e30f7d215
ARG CARGO_BUILD_JOBS=2
ARG TARGETARCH
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=private \
    --mount=type=cache,target=/usr/local/cargo/git,sharing=private \
    --mount=type=cache,id=etna-execution-bookworm-${TARGETARCH},target=/execution/target \
    CARGO_BUILD_JOBS="$CARGO_BUILD_JOBS" cargo build --release --locked -p alethia-reth-bin && \
    cp target/release/alethia-reth /alethia-reth

FROM debian:bookworm-slim AS execution-source
RUN apt-get update && apt-get install -y jq curl ca-certificates && \
    rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=execution-build /alethia-reth ./alethia-reth

FROM ${ALETHIA_RETH_IMAGE} AS execution-runtime

# CONS-3.1-1: validators run the official upstream executable. On linux/amd64 it is
# /usr/bin/cometbft of the official v0.40.1 image, pinned by its platform manifest digest and by
# the executable digest comet-manifest.json records; the supervisor checks that digest again
# before every Comet start.
FROM --platform=linux/amd64 cometbft/cometbft:v0.40.1@sha256:58bdcbd31707e85ed61719da3954a5bff7c5344e489a20ca27f79b738baae435 AS comet-amd64
RUN echo "a80afbf63868df45e8f06a3cb868068f388e40a5e0a28fcfff2c89ee1cbf5e81  /usr/bin/cometbft" | sha256sum -c -

# Upstream published no arm64 executable for v0.40.1: the release has no assets, and the
# official arm64 image holds the x86-64 one (comet-manifest.json). This unmodified stock source
# build only keeps arm64 development images complete; it is not the official executable, so the
# validator supervisor refuses to start it.
FROM golang:1.27.2@sha256:820153096fda4de6ac1b7194d12e416b7dd8f4e9a33d17e0345b111b945162d8 AS comet-arm64
ARG TARGETPLATFORM
ARG TARGETARCH
WORKDIR /cometbft
RUN test "$TARGETPLATFORM" = "linux/$TARGETARCH" && test "$TARGETARCH" = arm64 && \
    git init . && \
    git remote add origin https://github.com/cometbft/cometbft.git && \
    git fetch --depth=1 origin 22a34944f1b94d090d8a485433716cea8029a596 && \
    git checkout --detach FETCH_HEAD && \
    test "$(git rev-parse HEAD)" = 22a34944f1b94d090d8a485433716cea8029a596 && \
    test -z "$(git status --porcelain)" && \
    TARGETPLATFORM="$TARGETPLATFORM" GOOS=linux GOARCH="$TARGETARCH" CGO_ENABLED=0 make build-linux && \
    test -z "$(git status --porcelain)" && \
    cp build/cometbft /usr/bin/cometbft

FROM comet-${TARGETARCH} AS comet

FROM golang:1.27.2@sha256:820153096fda4de6ac1b7194d12e416b7dd8f4e9a33d17e0345b111b945162d8 AS signer-build
WORKDIR /signer
COPY packages/taiko-client-rs/tools/etna-signer/go.mod packages/taiko-client-rs/tools/etna-signer/go.sum ./
RUN go mod download
COPY packages/taiko-client-rs/tools/etna-signer/*.go ./
COPY packages/taiko-client-rs/tools/etna-signer/cmd ./cmd
COPY packages/taiko-client-rs/tools/etna-signer/internal ./internal
RUN CGO_ENABLED=0 go build -mod=readonly -trimpath -buildvcs=false -ldflags="-s -w -buildid=" -o /etna-signer . && \
    CGO_ENABLED=0 go build -mod=readonly -trimpath -buildvcs=false -ldflags="-s -w -buildid=" -o /etna-comet-import ./cmd/etna-comet-import

FROM lukemathwalker/cargo-chef:0.1.78-rust-1.99.0-bookworm@sha256:2ee6e8edf0b91b5a7295071299596601710bccb243bd9735e0b9abf6e114582b AS planner
WORKDIR /app
COPY packages/taiko-client-rs/Cargo.toml packages/taiko-client-rs/Cargo.lock packages/taiko-client-rs/rust-toolchain.toml ./
COPY --parents packages/taiko-client-rs/./bin/client/Cargo.toml packages/taiko-client-rs/./bin/client/src \
    packages/taiko-client-rs/./crates/*/Cargo.toml packages/taiko-client-rs/./crates/*/src \
    packages/taiko-client-rs/./crates/lander/tests/fixtures/contracts/EtnaInbox.json ./
RUN cargo chef prepare --recipe-path /recipe.json

FROM rust:1.99.0-bookworm AS rust-base
WORKDIR /app
RUN apt-get update && apt-get install -y git libclang-dev pkg-config curl build-essential && \
    rm -rf /var/lib/apt/lists/*

FROM rust-base AS el-import-build
COPY packages/taiko-client-rs/tools/etna-el-import/Cargo.toml packages/taiko-client-rs/tools/etna-el-import/Cargo.lock ./
COPY packages/taiko-client-rs/tools/etna-el-import/src ./src
ARG TARGETARCH
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=private \
    --mount=type=cache,target=/usr/local/cargo/git,sharing=private \
    --mount=type=cache,id=etna-el-import-bookworm-${TARGETARCH},target=/app/target \
    cargo build --release --locked -j 2 --bin etna-el-import && \
    cp target/release/etna-el-import /tmp/etna-el-import

FROM rust-base AS build
COPY --from=planner /usr/local/cargo/bin/cargo-chef /usr/local/cargo/bin/
COPY --from=planner /recipe.json ./
ARG CARGO_BUILD_JOBS=2
# Keep target in the layer so the registry cache can restore dependencies on a fresh runner.
RUN cargo chef cook --release --locked -p taiko-client --bin taiko-client
COPY --from=planner /app/ ./
RUN cargo build --release --locked -p taiko-client --bin taiko-client

FROM ubuntu:24.04 AS runtime-tools

RUN apt-get update && \
  apt-get install -y jq curl python3 libstdc++6 && \
  rm -rf /var/lib/apt/lists/* && \
  groupadd --gid 10001 etna-comet && \
  useradd --uid 10001 --gid 10001 --no-create-home etna-comet

WORKDIR /app

COPY --from=signer-build /etna-signer ./etna-signer
COPY --from=signer-build /etna-comet-import ./etna-comet-import
COPY --from=execution-runtime /app/alethia-reth ./alethia-reth
COPY --from=el-import-build /tmp/etna-el-import ./etna-el-import

COPY --from=comet /usr/bin/cometbft /usr/bin/cometbft
COPY packages/taiko-client-rs/comet-manifest.json /app/comet-manifest.json
COPY packages/taiko-client-rs/script/etna_validator.py /app/script/etna_validator.py
COPY packages/taiko-client-rs/script/start_etna_validator.sh /app/script/start_etna_validator.sh
COPY packages/taiko-client-rs/script/start_etna_full_node.py /app/script/start_etna_full_node.py
COPY packages/taiko-client-rs/script/etna_comet_guard.py /app/script/etna_comet_guard.py
ENV ETNA_SIGNER_BIN=/app/etna-signer ETNA_EL_IMPORT_BIN=/app/etna-el-import ETNA_EL_BIN=/app/alethia-reth ETNA_COMET_UID=10001 ETNA_COMET_GID=10001

FROM runtime-tools
COPY --from=build /app/target/release/taiko-client ./taiko-client
ENTRYPOINT ["./taiko-client"]
