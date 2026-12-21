# === Builder stage: Go-based tools ===
# Compiles Go-based tools (shfmt, tflint, terraform-docs, trivy, gitleaks)
FROM golang:1.27-bookworm AS go-builder

ARG TARGETARCH
ENV GOTOOLCHAIN=auto

# Install shfmt
RUN go install mvdan.cc/sh/v3/cmd/shfmt@latest

# Install tflint
RUN go install github.com/terraform-linters/tflint@latest

# Install terraform-docs
RUN go install github.com/terraform-docs/terraform-docs@latest

# Install gitleaks from official release binaries.
# Compiling via `go install` under QEMU for linux/arm64 OOMs/fails the
# multi-arch GHCR build (2026-08-31 run 33391871123 / issue #60). Official
# binaries are already version-stamped; checksums come from the release.
ARG GITLEAKS_VERSION=v8.30.0
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) _arch=x64 ;; \
      arm64) _arch=arm64 ;; \
      *) echo "unsupported TARGETARCH=${TARGETARCH}"; exit 1 ;; \
    esac; \
    _ver="${GITLEAKS_VERSION#v}"; \
    _base="https://github.com/gitleaks/gitleaks/releases/download/${GITLEAKS_VERSION}"; \
    _tar="gitleaks_${_ver}_linux_${_arch}.tar.gz"; \
    mkdir -p /go/bin; \
    curl -fsSL -o "/tmp/${_tar}" "${_base}/${_tar}"; \
    curl -fsSL -o /tmp/gitleaks_checksums.txt "${_base}/gitleaks_${_ver}_checksums.txt"; \
    grep " ${_tar}\$" /tmp/gitleaks_checksums.txt | (cd /tmp && sha256sum -c -); \
    tar -xz -C /go/bin --no-same-owner -f "/tmp/${_tar}" gitleaks; \
    rm -f "/tmp/${_tar}" /tmp/gitleaks_checksums.txt; \
    /go/bin/gitleaks version

# Install golangci-lint v2
RUN go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@latest

# Install gofumpt
RUN go install mvdan.cc/gofumpt@latest

# Install govulncheck
RUN go install golang.org/x/vuln/cmd/govulncheck@latest

# Install kustomize (Kubernetes manifest overlay tool)
RUN go install sigs.k8s.io/kustomize/kustomize/v5@latest

# Install kubeconform (Kubernetes manifest schema validation)
RUN go install github.com/yannh/kubeconform/cmd/kubeconform@latest

# === Rust builder stage ===
# Provides Rust toolchain (rustup + cargo + rustc + clippy + rustfmt) and
# installs cargo-audit and cargo-deny via cargo-binstall.
FROM rust:1-slim-bookworm AS rust-builder
RUN rustup component add clippy rustfmt
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*
RUN curl -L --proto '=https' --tlsv1.2 -sSf \
      https://raw.githubusercontent.com/cargo-bins/cargo-binstall/main/install-from-binstall-release.sh \
    | bash
RUN cargo binstall --no-confirm cargo-audit cargo-deny

# === Swift builder stage ===
# Builds swift-format and SwiftLint from source. SwiftLint 0.58.0 publishes an
# amd64 Linux binary only, and compiling it under QEMU segfaults (run
# 50816876858, issue #81). The publish workflow builds linux/arm64 on a native
# arm64 runner instead of emulating this stage.
FROM swift:6.4-bookworm AS swift-builder
RUN git clone --depth 1 --branch 602.0.0 https://github.com/swiftlang/swift-format.git /tmp/swift-format \
    && cd /tmp/swift-format \
    && swift build -c release \
    && install -m 755 .build/release/swift-format /usr/local/bin/swift-format \
    && rm -rf /tmp/swift-format
RUN git clone --depth 1 --branch 0.58.0 https://github.com/realm/SwiftLint.git /tmp/SwiftLint \
    && cd /tmp/SwiftLint \
    && swift build -c release \
    && install -m 755 .build/release/swiftlint /usr/local/bin/swiftlint \
    && rm -rf /tmp/SwiftLint

