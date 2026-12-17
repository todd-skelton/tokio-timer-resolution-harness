# gcannon (https://github.com/MDA2AV/gcannon, MIT), the io_uring HTTP/1.1 load generator the
# figures were measured with, at v0.13.2. Copy it out with:
#   id=$(docker create gcannon:0.13.2)
#   docker cp "$id:/usr/local/bin/gcannon" /usr/local/bin/gcannon
#   docker cp "$id:/usr/lib/liburing.so.2.9" /usr/local/lib/liburing.so.2.9
#   docker rm "$id"; ldconfig
FROM ubuntu:24.04 AS build
RUN apt-get update && apt-get install -y --no-install-recommends \
        gcc libc6-dev make git ca-certificates libssl-dev && rm -rf /var/lib/apt/lists/*
WORKDIR /deps
RUN git clone --branch liburing-2.9 --depth 1 https://github.com/axboe/liburing.git && \
    cd liburing && ./configure --prefix=/usr && make -j"$(nproc)" -C src && make install -C src
WORKDIR /build
RUN git clone https://github.com/MDA2AV/gcannon . && \
    git checkout 184cc183691b67c5c972287a634e0f9e57bdc93d && \
    make clean && make -j"$(nproc)"

FROM ubuntu:24.04
COPY --from=build /usr/lib/liburing.so.2.9 /usr/lib/liburing.so.2.9
RUN ln -s liburing.so.2.9 /usr/lib/liburing.so.2 && ln -s liburing.so.2 /usr/lib/liburing.so && \
    ldconfig
COPY --from=build /build/gcannon /usr/local/bin/gcannon
ENTRYPOINT ["gcannon"]
