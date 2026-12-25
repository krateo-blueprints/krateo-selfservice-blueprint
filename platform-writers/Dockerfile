# The platform writers: small programs that write platform objects from approved records. One module and one image; every command is its own
# static binary and each Deployment runs only its own (command: ["/<command>"]), with its own ServiceAccount, rights and namespace.
# Built in CI only (.github/workflows/platform-writers.yaml on a PR without pushing, release.yaml on a tag with the tag as the image tag).
# Both base images are pinned by digest, the same ones as the backup copier.
FROM --platform=$BUILDPLATFORM mirror.gcr.io/library/golang:1.27.5@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS build
ARG TARGETOS
ARG TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd ./cmd
COPY internal ./internal
RUN for c in $(ls cmd); do \
      CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath -ldflags="-s -w" -o /out/$c ./cmd/$c || exit 1; \
    done

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /out/ /
USER 65532:65532
