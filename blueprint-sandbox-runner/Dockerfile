# The blueprint sandbox runner and the verdict Job's binary: two static binaries on a distroless, non-root base. No shell, nothing to exec into.
# Built in CI only (.github/workflows/blueprint-sandbox-runner.yaml on a PR without pushing, release.yaml on a tag
# with the tag as the image tag). Both base images are pinned by digest.
FROM --platform=$BUILDPLATFORM mirror.gcr.io/library/golang:1.27.5@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS build
ARG TARGETOS
ARG TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd ./cmd
COPY contract ./contract
COPY internal ./internal
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w" -o /out/runner ./cmd/runner && \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w" -o /out/verdict ./cmd/verdict

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /out/runner /runner
# The platform's verdict Job runs this same image with command /verdict.
COPY --from=build /out/verdict /verdict
# uid 100, as the generated Job's securityContext. HOME is where the kubeconfig discovery cache goes if the pod
# mounts an emptyDir at /tmp (the root filesystem is read-only).
USER 100:100
ENV HOME=/tmp
ENTRYPOINT ["/runner"]
