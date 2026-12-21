# The probe actor and the origin server of the gateway test, both from the fixtures of agent-substrate/substrate.
# run.sh passes the tag and the commit of images/substrate-install/Dockerfile, so this file pins neither.
# The probe fetches the URL that a request names. The origin answers /echoheaders with the headers that it got.
# Both are test fixtures: run them only in a disposable cluster.

ARG GO_IMAGE=golang:1.27.3-bookworm@sha256:dc0963f32053e4bc451d24d87e3892d42d01021b61f093e98eb95c0352bb84b0
ARG RUNTIME_IMAGE=debian:bookworm-slim@sha256:734a72b3d6142a71993b4bc580ca01d8ca687f77a2c422d96a961d3376b179bc

FROM --platform=$BUILDPLATFORM ${GO_IMAGE} AS build
ARG TARGETOS=linux
ARG TARGETARCH
ARG SUBSTRATE_TAG
ARG SUBSTRATE_COMMIT
ENV CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH}
RUN git clone --quiet --depth 1 --branch "${SUBSTRATE_TAG:?}" https://github.com/agent-substrate/substrate /src \
 && test "$(git -C /src rev-parse HEAD)" = "${SUBSTRATE_COMMIT:?}"
WORKDIR /src
RUN go build -trimpath -ldflags='-s -w' -o /out/ ./internal/e2e/fixtures/probe ./internal/e2e/fixtures/testserver

FROM ${RUNTIME_IMAGE} AS probe
COPY --from=build /out/probe /probe

FROM ${RUNTIME_IMAGE} AS origin
COPY --from=build /out/testserver /testserver
