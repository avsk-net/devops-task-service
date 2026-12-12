# syntax=docker/dockerfile:1.7

# ---- build stage -----------------------------------------------------------
# Runs on the *build* platform and cross-compiles for the target platform, so
# the linux/arm64 image is built natively fast instead of under QEMU emulation.
FROM --platform=$BUILDPLATFORM golang:1.26.12-alpine@sha256:d8fb4fff81351d1107e8cf6e1e542e556dcb78bb55e70631c65813e4a4e685dd AS build

ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev

WORKDIR /src

# Dependencies first: this layer is only invalidated when go.mod/go.sum change.
COPY app/go.mod app/go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download

COPY app/ ./
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w -X main.version=${VERSION}" -o /out/app .

# ---- runtime stage ---------------------------------------------------------
# distroless/static: no shell, no package manager, CA certs + tzdata only.
# The :nonroot variant already defaults to uid/gid 65532.
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5

ARG VERSION=dev
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown

LABEL org.opencontainers.image.title="devops-task-service" \
      org.opencontainers.image.description="Small Go web service with Prometheus metrics and structured JSON logs" \
      org.opencontainers.image.source="https://github.com/avsk-net/devops-task-service" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.base.name="gcr.io/distroless/static-debian13:nonroot" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}"

COPY --from=build /out/app /app

USER 65532:65532
EXPOSE 8080

# No curl/wget in distroless, so the binary probes itself.
HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
    CMD ["/app", "healthcheck"]

ENTRYPOINT ["/app"]
