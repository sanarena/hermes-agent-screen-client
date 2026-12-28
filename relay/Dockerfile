FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN go test ./... && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /relay .
FROM scratch
COPY --from=build /relay /relay
USER 65532:65532
ENTRYPOINT ["/relay"]
