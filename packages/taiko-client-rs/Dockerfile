# syntax=docker/dockerfile:1.20@sha256:26147acbda4f14c5add9946e2fd2ed543fc402884fd75146bd342a7f6271dc1d

FROM golang:1.27.2@sha256:820153096fda4de6ac1b7194d12e416b7dd8f4e9a33d17e0345b111b945162d8 AS etna-comet-build
WORKDIR /etna-comet
COPY packages/taiko-client-rs/tools/etna-comet/go.mod packages/taiko-client-rs/tools/etna-comet/go.sum ./
RUN go mod download
COPY packages/taiko-client-rs/tools/etna-comet/ ./
RUN CGO_ENABLED=0 go build -mod=readonly -trimpath -buildvcs=false -ldflags="-s -w -buildid=" -o /etna-comet-bin .

FROM lukemathwalker/cargo-chef:0.1.78-rust-1.99.0-bookworm@sha256:2ee6e8edf0b91b5a7295071299596601710bccb243bd9735e0b9abf6e114582b AS planner
WORKDIR /app
COPY packages/taiko-client-rs/Cargo.toml packages/taiko-client-rs/Cargo.lock packages/taiko-client-rs/rust-toolchain.toml ./
COPY --parents packages/taiko-client-rs/./bin/client/Cargo.toml packages/taiko-client-rs/./bin/client/src \
    packages/taiko-client-rs/./crates/*/Cargo.toml packages/taiko-client-rs/./crates/*/src \
    ./
COPY packages/protocol/contracts/layer1/etna/iface/IEtnaInbox.sol /protocol/contracts/layer1/etna/iface/
RUN cargo chef prepare --recipe-path /recipe.json

FROM rust:1.99.0-bookworm AS build
WORKDIR /app
RUN apt-get update && apt-get install -y git libclang-dev pkg-config curl build-essential && \
    rm -rf /var/lib/apt/lists/*
COPY --from=planner /usr/local/cargo/bin/cargo-chef /usr/local/cargo/bin/
COPY --from=planner /recipe.json ./
ARG CARGO_BUILD_JOBS=2
# Keep target in the layer so the registry cache can restore dependencies on a fresh runner.
RUN cargo chef cook --release --locked -p taiko-client --bin taiko-client
COPY --from=planner /app/ ./
COPY --from=planner /protocol /protocol
RUN cargo build --release --locked -p taiko-client --bin taiko-client

FROM ubuntu:24.04 AS runtime-tools

RUN apt-get update && \
  apt-get install -y jq curl libstdc++6 && \
  rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY --from=etna-comet-build /etna-comet-bin ./etna-comet

FROM runtime-tools
COPY --from=build /app/target/release/taiko-client ./taiko-client
ENTRYPOINT ["./taiko-client"]
