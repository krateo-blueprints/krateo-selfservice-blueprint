# The backup copier: one static binary on a distroless, non-root base. No shell, nothing to exec into.
# Built in CI only (.github/workflows/backup-copier.yaml on a PR without pushing, release.yaml on a tag with the tag as the image
# tag). Both base images are pinned by digest, the same ones as the blueprint sandbox runner's.
FROM --platform=$BUILDPLATFORM mirror.gcr.io/library/golang:1.27.5@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS build
ARG TARGETOS
ARG TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd ./cmd
COPY internal ./internal
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w" -o /out/backup-copier ./cmd/backup-copier

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /out/backup-copier /backup-copier
USER 65532:65532
ENTRYPOINT ["/backup-copier"]
