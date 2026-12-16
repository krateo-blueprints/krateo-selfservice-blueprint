# CI-only stand-in for the runner image in hack/kind-l2.sh (never pushed, never released): the real /verdict binary on a
# shell base, with a /runner that ends at once. The Job the run policy generates for the runner runs /runner; the live proof
# is about the verdict path (the Kyverno grants, the verdict Job, ClickHouse, the write-back), not about installing a chart,
# which the runner's own tests cover. Build context: blueprint-sandbox-runner/.
FROM mirror.gcr.io/library/golang:1.26.11@sha256:dd1390438221f8eeb6ac8d2c298a22a55a7212a09d2e66bee100f6103e036d62 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd ./cmd
COPY internal ./internal
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/verdict ./cmd/verdict

FROM mirror.gcr.io/library/busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
COPY --from=build /out/verdict /verdict
RUN printf '#!/bin/sh\nsleep 2\nexit 0\n' > /runner && chmod 0755 /runner
USER 100:100
ENV HOME=/tmp
ENTRYPOINT ["/runner"]