# === Ruby builder stage ===
# Provides Ruby 4.0 toolchain plus installed gems (rubocop, reek, brakeman,
# bundler-audit, rspec, sorbet). Debian bookworm ships Ruby 3.1 which cannot
# parse modern Rails 7+ Gemfiles (`platforms: %i[mri windows]`) — see #25.
FROM ruby:4.0-slim-bookworm AS ruby-builder
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential git \
    && rm -rf /var/lib/apt/lists/*
COPY lib/ /opt/devrail/lib/
COPY scripts/install-ruby.sh /opt/devrail/scripts/install-ruby.sh
RUN bash /opt/devrail/scripts/install-ruby.sh

# === JDK builder stage ===
# Provides JDK 21 for Kotlin tooling (ktlint, detekt, Gradle)
FROM eclipse-temurin:24-jdk AS jdk-builder

# === Node.js base: provides Node runtime for JS/TS tooling ===
FROM node:26-bookworm-slim AS node-base

# === Final stage ===
FROM debian:bookworm-slim AS runtime

ARG TARGETARCH
# Image semver, written into /opt/devrail/VERSION so the plugin loader can
# enforce `devrail_min_version` (Story 13.2). Defaults to 0.0.0-dev for local
# builds; CI/release passes `--build-arg DEVRAIL_VERSION=$(git describe ...)`.
ARG DEVRAIL_VERSION=0.0.0-dev

LABEL org.opencontainers.image.source="https://github.com/devrail-dev/dev-toolchain"
LABEL org.opencontainers.image.description="DevRail developer toolchain container"
LABEL org.opencontainers.image.licenses="MIT"
LABEL org.opencontainers.image.version="${DEVRAIL_VERSION}"

# Base system dependencies. `apt-get upgrade` pulls security-patched
# versions of packages already in the base image (libcap2, libsystemd0,
# libudev1, etc.) — without it, Trivy's blocking OS-package scan rejects
# the build when Debian publishes a CVE fix before the base-image
# manifest catches up. Same layer as `install` to keep image size down.
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends \
        bash \
        ca-certificates \
        curl \
        git \
        gnupg \
        jq \
        make \
        python3 \
        python3-pip \
        python3-venv \
        build-essential \
        libyaml-dev \
        shellcheck \
        unzip \
        wget \
    && rm -rf /var/lib/apt/lists/*

# Install yq for YAML parsing in Makefile language detection
ARG YQ_VERSION=v4.44.1
RUN ARCH="$(dpkg --print-architecture)" && \
    curl -fsSL "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_${ARCH}" \
      -o /usr/local/bin/yq && \
    chmod +x /usr/local/bin/yq

# Install git-cliff for changelog generation from conventional commits
ARG GIT_CLIFF_VERSION=2.12.0
RUN ARCH="$(uname -m)" && \
    curl -fsSL "https://github.com/orhun/git-cliff/releases/download/v${GIT_CLIFF_VERSION}/git-cliff-${GIT_CLIFF_VERSION}-${ARCH}-unknown-linux-gnu.tar.gz" \
      -o /tmp/git-cliff.tar.gz && \
    tar xzf /tmp/git-cliff.tar.gz -C /tmp && \
    mv /tmp/git-cliff-${GIT_CLIFF_VERSION}/git-cliff /usr/local/bin/git-cliff && \
    chmod +x /usr/local/bin/git-cliff && \
    rm -rf /tmp/git-cliff*

# Copy shared libraries
COPY lib/ /opt/devrail/lib/

# Copy install scripts
COPY scripts/ /opt/devrail/scripts/

# Copy default configuration files
COPY config/ /opt/devrail/config/

# Record image version for the plugin loader (Story 13.2). Read by
# lib/version.sh:get_devrail_version. Local builds default to 0.0.0-dev,
# which version_gte treats as "unknown" and lets pass.
RUN printf '%s' "${DEVRAIL_VERSION}" >/opt/devrail/VERSION

# Copy Node.js runtime from node-base (required for ESLint, Prettier, tsc, vitest)
COPY --from=node-base /usr/local/bin/node /usr/local/bin/node
COPY --from=node-base /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -sf ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm && \
    ln -sf ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx

# Copy Rust toolchain from rust-builder (rustup + cargo + rustc + clippy + rustfmt + cargo-audit + cargo-deny)
COPY --from=rust-builder /usr/local/rustup /usr/local/rustup
COPY --from=rust-builder /usr/local/cargo /usr/local/cargo
ENV RUSTUP_HOME=/usr/local/rustup
ENV CARGO_HOME=/usr/local/cargo

# Copy Swift toolchain from swift-builder (selective: binaries + runtime libs + swift-format)
COPY --from=swift-builder /usr/bin/swift /usr/bin/swiftc /usr/bin/swift-build /usr/bin/swift-test /usr/bin/swift-package /usr/bin/swift-run /usr/local/swift/bin/
COPY --from=swift-builder /usr/lib/swift /usr/local/swift/lib/swift
COPY --from=swift-builder /usr/lib/swift_static /usr/local/swift/lib/swift_static
COPY --from=swift-builder /usr/local/bin/swift-format /usr/local/bin/swift-format
COPY --from=swift-builder /usr/local/bin/swiftlint /usr/local/bin/swiftlint

# Copy JDK 21 from jdk-builder (required for Kotlin tooling: ktlint, detekt, Gradle)
COPY --from=jdk-builder /opt/java/openjdk /opt/java/openjdk
ENV JAVA_HOME=/opt/java/openjdk

# Copy Ruby 4.0 toolchain + installed gems from ruby-builder.
# Mirrors the official ruby:4.0-slim-bookworm layout: binaries in /usr/local/bin,
# stdlib in /usr/local/lib/ruby, headers in /usr/local/include, and gems
# (rubocop, reek, brakeman, bundler-audit, rspec, sorbet) in /usr/local/bundle.
COPY --from=ruby-builder /usr/local/bin/ruby /usr/local/bin/ruby
COPY --from=ruby-builder /usr/local/bin/gem /usr/local/bin/gem
COPY --from=ruby-builder /usr/local/bin/bundle /usr/local/bin/bundle
COPY --from=ruby-builder /usr/local/bin/bundler /usr/local/bin/bundler
COPY --from=ruby-builder /usr/local/bin/irb /usr/local/bin/irb
COPY --from=ruby-builder /usr/local/bin/rake /usr/local/bin/rake
COPY --from=ruby-builder /usr/local/bin/erb /usr/local/bin/erb
COPY --from=ruby-builder /usr/local/bin/rdoc /usr/local/bin/rdoc
COPY --from=ruby-builder /usr/local/bin/ri /usr/local/bin/ri
COPY --from=ruby-builder /usr/local/bin/racc /usr/local/bin/racc
COPY --from=ruby-builder /usr/local/lib/ruby /usr/local/lib/ruby
COPY --from=ruby-builder /usr/local/lib/libruby.so.4.0 /usr/local/lib/libruby.so.4.0
COPY --from=ruby-builder /usr/local/include/ruby-4.0.0 /usr/local/include/ruby-4.0.0
COPY --from=ruby-builder /usr/local/bundle /usr/local/bundle
RUN ln -sf libruby.so.4.0 /usr/local/lib/libruby.so.4.0.0 \
    && ln -sf libruby.so.4.0 /usr/local/lib/libruby.so \
    && ldconfig
# Bundler envvars. We DO NOT export BUNDLE_PATH at runtime — Bundler's
# precedence is envvar > project `.bundle/config`, which silently
# overrides a consumer's `BUNDLE_PATH: vendor/bundle` and breaks
# `bundle exec` for project-pinned gems (Issue #42). With BUNDLE_PATH
# unset, Bundler falls back to GEM_HOME — direct `rubocop` / `reek` /
# `rspec` invocations from `/usr/local/bundle/bin` (already on PATH)
# still resolve the container's bundled gems, and `bundle exec` in a
# consumer project honours the project's `.bundle/config`.
ENV GEM_HOME=/usr/local/bundle
ENV BUNDLE_SILENCE_ROOT_WARNING=1
ENV BUNDLE_APP_CONFIG=/usr/local/bundle

# Set up environment (consolidated PATH — all language runtimes in one line)
ENV PATH="/opt/devrail/bin:/usr/local/bundle/bin:/usr/local/cargo/bin:/usr/local/go/bin:/usr/local/swift/bin:/opt/java/openjdk/bin:${PATH}"
ENV DEVRAIL_LIB="/opt/devrail/lib"

# Copy Go SDK from builder (required at runtime by golangci-lint, govulncheck)
COPY --from=go-builder /usr/local/go /usr/local/go

# Copy Go-built binaries from builder
COPY --from=go-builder /go/bin/shfmt /usr/local/bin/shfmt
COPY --from=go-builder /go/bin/tflint /usr/local/bin/tflint
COPY --from=go-builder /go/bin/terraform-docs /usr/local/bin/terraform-docs
COPY --from=go-builder /go/bin/gitleaks /usr/local/bin/gitleaks
COPY --from=go-builder /go/bin/golangci-lint /usr/local/bin/golangci-lint
COPY --from=go-builder /go/bin/gofumpt /usr/local/bin/gofumpt
COPY --from=go-builder /go/bin/govulncheck /usr/local/bin/govulncheck
COPY --from=go-builder /go/bin/kustomize /usr/local/bin/kustomize
COPY --from=go-builder /go/bin/kubeconform /usr/local/bin/kubeconform

# Run per-language install scripts
RUN bash /opt/devrail/scripts/install-python.sh
RUN bash /opt/devrail/scripts/install-bash.sh
RUN bash /opt/devrail/scripts/install-terraform.sh
RUN bash /opt/devrail/scripts/install-ansible.sh
# Ruby tooling is installed in the ruby-builder stage and COPY'd above
RUN bash /opt/devrail/scripts/install-go.sh
RUN bash /opt/devrail/scripts/install-javascript.sh
RUN bash /opt/devrail/scripts/install-rust.sh
RUN bash /opt/devrail/scripts/install-swift.sh
RUN bash /opt/devrail/scripts/install-kotlin.sh
RUN bash /opt/devrail/scripts/install-universal.sh

# Allow git operations on mounted workspaces with different ownership
RUN git config --global --add safe.directory '*'

WORKDIR /workspace
