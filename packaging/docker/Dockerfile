# syntax=docker/dockerfile:1.19

##= BUILDER =##
FROM crystallang/crystal:1.22.3-alpine AS builder
WORKDIR /noir
RUN apk add --no-cache sqlite-static

# The Crystal Alpine image includes git and the static YAML library.
COPY shard.yml shard.lock ./
RUN shards install --production

# Cache native objects independently of Crystal edits and release flags.
# Keep the original C sources with their objects so build.sh's timestamp
# checks still hit on a fresh checkout with newer file mtimes.
COPY --exclude=*.cr src/ext/tree_sitter/ src/ext/tree_sitter/
RUN sh src/ext/tree_sitter/build.sh >/dev/null
COPY --exclude=ext/tree_sitter/runtime --exclude=ext/tree_sitter/grammars src/ src/

# `--release` is ~10x the compile time of a plain build (most of a 14-minute
# image build). CI's pull-request image checks pass NOIR_BUILD_FLAGS= to skip
# it: they prove the Dockerfile, static link and entrypoint, not optimizer
# output. Published images keep the default.
ARG NOIR_BUILD_FLAGS="--release"
ARG TARGETARCH
# Plain CI builds use one LLVM module and collect more frequently to keep
# compiler memory within native ARM runner limits. Explicit release flags
# retain their existing compilation path.
RUN --mount=type=cache,id=noir-crystal-${TARGETARCH},target=/root/.cache/crystal,sharing=locked \
    if [ -z "$NOIR_BUILD_FLAGS" ]; then \
        set -- --single-module; \
        export GC_MARKERS=2 GC_FREE_SPACE_DIVISOR=16; \
    else \
        set --; \
    fi; \
    shards build --local "$@" $NOIR_BUILD_FLAGS --no-debug --production --static && \
    strip --strip-unneeded bin/noir
# Ref: https://crystal-lang.org/reference/1.15/guides/static_linking.html

##= RUNNER =##
FROM debian:13-slim

# Standard OCI labels
LABEL org.opencontainers.image.title="OWASP Noir"
LABEL org.opencontainers.image.version="1.6.0"
LABEL org.opencontainers.image.description="Hunt every Endpoint in your code, expose Shadow APIs, map the Attack Surface."
LABEL org.opencontainers.image.authors="Noir Team (@hahwul, @ksg97031)"
LABEL org.opencontainers.image.source=https://github.com/owasp-noir/noir
LABEL org.opencontainers.image.documentation="https://owasp-noir.github.io/noir/"
LABEL org.opencontainers.image.licenses=MIT

# GitHub Action labels — the published image doubles as the action
# runtime so `action.yml` can `docker run` it directly instead of
# building a sibling Dockerfile on every workflow invocation.
LABEL "com.github.actions.name"="OWASP Noir Action"
LABEL "com.github.actions.description"="Hunt every Endpoint in your code, expose Shadow APIs, map the Attack Surface."
LABEL "com.github.actions.icon"="search"
LABEL "com.github.actions.color"="purple"

# Runtime deps:
#   * jq — entrypoint.sh parses noir's JSON output to populate the
#     `endpoints` / `passive_results` action outputs.
#   * ca-certificates — needed when noir or downstream tooling needs to
#     hit HTTPS endpoints from inside the container.
#   * git — `--diff-ref` checks the compared revision out of the mounted
#     repository with git plumbing.
RUN apt-get update && \
    apt-get install -y --no-install-recommends jq ca-certificates git && \
    apt-get clean && rm -rf /var/lib/apt/lists/*

# Image-baked default ruleset. `noir scan -P` resolves to this when the
# user's $NOIR_HOME/passive_rules tree is empty — see
# PassiveRulesUpdater.effective_rules_path. Users who want fresh rules
# can still pull the upstream repo into their config dir or pass
# `--passive-scan-path`.
# BuildKit resolves the upstream HEAD independently of compilation and
# leaves out .git. A rules update only replaces this layer.
ADD --link https://github.com/owasp-noir/noir-passive-rules.git /opt/noir/passive_rules/
COPY --link --chmod=755 github-action/entrypoint.sh /entrypoint.sh
COPY --link --from=builder /noir/bin/noir /usr/local/bin/noir

# Default to `noir` so `docker run ghcr.io/owasp-noir/noir` keeps the
# CLI-as-usual behaviour. The GitHub Action composite invokes
# `docker run … /entrypoint.sh` explicitly so the action path doesn't
# rely on the ENTRYPOINT here.
CMD ["noir"]
