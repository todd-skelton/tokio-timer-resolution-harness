# Tokio timer resolution: measurement harness

This harness measures how late `tokio::time::sleep` ends and what a finer or coarser timer costs, on a plain Tokio HTTP/1.1 server with no framework. It produced the figures in [tokio-rs/tokio#8921 rt: unstable option to set the timer resolution](https://github.com/tokio-rs/tokio/issues/8921), [tokio-rs/mio#2076 Wait with `epoll_pwait2` when a `Poll::poll` timeout has a fraction of a millisecond](https://github.com/tokio-rs/mio/issues/2076) and the alternative-timer comment in [tokio-rs/tokio#7745 Share your experience with the alternative timer](https://github.com/tokio-rs/tokio/issues/7745). The raw results of those runs are in `results/`, so the figures can be checked without a 64-CPU machine.

## What it measures

`server/` answers `GET /delay/10` after `tokio::time::sleep(10 ms)`, so each request arms one timer, and records every sleep's lateness (the time past 10 ms until its task runs again) in a histogram. Any other path answers at once. It runs either the default multi-thread runtime with one accept loop (`PLAIN_RT=mt`) or one current-thread runtime per CPU, each with its own `SO_REUSEPORT` listener (`PLAIN_RT=pc`). `PLAIN_RES_US` sets `Builder::timer_resolution` and `PLAIN_ALT=1` calls `Builder::enable_alt_timer` (both unstable; see Build).

`run.sh` then measures:

1. Idle lateness: 300 sequential 10 ms sleeps and 300 ticks of a 10 ms `interval`, on each runtime.
2. Tokio's own benchmarks (`time_now`, `time_timeout`, `rt_current_thread`, `rt_multi_threaded`) for two Tokio trees, alternated, `BENCH_ROUNDS` times (10).
3. Closed-loop load with [gcannon](https://github.com/MDA2AV/gcannon) v0.13.2 for every configuration ("arm") of `arms.txt`: 64, 1,024, 4,096 and 16,000 connections by default, one request in flight each, 5 s per window after a 2 s warm-up. Per window: requests per second, mean and p99 latency, the server's CPU time per request (user plus kernel, from its cgroup), its threads' voluntary context switches per second, the sleep lateness histogram, and system calls per request from a second window under `perf stat`. Each arm runs `ROUNDS` times (4), the order rotated and reversed each round.

How late a sleep ends depends on when it starts. With a 1 ms tick, a deadline at a random point waits on average half a tick past it. Sequential sleeps, as in the idle check and in a closed loop like this one, start just after the driver wakes, so their deadlines fall just past a tick boundary and they end on average about a whole tick late. Because the load is closed-loop over a 10 ms sleep, requests per second restate lateness: with `c` connections, throughput is about `c / (10 ms + lateness + service time)`.

## Requirements

1. Linux 5.11 or later (for `epoll_pwait2`), x86-64, run as root.
2. 64 CPUs: the server on 0-31 and the load generator on 32-63. On another machine set `SERVER_CPUS`, `CLIENT_CPUS` and `THREADS`.
3. Docker; `perf` with the `raw_syscalls` and `syscalls` tracepoints for the system call counts (optional).
4. Nothing else listening on port 8080. Port 8080 should not be reachable from outside during the run.

## Sources

```sh
git clone https://github.com/tokio-rs/tokio tokio-master
git -C tokio-master checkout c0187b1b035d88c25f42d1fc3e60011791ad8196   # master with tokio#8679
git clone https://github.com/todd-skelton/tokio.git tokio-pr
git -C tokio-pr checkout 0f9f6fb8834d947b878fcb165cf2cc5bca4db79e                             # Builder::timer_resolution
git clone https://github.com/todd-skelton/mio.git mio-pr
git -C mio-pr checkout 9d07f758f51a48615ca3d5ac113d7e467797d22c                                 # epoll_pwait2
git clone https://github.com/tokio-rs/tokio tokio-pad
git -C tokio-pad checkout c0187b1b035d88c25f42d1fc3e60011791ad8196
git -C tokio-pad apply "$PWD/patches/pad.diff"
```

`patches/pad.diff` adds one unused 8-byte field to the time driver's handle on `master`: a control for how much a layout change alone moves the saturated multi-thread readings.

## Build

`build.sh <tag> <server|benches> <tokio checkout|-> <mio checkout|-> [docker build options]` builds `timer:<tag>` from the tracked files of each checkout as they are on disk. Without a Tokio tree the server uses Tokio 1.54.2 from crates.io, without a mio tree mio 1.2.6. `FEATURES=res` (for `PLAIN_RES_US`) and `FEATURES=alt` (for `PLAIN_ALT`) build with `--cfg tokio_unstable`, since both builder methods are unstable.

```sh
./build.sh stock     server -            -
./build.sh stock-alt server -            -           --build-arg FEATURES=alt
./build.sh mio       server -            mio-pr      --build-arg PATCH_MIO=1
./build.sh master    server tokio-master -           --build-arg PATCH_TOKIO=1
./build.sh exact     server tokio-master mio-pr      --build-arg PATCH_TOKIO=1 --build-arg PATCH_MIO=1
./build.sh pr        server tokio-pr     mio-pr      --build-arg PATCH_TOKIO=1 --build-arg PATCH_MIO=1
./build.sh pru       server tokio-pr     mio-pr      --build-arg PATCH_TOKIO=1 --build-arg PATCH_MIO=1 --build-arg FEATURES=res
./build.sh pru-nomio server tokio-pr     -           --build-arg PATCH_TOKIO=1 --build-arg FEATURES=res
./build.sh pad       server tokio-pad    mio-pr      --build-arg PATCH_TOKIO=1 --build-arg PATCH_MIO=1
./build.sh bench-master benches tokio-master -
./build.sh bench-pr     benches tokio-pr     -
docker build -t gcannon:0.13.2 gcannon
```

Then copy `gcannon` and its `liburing` out of `gcannon:0.13.2` as `gcannon/Dockerfile` describes.

## Run

```sh
sudo ./run.sh                              # reads arms.txt, idle.txt and bench.txt; writes out/
python3 analyze.py out compare.txt > results.md
```

`arms.txt` lists the arms (`<arm> <image> <ENV=VAL,...|-> [windows]`), `idle.txt` the idle checks (`<image>:<resolution in µs>`), `bench.txt` the two benchmark images, and `compare.txt` the pairs `analyze.py` compares. Every container runs with no seccomp profile, so its system calls, `epoll_pwait2` included, are its own; the server also uses host networking. `run.sh` sets loopback's MTU to 1,500, raises `somaxconn` and `tcp_max_syn_backlog` to 65,535 and lets `perf` read tracepoints, and restores all four on exit.

## Results

Both runs used one 64-vCPU VM (AMD EPYC 9555P, Linux 7.0) and the images built as above from the commits named in each `images.txt`. Those are earlier commits of the two branches; the commits after them change only tests, comments, documentation and CI, not the code that runs. Re-run the analysis with:

```sh
python3 analyze.py results/r6 compare.txt
python3 analyze.py results/r7 results/r7/compare.txt
```

1. `results/r6`: the arms of `arms.txt` except the two 10 ms ones, idle checks for `stock`, `mio`, `master`, `exact`, `pr`, `pru` at 100 and 250 µs and `pru-nomio` at 100 µs, and three benchmark rounds. That session also ran arms of unrelated experiments, which are left out here; the round orders in `run.log` show where they ran. It ran an earlier `run.sh`, which ran the idle checks and benchmarks under Docker's default seccomp profile and did not restore the sysctls.
2. `results/r7`: a coarse tick, `pru` at 10 ms against its default (`pc-pru10ms`, `mt-pru10ms`) at 64, 1,024 and 4,096 connections; idle checks for `pru` at the default, 100 µs and 10 ms; and ten benchmark rounds.

`SHA256SUMS` in each directory lists its files.

## License

MIT, see `LICENSE`.
