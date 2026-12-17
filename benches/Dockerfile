# Tokio's own time and runtime benchmarks, built from the Tokio tree in tokio/ of the build context
# (with PATCH_MIO=1 against the mio tree in mio/; leave it empty otherwise), copied out as
# executables. Run one with: docker run --rm <image> /bench/time_now --bench
FROM rust:1.100.1-trixie AS build
ARG PATCH_MIO=0
COPY tokio /tokio
COPY mio /mio
WORKDIR /tokio
RUN if [ "$PATCH_MIO" = 1 ]; then sed -i 's#^\[patch.crates-io\]$#[patch.crates-io]\nmio = { path = "/mio" }#' Cargo.toml && grep -A2 'patch.crates-io' Cargo.toml; fi && \
    rustc --version && \
    cd benches && cargo bench --no-run --bench time_now --bench time_timeout --bench rt_current_thread --bench rt_multi_threaded 2>&1 | tee /build.txt && \
    mkdir /out && for b in time_now time_timeout rt_current_thread rt_multi_threaded; do \
      f=$(sed -n "s/.*Executable $b.rs (\(.*\))$/\1/p" /build.txt); cp "$f" /out/$b; done && \
    (cargo tree -i mio --depth 0 > /out/mio.txt || true)

FROM debian:trixie-slim
COPY --from=build /out /bench
