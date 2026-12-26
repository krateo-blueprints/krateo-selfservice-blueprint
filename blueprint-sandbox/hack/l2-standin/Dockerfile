# CI-only stand-in for the runner image in hack/kind-l2.sh (never pushed, never released): the real /verdict binary on a
# shell base, with a /runner that ends at once. The Job the run policy generates for the runner runs /runner; the live proof
# is about the verdict path (the Kyverno grants, the verdict Job, ClickHouse, the write-back), not about installing a chart,
# which the runner's own tests cover. Build context: blueprint-sandbox-runner/.
FROM mirror.gcr.io/library/golang:1.27.5@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd ./cmd
COPY contract ./contract
COPY internal ./internal
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/verdict ./cmd/verdict

FROM mirror.gcr.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5
COPY --from=build /out/verdict /verdict
RUN printf '#!/bin/sh\nsleep 2\nexit 0\n' > /runner && chmod 0755 /runner
USER 100:100
ENV HOME=/tmp
ENTRYPOINT ["/runner"]
