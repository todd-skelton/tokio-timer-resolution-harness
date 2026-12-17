"""Summarize a run of run.sh. Usage: python3 analyze.py <out dir> [compare.txt]

Per arm and window (L-<conns>: <conns> connections of GET /delay/10): the median over
rounds of rps, mean and p99 latency, user+kernel CPU per request with a 95% t interval over
rounds, voluntary context switches per second (wakes), waits (epoll_wait/epoll_pwait2 calls) per
second, system calls per request, and the server's sleep lateness histogram summary. Then the
change of each pair in compare.txt ("<arm> <reference arm>" per line), the idle checks and Tokio's
benchmarks (the first image of bench.txt is the reference)."""
import json, math, re, statistics as st, sys
from collections import defaultdict
from pathlib import Path

out = Path(sys.argv[1])
MS = {'us': 1e-3, 'ms': 1.0, 's': 1e3}
T95 = {1: 12.71, 2: 4.30, 3: 3.18, 4: 2.78, 5: 2.57, 6: 2.45, 7: 2.36}


def gcannon(p):
    if not p.exists():
        return None
    t = p.read_text(errors='replace')
    m = re.search(r'^\s+Latency\s+([\d.]+)(us|ms|s)\s+([\d.]+)(us|ms|s)\s+([\d.]+)(us|ms|s)\s+([\d.]+)(us|ms|s)', t, re.M)
    r = re.search(r'^\s*(\d+) requests in ([\d.]+)s', t, re.M)
    if not m or not r:
        return None
    v = [float(m[i]) * MS[m[i + 1]] for i in (1, 3, 5, 7)]
    return dict(mean=v[0], p99=v[3], req=int(r[1]), secs=float(r[2]), rps=int(r[1]) / float(r[2]))


def perf(p):
    if not p.exists():
        return None
    c = {}
    for line in p.read_text().splitlines():
        f = line.split(',')
        if len(f) > 2 and f[0].strip().isdigit():
            c[f[2]] = int(f[0])
    return c or None


def lateness(p):
    if not p.exists():
        return None
    m = re.match(r'n (\d+) mean_us (\d+) p50_us (\d+) p90_us (\d+) p99_us (\d+) p999_us (\d+) max_us (\d+)', p.read_text())
    return dict(zip(('n', 'mean', 'p50', 'p90', 'p99', 'p999', 'max'), map(int, m.groups()))) if m else None


rows = defaultdict(list)
for d in sorted((out / 'screen').glob('r*-*')):
    rnd, arm = d.name.split('-', 1)
    for cpu in d.glob('*.cpu'):
        win = cpu.stem
        x = gcannon(d / f'{win}.gcannon')
        if not x:
            continue
        t0, t1, c0, c1, u0, u1, s0, s1, v0, v1, n0, n1 = map(float, cpu.read_text().split())
        x['cpu_req_us'] = (c1 - c0) / x['req']
        x['user_req_us'] = (u1 - u0) / x['req']
        x['sys_req_us'] = (s1 - s0) / x['req']
        x['busy'] = (c1 - c0) / ((t1 - t0) * 1e6)
        x['wakes_s'] = (v1 - v0) / (t1 - t0)
        pg, pc = gcannon(d / f'{win}.perf.gcannon'), perf(d / f'{win}.perf')
        if pg and pc and 'raw_syscalls:sys_enter' in pc:
            req = pg['rps'] * 3.0
            x['sys_per_req'] = pc['raw_syscalls:sys_enter'] / req
            waits = sum(v for k, v in pc.items() if 'epoll' in k)
            x['waits_s'] = waits / 3.0
            x['pwait2_share'] = pc.get('syscalls:sys_enter_epoll_pwait2', 0) / waits if waits else 0
        lt = lateness(d / f'{win}.lateness')
        if lt:
            for k in ('mean', 'p50', 'p99', 'p999'):
                x[f'late_{k}'] = lt[k] / 1e3
        x['round'] = rnd
        rows[(arm, win)].append(x)


def med(xs, k):
    vals = [x[k] for x in xs if k in x]
    return st.median(vals) if vals else None


def ci(xs, k):
    vals = [x[k] for x in xs if k in x]
    if len(vals) < 2:
        return None
    return T95.get(len(vals) - 1, 2.0) * st.stdev(vals) / math.sqrt(len(vals))


