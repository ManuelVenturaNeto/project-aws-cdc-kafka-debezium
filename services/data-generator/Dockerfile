FROM golang:1.26 AS build

WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY . .

RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -o /out/setup  ./cmd/setup  && \
    CGO_ENABLED=0 GOOS=linux go build -trimpath -o /out/seed   ./cmd/seed   && \
    CGO_ENABLED=0 GOOS=linux go build -trimpath -o /out/insert ./cmd/insert && \
    CGO_ENABLED=0 GOOS=linux go build -trimpath -o /out/update ./cmd/update && \
    CGO_ENABLED=0 GOOS=linux go build -trimpath -o /out/delete ./cmd/delete

FROM alpine:3.21

RUN adduser --disabled-password --uid 10001 generator

COPY --from=build /out/ /usr/local/bin/

USER generator

ENTRYPOINT ["/usr/local/bin/insert"]
