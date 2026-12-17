# The plain Tokio server, against crates.io Tokio 1.54.2 and mio 1.2.6 by default.
# PATCH_TOKIO=1 builds against the Tokio tree in tokio/ of the build context, PATCH_MIO=1 against
# the mio tree in mio/ (both directories must exist; leave the unused one empty).
# FEATURES=res reads PLAIN_RES_US into Builder::timer_resolution and FEATURES=alt reads PLAIN_ALT=1
# into Builder::enable_alt_timer; both are unstable APIs, so either also builds with
# --cfg tokio_unstable.
FROM rust:1.100.1-trixie AS build
ARG PATCH_TOKIO=0
ARG PATCH_MIO=0
ARG FEATURES=
WORKDIR /src
COPY tokio /tokio
COPY mio /mio
COPY Cargo.toml ./
COPY src ./src
RUN printf '\n[patch.crates-io]\n' >> Cargo.toml && \
    if [ "$PATCH_TOKIO" = 1 ]; then printf 'tokio = { path = "/tokio/tokio" }\n' >> Cargo.toml; fi && \
    if [ "$PATCH_MIO" = 1 ]; then printf 'mio = { path = "/mio" }\n' >> Cargo.toml; fi && \
    cargo generate-lockfile && \
    if [ "$PATCH_TOKIO" != 1 ]; then cargo update -p tokio --precise 1.54.2; fi && \
    if [ "$PATCH_MIO" != 1 ]; then cargo update -p mio --precise 1.2.6; fi && \
    if [ -n "$FEATURES" ]; then export RUSTFLAGS="--cfg tokio_unstable"; fi && \
    rustc --version && echo "RUSTFLAGS=${RUSTFLAGS:-}" && \
    cargo build --release --features "$FEATURES" && cargo tree -i tokio --depth 0 && cargo tree -i mio --depth 0 && \
    cp target/release/plain-tokio /server && cp Cargo.lock /server.lock

FROM debian:trixie-slim
COPY --from=build /server /server
COPY --from=build /server.lock /server.lock
CMD ["/server"]