ORDER = [l.split()[0] for l in (out / 'arms.txt').read_text().splitlines() if l.strip() and not l.startswith('#')] if (out / 'arms.txt').exists() else []
arms = sorted({a for a, _ in rows}, key=lambda a: (ORDER.index(a) if a in ORDER else 99, a))
wins = sorted({w for _, w in rows}, key=lambda w: (w[0] != 'L', int(w.split('-')[1])))
summary = {}
for w in wins:
    present = [a for a in arms if (a, w) in rows]
    if not present:
        continue
    print(f'\n### {w} (median of rounds; CPU and rps with 95% interval over rounds)\n')
    print('| arm | n | rps | mean ms | p99 ms | CPU us/req | user/sys | wakes/s | waits/s | syscalls/req | pwait2 | late mean/p99/p999 ms |')
    print('|---|---|---|---|---|---|---|---|---|---|---|---|')
    for a in present:
        xs = rows[(a, w)]
        s = {k: med(xs, k) for k in ('rps', 'mean', 'p99', 'cpu_req_us', 'user_req_us', 'sys_req_us', 'wakes_s', 'waits_s', 'sys_per_req', 'pwait2_share', 'late_mean', 'late_p99', 'late_p999')}
        s['rps_ci'], s['cpu_ci'] = ci(xs, 'rps'), ci(xs, 'cpu_req_us')
        summary[(a, w)] = s
        f = lambda v, fmt: '-' if v is None else fmt.format(v)
        late = '-' if s['late_mean'] is None else f"{s['late_mean']:.2f}/{s['late_p99']:.2f}/{s['late_p999']:.2f}"
        print(f"| {a} | {len(xs)} | {s['rps']/1e3:.1f}k ±{f(s['rps_ci'] and s['rps_ci']/1e3, '{:.1f}')} | {s['mean']:.2f} | {s['p99']:.2f} | "
              f"{s['cpu_req_us']:.2f} ±{f(s['cpu_ci'], '{:.2f}')} | {f(s['user_req_us'], '{:.1f}')}/{f(s['sys_req_us'], '{:.1f}')} | "
              f"{f(s['wakes_s'] and s['wakes_s']/1e3, '{:.0f}k')} | {f(s['waits_s'] and s['waits_s']/1e3, '{:.0f}k')} | {f(s['sys_per_req'], '{:.2f}')} | "
              f"{f(s['pwait2_share'], '{:.0%}')} | {late} |")

pairs = []
if len(sys.argv) > 2:
    pairs = [tuple(l.split()[:2]) for l in Path(sys.argv[2]).read_text().splitlines() if l.strip() and not l.startswith('#')]
if pairs:
    print('\n### change against the reference arm (medians)\n')
    print('| arm vs ref | window | rps | mean | p99 | CPU/req | late mean | late p99 |')
    print('|---|---|---|---|---|---|---|---|')
    for a, ref in pairs:
        for w in wins:
            if (a, w) in summary and (ref, w) in summary:
                s, r = summary[(a, w)], summary[(ref, w)]
                d = lambda k: '-' if not s.get(k) or not r.get(k) else f'{100 * (s[k] / r[k] - 1):+.1f}%'
                print(f"| {a} vs {ref} | {w} | {d('rps')} | {d('mean')} | {d('p99')} | {d('cpu_req_us')} | {d('late_mean')} | {d('late_p99')} |")
idle = out / 'idle.txt'
if idle.exists():
    print('\n### idle checks\n')
    print('```')
    print(idle.read_text().rstrip())
    print('```')

bench = out / 'bench'
if bench.exists():
    print('\n### Tokio benchmarks (criterion median estimate per round)\n')
    res = defaultdict(dict)
    for p in sorted(bench.glob('r*-*-*.txt')):
        m = re.match(r'(r\d+)-(.+)-(time_now|time_timeout|rt_current_thread|rt_multi_threaded)\.txt', p.name)
        if not m:
            continue
        rnd, arm, binary = m.groups()
        name = None
        for line in p.read_text(encoding='utf-8', errors='replace').splitlines():
            if line and not line.startswith(' ') and 'time:' not in line and not line.startswith(('Benchmarking', 'Found', 'Gnuplot', 'Warning', 'change', 'Performance', 'No change', 'Change')):
                name = line.strip()
            t = re.search(r'time:\s+\[([\d.]+) (\w+) ([\d.]+) (\w+) ([\d.]+) (\w+)\]', line)
            if t:
                # Benchmark names repeat across binaries (spawn_many_local is in both rt_ binaries).
                key = f"{binary}/{line.split('time:')[0].strip() or name}"
                unit = {'ps': 1e-3, 'ns': 1, 'µs': 1e3, 'us': 1e3, '\u00b5s': 1e3, '\u03bcs': 1e3, 'ms': 1e6, 's': 1e9}[t[4]]
                res[key][f'{arm} {rnd}'] = float(t[3]) * unit
    first = (out / 'bench.txt').read_text().split()[0] if (out / 'bench.txt').exists() else ''
    imgs = sorted({c.split()[0] for v in res.values() for c in v}, key=lambda i: (i != first, i))
    print('| benchmark | ' + ' | '.join(f'{i} median (min-max, rounds)' for i in imgs) + f' | change against {first} |')
    print('|---|' + '---|' * (len(imgs) + 1))
    for k, v in res.items():
        by = {i: [x for c, x in v.items() if c.split()[0] == i] for i in imgs}
        cell = lambda xs: f'{st.median(xs):.0f} ns ({min(xs):.0f}-{max(xs):.0f}, {len(xs)})' if xs else '-'
        ma, rs = by.get(first), [x for i in imgs if i != first for x in by[i]]
        d = f'{100 * (st.median(rs) / st.median(ma) - 1):+.1f}%' if ma and rs else '-'
        print(f'| {k} | ' + ' | '.join(cell(by[i]) for i in imgs) + f' | {d} |')