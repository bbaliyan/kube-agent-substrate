# syntax=docker/dockerfile:1.29.0@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
# The registration image: the tools that the substrate-registration chart runs.
# kubectl-ate, jq, curl and bash. Nothing is downloaded when a container starts.
#
# Each tool is a release file with a pinned SHA256. The build fails on a mismatch,
# before the file is used. No step runs in the target architecture, so a build for
# arm64 needs no emulation.
#
# To change the Substrate version, change the two kubectl-ate URLs, their checksums
# and SUBSTRATE_TAG together. Renovate does this in one pull request (renovate.json).
# make test-image-registration fails if the binary is not the release and commit of
# the install image.
# To change jq or curl, set the version in both URLs and both checksums together.
# These pins have no Renovate rule. Take the jq checksums from the sha256sum.txt of
# the jq release.
#
# curl is for the chart substrate-idle-suspend of kube-ai-agents, which pulls this
# image. It is a static build (musl).

ARG RUNTIME_IMAGE=debian:bookworm-slim@sha256:734a72b3d6142a71993b4bc580ca01d8ca687f77a2c422d96a961d3376b179bc

FROM scratch AS tools-amd64
ADD --checksum=sha256:4e0ae7354d34a58bc094b7d9eb640f759d34300cbc23ee5cdbe3f9e7e06ab35b --chmod=755 https://github.com/agent-substrate/substrate/releases/download/v1.0.1/kubectl-ate-linux-amd64 /kubectl-ate
ADD --checksum=sha256:b1c22172dd303f3be49e935aa56aa48a8b7a46e0bc838b4997d3bb451495870f --chmod=755 https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-linux-amd64 /jq
ADD --checksum=sha256:2e0c54ba696afd0df1e899e4344fa63d53d73107f9ac08173314d9be85bc76fd --unpack=true https://github.com/stunnel/static-curl/releases/download/8.23.0-1/curl-linux-x86_64-musl-8.23.0-1.tar.xz /curl-release/

FROM scratch AS tools-arm64
ADD --checksum=sha256:e202c6b9b655a24f4df65daf8c78695725ef32edc28854ae06bb9667943f116c --chmod=755 https://github.com/agent-substrate/substrate/releases/download/v1.0.1/kubectl-ate-linux-arm64 /kubectl-ate
ADD --checksum=sha256:8b85c817833814ddca00a144c33705546355afccf0cf39b188f3cdb48b852309 --chmod=755 https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-linux-arm64 /jq
ADD --checksum=sha256:e20f26e5b87c1883608f286f86bdabf39d3b8556e8a8e75dfe205e14bd206199 --unpack=true https://github.com/stunnel/static-curl/releases/download/8.23.0-1/curl-linux-aarch64-musl-8.23.0-1.tar.xz /curl-release/

# BuildKit builds only the stage of the target. Another architecture has no stage, so the build fails.
FROM tools-${TARGETARCH} AS tools

# curl needs the CA certificates to verify the TLS of Prometheus. The slim base has none.
# The bundle is the same on every architecture, so this stage runs on the build platform.
FROM --platform=$BUILDPLATFORM ${RUNTIME_IMAGE} AS certs
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*

FROM ${RUNTIME_IMAGE}
# renovate: datasource=github-tags depName=agent-substrate/substrate
ARG SUBSTRATE_TAG=v1.0.1
LABEL org.opencontainers.image.source="https://github.com/bbaliyan/kube-agent-substrate" \
      org.opencontainers.image.description="Registers actors in Agent Substrate ${SUBSTRATE_TAG}" \
      org.opencontainers.image.licenses="Apache-2.0"
COPY --from=tools /kubectl-ate /jq /curl-release/curl /usr/local/bin/
COPY --from=certs /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
USER 65532:65532
ENV HOME=/tmp
