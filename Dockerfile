# syntax=docker/dockerfile:1

ARG GO_VERSION=1.25
ARG ALPINE_VERSION=3.21
ARG XRAY_VERSION=v26.2.6

# ---------- Stage 1: Build static Go control plane + embedded Web UI ----------
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-alpine${ALPINE_VERSION} AS builder

ARG TARGETOS
ARG TARGETARCH

WORKDIR /src

# Copy module manifest first for optimal BuildKit layer caching
COPY go.mod ./
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download

COPY cmd/ ./cmd/
COPY internal/ ./internal/

RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=${TARGETOS:-linux} GOARCH=${TARGETARCH:-amd64} \
    go build -trimpath -ldflags="-s -w" -o /out/kingstealth ./cmd/kingstealth

# ---------- Stage 2: Fetch pinned Xray-core binary + geoip/geosite assets -----
FROM --platform=$BUILDPLATFORM alpine:${ALPINE_VERSION} AS xray-fetch

ARG TARGETARCH
ARG XRAY_VERSION

WORKDIR /tmp/xray

RUN --mount=type=cache,target=/etc/apk/cache,sharing=locked \
    apk add curl unzip

RUN set -eu; \
    case "${TARGETARCH:-amd64}" in \
      amd64) XRAY_ARCH="64" ;; \
      arm64) XRAY_ARCH="arm64-v8a" ;; \
      armv7) XRAY_ARCH="arm32-v7a" ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}/Xray-linux-${XRAY_ARCH}.zip" -o xray.zip; \
    unzip -q xray.zip xray geoip.dat geosite.dat -d /xray; \
    chmod 0755 /xray/xray; \
    chmod 0644 /xray/geoip.dat /xray/geosite.dat; \
    rm -f xray.zip

# ---------- Stage 3: Minimal non-root runtime image ---------------------------
FROM alpine:${ALPINE_VERSION} AS runtime

LABEL org.opencontainers.image.title="KingStealth" \
      org.opencontainers.image.description="Hardened VLESS + XHTTP Xray-core VPN with embedded stealth Web Control Plane" \
      org.opencontainers.image.source="https://github.com/poVvisal/kingstealth" \
      org.opencontainers.image.licenses="Apache-2.0"

RUN --mount=type=cache,target=/etc/apk/cache,sharing=locked \
    apk add ca-certificates tzdata && \
    addgroup -S -g 1001 kingstealth && \
    adduser -S -u 1001 -G kingstealth -H -s /sbin/nologin kingstealth && \
    mkdir -p /data /usr/local/share/xray && \
    chown -R 1001:1001 /data

WORKDIR /data

COPY --link --from=builder --chown=1001:1001 /out/kingstealth /usr/local/bin/kingstealth
COPY --link --from=xray-fetch --chown=1001:1001 /xray/xray /usr/local/bin/xray
COPY --link --from=xray-fetch --chown=1001:1001 /xray/geoip.dat /xray/geosite.dat /usr/local/share/xray/

ENV DATA_DIR=/data \
    PORT=8080 \
    TLS_MODE=auto \
    XRAY_LOCATION_ASSET=/usr/local/share/xray

VOLUME ["/data"]

EXPOSE 8080 8443

USER 1001:1001

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD ["/usr/local/bin/kingstealth", "healthcheck"]

ENTRYPOINT ["/usr/local/bin/kingstealth"]
