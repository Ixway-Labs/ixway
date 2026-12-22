# Experiment image only. Runtime identity/version is bound by the workload lane.
FROM alpine@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf AS build
RUN apk add --no-cache build-base libevent-dev openssl-dev pkgconf
WORKDIR /src
ADD --checksum=sha256:00886a2994b4844cd37110970df777772cfc42a74c400522c82fba509a3f42d9 https://www.pgbouncer.org/downloads/files/1.26.1/pgbouncer-1.26.1.tar.gz /src/pgbouncer.tar.gz
RUN tar -xf pgbouncer.tar.gz --strip-components=1 \
    && ./configure --prefix=/usr \
    && make -j4 pgbouncer

FROM alpine@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
RUN apk add --no-cache libevent openssl \
    && adduser -D -u 10001 pgbouncer \
    && mkdir -p /etc/pgbouncer
COPY --from=build /src/pgbouncer /usr/bin/pgbouncer
USER 10001:10001
ENTRYPOINT ["/usr/bin/pgbouncer"]
LABEL org.opencontainers.image.version="1.26.1" \
    org.opencontainers.image.source="https://www.pgbouncer.org/downloads/files/1.26.1/pgbouncer-1.26.1.tar.gz" \
    io.ixway.source-sha256="00886a2994b4844cd37110970df777772cfc42a74c400522c82fba509a3f42d9"
