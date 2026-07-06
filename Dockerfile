# syntax=docker/dockerfile:1.7
#
# V_VERSION pins the exact vlang/v commit the toolchain is built from. V's
# own bootstrap (`make`) always builds against the *latest* `vlang/vc`
# bootstrap-C snapshot (there is no way to pin that independently — see
# vlang/v's GNUmakefile `latest_vc` target), so pinning an old dated
# `weekly.*` tag here can fail to bootstrap once `vc` has moved past it
# (verified: `weekly.2026.08` fails with "invalid $if condition: unknown
# indent `native`" against a current `vc`). Pinning a specific commit hash
# of `v` that is current/close to `vc`'s HEAD keeps the bootstrap working
# while still being an explicit, non-floating pin (not the `master` branch
# name) per the "pin to an exact commit/tag" guidance this design follows.
ARG V_VERSION=6c94ce05b1820e552aa1369a884d5b089f2177ef

FROM debian:bookworm-slim AS v-toolchain
ARG V_VERSION
RUN apt-get update && apt-get install -y --no-install-recommends \
      git ca-certificates gcc make gcc-mingw-w64-x86-64 libgc-dev \
    && rm -rf /var/lib/apt/lists/*
RUN mkdir /opt/v && cd /opt/v \
    && git init -q \
    && git remote add origin https://github.com/vlang/v \
    && git fetch --depth=1 origin ${V_VERSION} -q \
    && git checkout -q FETCH_HEAD \
    && make
ENV PATH="/opt/v:${PATH}"

FROM v-toolchain AS test
WORKDIR /src
COPY . .
RUN v test .
RUN v vet .

FROM v-toolchain AS build
WORKDIR /src
COPY . .
RUN mkdir -p /out \
    && v -shared -o /out/yamux_linux.so . \
    && v -os windows -shared -o /out/yamux_windows.dll .

FROM scratch AS artifacts
COPY --from=build /out /
