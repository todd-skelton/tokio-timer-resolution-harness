#!/usr/bin/env bash
# Measures Tokio timer lateness and its cost on one Linux machine. Run it as root from this
# directory once the images named in the arm files are loaded (see README.md). It writes out/.
#
# 1. idle: for each entry of idle.txt ("<image>:<resolution in µs, or empty>"), the server's
#    PLAIN_CHECK (300 sequential 10 ms sleeps, 300 ticks of a 10 ms interval) on the
#    multi-thread and the current-thread runtime, twice.
# 2. benches: Tokio's own benchmarks (time_now, time_timeout, rt_current_thread,
#    rt_multi_threaded) for the two images of bench.txt, alternated, BENCH_ROUNDS rounds.
# 3. load: every arm of arms.txt ("<arm> <image> <ENV=VAL,...|-> [windows]") under closed-loop
#    load, ROUNDS rounds, the order rotated and reversed each round. Windows default to
#    L-64,L-1024,L-4096,L-16000: <n> connections of GET /delay/10, one request in flight each.
#    Per window: the server's CPU time (its cgroup),
#    its threads' context switches, its sleep lateness histogram, then a second window under
#    perf stat for system calls (when perf works).
#
# Settings (environment): IMG (image repository, default "timer"), SERVER_CPUS (0-31),
# CLIENT_CPUS (32-63), THREADS (gcannon threads, 32), ROUNDS (4), BENCH_ROUNDS (3),
# END_BY (epoch seconds after which no new arm starts; default none).
#
# Every container runs without a seccomp profile, so its system calls, epoll_pwait2 included,
# are its own. The script changes loopback's MTU and three sysctls for the run and restores
# them on exit.
set -euo pipefail
cd "$(dirname "$0")"
export LC_ALL=C TZ=UTC
IMG=${IMG:-timer}
SERVER_CPUS=${SERVER_CPUS:-0-31} CLIENT_CPUS=${CLIENT_CPUS:-32-63} THREADS=${THREADS:-32}
ROUNDS=${ROUNDS:-4} BENCH_ROUNDS=${BENCH_ROUNDS:-10} END_BY=${END_BY:-0}
mkdir -p out
SYSCTLS=(net.core.somaxconn net.ipv4.tcp_max_syn_backlog kernel.perf_event_paranoid)
sysctl "${SYSCTLS[@]}" > out/sysctl-before.txt
LO_MTU=$(cat /sys/class/net/lo/mtu)
restore() {
  docker rm -f -v timer-server >/dev/null 2>&1 || true
  ip link set lo mtu "$LO_MTU" || true
  while read -r k _ v; do sysctl -qw "$k=$v" || true; done < out/sysctl-before.txt
}
trap restore EXIT
command -v gcannon >/dev/null || { echo "gcannon is not on PATH (see gcannon/Dockerfile)"; exit 1; }
gcannon --version > out/generators.txt 2>&1 || true
uname -a > out/kernel.txt
lscpu > out/lscpu.txt
sysctl -w net.core.somaxconn=65535 net.ipv4.tcp_max_syn_backlog=65535 kernel.perf_event_paranoid=-1 > out/sysctl.txt
PERF=$(command -v perf || true)
if [[ -n $PERF ]] && ! perf stat -e raw_syscalls:sys_enter -a -- sleep 0.2 >/dev/null 2>&1; then PERF=; fi
echo "perf: ${PERF:-none}" | tee out/perf.txt
for f in arms.txt idle.txt bench.txt; do [[ -f $f ]] && cp "$f" out/; done
RUN=(docker run --rm --security-opt seccomp=unconfined)

