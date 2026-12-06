# Build stage for Playwright dependencies
# Keep this Go version equal to the "go" line in go.mod and go.work.
FROM golang:1.26.11-alpine AS builder

# Set up Go environment
ENV PATH="/usr/local/go/bin:${PATH}"

# Use Go proxy for faster downloads
ARG GOPROXY=https://proxy.golang.org,direct
ENV GOPROXY=${GOPROXY}
ENV GOSUMDB=sum.golang.org

WORKDIR /app

# Build metadata (required from CI/CD)
ARG GIT_COMMIT
ARG BUILD_DATE
ARG VERSION

# Install CA certificates, wget, and git (needed for go mod download)
RUN apk add --no-cache ca-certificates wget git

# Copy go mod files first for better caching
COPY go.mod go.sum ./

# Configure go env and download dependencies
RUN go env -w GOPROXY=https://proxy.golang.org,direct \
  && go mod download

# Copy source code
COPY . .

# Build the binary with proper name for Brezel.ai
RUN CGO_ENABLED=0 go build -ldflags="-w -s" -o /usr/bin/brezel-api .

# Final stage - optimized for API + scraping
FROM debian:bookworm-slim

# Runtime environment variables for version tracking (required from CI/CD)
ARG GIT_COMMIT
ARG BUILD_DATE
ARG VERSION
ENV GIT_COMMIT=${GIT_COMMIT}
ENV BUILD_DATE=${BUILD_DATE}
ENV VERSION=${VERSION}

ENV PLAYWRIGHT_BROWSERS_PATH=/opt/browsers
ENV PLAYWRIGHT_DRIVER_PATH=/opt

# Install runtime dependencies for the Playwright Chromium browser.
# "apt-get upgrade" applies the current Debian 12 security updates to the
# packages of the base image. The server builds without --pull, so the base
# image layer can be old.
# There is no system Node.js: playwright-go runs the driver with /opt/node
# (see the next step). The old NodeSource Node.js 20 install was not used and
# brought npm with vulnerable packages (cross-spawn, tar, glob, minimatch).
RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
  && apt-get install -y --no-install-recommends \
  ca-certificates \
  curl \
  wget \
  libnss3 \
  libnspr4 \
  libatk1.0-0 \
  libatk-bridge2.0-0 \
  libcups2 \
  libdrm2 \
  libdbus-1-3 \
  libxkbcommon0 \
  libatspi2.0-0 \
  libx11-6 \
  libxcomposite1 \
  libxdamage1 \
  libxext6 \
  libxfixes3 \
  libxrandr2 \
  libgbm1 \
  libpango-1.0-0 \
  libcairo2 \
  libasound2 \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/*

# Playwright driver for playwright-go v0.5700.1 (Playwright 1.57.0).
# playwright-go downloads its driver zip from playwright*.azureedge.net, and
# these URLs now return HTTP 404. This step makes the same driver layout as the
# official 1.57.0 driver zip, from the npm registry and nodejs.org:
#   /opt/node      the Node.js runtime binary (no npm)
#   /opt/package/  the playwright-core npm package (it has no dependencies)
# playwright-go then finds a current driver and downloads only the browser.
# PLAYWRIGHT_CORE_VERSION must be equal to playwrightCliVersion of the
# playwright-go version in go.mod. Change both together.
ARG PLAYWRIGHT_CORE_VERSION=1.57.0
ARG PLAYWRIGHT_CORE_SHA256=8d2942f575e1b772bae8bd2c4d71f9055bf6581bc79d7001b2b277335b89ef2a
ARG PLAYWRIGHT_NODE_VERSION=24.22.3
ARG PLAYWRIGHT_NODE_SHA256_AMD64=061ec3e3062115705b56b51fa9cc330ab50d34b6969387d4e4b1a50c6809acc2
ARG PLAYWRIGHT_NODE_SHA256_ARM64=261af2af250dfd7e9f25cf151d1b2713a0adf8f10a9ad116c4947f68627affe8
RUN set -eux; \
  arch="$(dpkg --print-architecture)"; \
  case "$arch" in \
    amd64) node_arch=x64; node_sha="$PLAYWRIGHT_NODE_SHA256_AMD64" ;; \
    arm64) node_arch=arm64; node_sha="$PLAYWRIGHT_NODE_SHA256_ARM64" ;; \
    *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \
  esac; \
  node_dir="node-v${PLAYWRIGHT_NODE_VERSION}-linux-${node_arch}"; \
  curl -fsSL --retry 5 -o /tmp/node.tar.gz \
    "https://nodejs.org/dist/v${PLAYWRIGHT_NODE_VERSION}/${node_dir}.tar.gz"; \
  echo "${node_sha}  /tmp/node.tar.gz" | sha256sum -c -; \
  tar -xzf /tmp/node.tar.gz -C /tmp "${node_dir}/bin/node" "${node_dir}/LICENSE"; \
  mkdir -p /opt; \
  mv "/tmp/${node_dir}/bin/node" /opt/node; \
  mv "/tmp/${node_dir}/LICENSE" /opt/LICENSE; \
  curl -fsSL --retry 5 -o /tmp/playwright-core.tgz \
    "https://registry.npmjs.org/playwright-core/-/playwright-core-${PLAYWRIGHT_CORE_VERSION}.tgz"; \
  echo "${PLAYWRIGHT_CORE_SHA256}  /tmp/playwright-core.tgz" | sha256sum -c -; \
  tar -xzf /tmp/playwright-core.tgz -C /opt; \
  rm -rf /tmp/node.tar.gz /tmp/playwright-core.tgz "/tmp/${node_dir}"; \
  /opt/node /opt/package/cli.js --version

# Non-root runtime user. Created before Playwright install so the browser cache
# is owned by uid 1001 — Playwright fails opaquely when the cache UID differs
# from the running process. /opt is the PLAYWRIGHT_DRIVER_PATH, /opt/browsers
# is the PLAYWRIGHT_BROWSERS_PATH. /data is the canonical runtime data volume
# mount (matches DATA_FOLDER=/data and the compose mount target). The directory
# MUST exist in the image and be owned by brezel:1001 — when Docker mounts a
# named volume onto a path that doesn't exist in the image, the runtime auto-
# creates the mount point as root:root, blocking the brezel user from writing.
RUN groupadd --system --gid 1001 brezel \
  && useradd --system --uid 1001 --gid 1001 --no-create-home --shell /usr/sbin/nologin brezel \
  && mkdir -p /opt/browsers /data /logs \
  && chown -R brezel:brezel /opt /data /logs

COPY --from=builder --chown=brezel:brezel /usr/bin/brezel-api /usr/bin/

# Copy migrations directory (root-owned, world-readable — fine for the brezel runtime user)
COPY scripts/migrations /scripts/migrations

USER brezel:brezel

# Install the Playwright browser (Chromium) as the brezel user so the cache UID
# matches the runtime UID. The driver is already in /opt (see above), so
# playwright-go does not download it.
RUN PLAYWRIGHT_INSTALL_ONLY=1 brezel-api

# Expose the web server port
EXPOSE 8080

# Health check for container orchestration
HEALTHCHECK --interval=30s --timeout=10s --start-period=40s --retries=3 \
  CMD curl -f http://localhost:8080/health || exit 1

# Default to web mode for API server (concurrency auto-detected)
ENTRYPOINT ["brezel-api"]
CMD ["-web"]