# 1. idle
if [[ -f idle.txt ]]; then
  read -ra IDLE < idle.txt
  for r in 1 2; do
    for rt in mt pc; do
      for a in "${IDLE[@]}"; do
        img=${a%%:*} res=${a#*:}
        echo "idle r$r $rt $img res=${res:-default}: $("${RUN[@]}" --cpuset-cpus="$SERVER_CPUS" -e PLAIN_CHECK=1 -e PLAIN_RT=$rt ${res:+-e PLAIN_RES_US=$res} "$IMG:$img" | tr '\n' ' ')" | tee -a out/idle.txt
      done
    done
  done
fi

# 2. benches
if [[ -f bench.txt ]]; then
  read -ra BENCH < bench.txt
  mkdir -p out/bench
  for r in $(seq "$BENCH_ROUNDS"); do
    pair=("${BENCH[@]}"); if (( r % 2 == 0 )); then pair=("${BENCH[1]}" "${BENCH[0]}"); fi
    for b in "${pair[@]}"; do
      for x in time_now time_timeout rt_current_thread rt_multi_threaded; do
        "${RUN[@]}" --cpuset-cpus="$SERVER_CPUS" "$IMG:$b" "/bench/$x" --bench --warm-up-time 1 --measurement-time 3 --noplot \
          > "out/bench/r$r-$b-$x.txt" 2>&1 || echo "bench r$r $b $x returned $?"
      done
      "${RUN[@]}" "$IMG:$b" cat /bench/mio.txt > "out/bench/$b-mio.txt" 2>&1 || true
      echo "bench r$r $b done $(date -uIs)"
    done
  done
fi

# 3. load
[[ -f arms.txt ]] || exit 0
mkdir -p out/screen
ulimit -n 1048576 || ulimit -n "$(ulimit -Hn)"
# Loopback at an Ethernet MTU, so requests and responses travel as they would over a NIC.
ip link set lo mtu 1500
name=timer-server
start() { # start <image> <env list|->
  docker rm -f -v "$name" >/dev/null 2>&1 || true
  local envs=()
  if [[ $2 != - ]]; then IFS=, read -ra kv <<< "$2"; for e in "${kv[@]}"; do envs+=(-e "$e"); done; fi
  # Host networking and, like every container here, no seccomp profile.
  docker run -d --name "$name" --network host --security-opt seccomp=unconfined \
    --ulimit memlock=-1:-1 --ulimit nofile=1048576:1048576 \
    "${envs[@]}" --cpuset-cpus="$SERVER_CPUS" "$IMG:$1" >/dev/null
  for _ in $(seq 90); do curl -sS -o /dev/null http://127.0.0.1:8080/ && break; sleep 1; done
  curl -fsS -o /dev/null http://127.0.0.1:8080/delay/1
  pid=$(docker inspect -f '{{.State.Pid}}' "$name")
  cgrel=$(cut -d: -f3- "/proc/$pid/cgroup" | sed 's#^/##')
}
ctx() { awk '/^voluntary_ctxt_switches/{v+=$2} /^nonvoluntary_ctxt_switches/{n+=$2} END{print v+0, n+0}' /proc/$pid/task/*/status 2>/dev/null; }
cpu() { awk '/^usage_usec/{u=$2} /^user_usec/{us=$2} /^system_usec/{sy=$2} END{print u, us, sy}' "/sys/fs/cgroup/$cgrel/cpu.stat"; }
gc() { taskset -c "$CLIENT_CPUS" gcannon http://localhost:8080 --raw "$PWD/requests/$3" -c "$1" -t "$THREADS" -p 1 -d "${2}s"; }
window() { # window <dir> <window>
  local d=$1 L=$2 c=${2#*-} raw
  case $2 in L-*) raw=async-delay.raw ;; *) echo "unknown window $2"; return 1 ;; esac
  gc "$c" 2 "$raw" > "$d/warm-$L.gcannon" 2>&1; sleep 1
  curl -fsS -o /dev/null http://127.0.0.1:8080/lateness/reset || true
  read -r v0 n0 < <(ctx); read -r c0 u0 s0 < <(cpu); t0=$(date +%s.%N)
  gc "$c" 5 "$raw" > "$d/$L.gcannon" 2>&1
  t1=$(date +%s.%N); read -r c1 u1 s1 < <(cpu); read -r v1 n1 < <(ctx)
  echo "$t0 $t1 $c0 $c1 $u0 $u1 $s0 $s1 $v0 $v1 $n0 $n1" > "$d/$L.cpu"
  curl -fsS http://127.0.0.1:8080/lateness > "$d/$L.lateness" 2>/dev/null || true
  if [[ -n $PERF ]]; then
    sleep 1
    gc "$c" 5 "$raw" > "$d/$L.perf.gcannon" 2>&1 &
    local g=$!
    sleep 1
    perf stat -x, -C "$SERVER_CPUS" -e raw_syscalls:sys_enter,syscalls:sys_enter_epoll_wait,syscalls:sys_enter_epoll_pwait,syscalls:sys_enter_epoll_pwait2 \
      -o "$d/$L.perf" -- sleep 3 || echo "perf returned $?"
    wait "$g" || true
  fi
  echo "${d##*/} $L: $(grep -E '^ +Latency ' "$d/$L.gcannon" | tr -s ' ') | $(grep -E 'Throughput' "$d/$L.gcannon" | tr -s ' ') | cpu $(( c1 - c0 ))us | $(head -c 120 "$d/$L.lateness" 2>/dev/null | head -1)"
  sleep 2
}
mapfile -t ARMS < <(grep -v '^\s*\(#\|$\)' arms.txt)
n=${#ARMS[@]}
for r in $(seq "$ROUNDS"); do
  order=()
  for ((i = 0; i < n; i++)); do order+=("${ARMS[$(( (i + (r - 1) * 7) % n ))]}"); done
  if (( r % 2 == 0 )); then rev=(); for ((i = n - 1; i >= 0; i--)); do rev+=("${order[$i]}"); done; order=("${rev[@]}"); fi
  echo "round $r order: $(printf '%s ' "${order[@]%% *}")"
  for line in "${order[@]}"; do
    read -r arm img envs wins <<< "$line"
    if (( END_BY > 0 && $(date +%s) + 110 > END_BY )); then echo "skip r$r-$arm: time is up"; continue; fi
    d=out/screen/r$r-$arm; mkdir -p "$d"
    start "$img" "$envs"
    echo "$arm $img $envs pid=$pid" > "$d/arm"
    IFS=, read -ra W <<< "${wins:-L-64,L-1024,L-4096,L-16000}"
    for w in "${W[@]}"; do window "$d" "$w"; done
    docker logs "$name" > "$d/server.log" 2>&1 || true
    docker rm -f -v "$name" >/dev/null
    sleep 2
  done
done
date -uIs > out/complete
