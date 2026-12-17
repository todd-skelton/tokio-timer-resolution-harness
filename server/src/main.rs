//! A plain Tokio HTTP/1.1 server with no framework: `GET /delay/{ms}` sleeps with
//! `tokio::time::sleep` and answers with the number. Any other path answers at once.
//!
//! `PLAIN_RT=mt` (default): the default multi-thread runtime, one accept loop, as most Tokio
//! apps run. `PLAIN_RT=pc`: one current-thread runtime per CPU, each with its own
//! `SO_REUSEPORT` listener. Listeners take a backlog of 65,535.
//! `PLAIN_RES_US=<n>` (builds with the `res` feature and `--cfg tokio_unstable`):
//! `Builder::timer_resolution(n µs)`. `PLAIN_ALT=1` (builds with the `alt` feature and
//! `--cfg tokio_unstable`): `Builder::enable_alt_timer()` on the multi-thread runtime.
//!
//! Every sleep's lateness (time past the requested duration until the task runs again) goes
//! into a histogram: `GET /lateness` answers its summary, `GET /lateness/reset` clears it.
//! `PLAIN_CHECK=1` instead measures idle lateness of 300 sequential 10 ms sleeps and of 300
//! ticks of a 10 ms `interval` on the chosen runtime, prints them and exits.
use std::cell::Cell;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering::Relaxed};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpSocket, TcpStream};
use tokio::runtime::Builder;

/// Buckets of 10 µs up to 50 ms; the last one holds everything later.
const BUCKETS: usize = 5_000;
const SHARDS: usize = 64;

struct Shard([AtomicU64; BUCKETS]);
static HIST: [Shard; SHARDS] = [const { Shard([const { AtomicU64::new(0) }; BUCKETS]) }; SHARDS];
static NEXT_SHARD: AtomicUsize = AtomicUsize::new(0);
thread_local! {
    static SHARD: Cell<usize> = const { Cell::new(usize::MAX) };
}

fn record(late: Duration) {
    let shard = SHARD.with(|s| {
        if s.get() == usize::MAX {
            s.set(NEXT_SHARD.fetch_add(1, Relaxed) % SHARDS);
        }
        s.get()
    });
    let b = ((late.as_micros() / 10) as usize).min(BUCKETS - 1);
    HIST[shard].0[b].fetch_add(1, Relaxed);
}

fn summary(reset: bool) -> String {
    let mut counts = vec![0u64; BUCKETS];
    for shard in &HIST {
        for (c, b) in counts.iter_mut().zip(shard.0.iter()) {
            *c += if reset {
                b.swap(0, Relaxed)
            } else {
                b.load(Relaxed)
            };
        }
    }
    let n: u64 = counts.iter().sum();
    if reset || n == 0 {
        return format!("n {n}\n");
    }
    let sum: f64 = counts
        .iter()
        .enumerate()
        .map(|(i, &c)| (i as f64 * 10.0 + 5.0) * c as f64)
        .sum();
    let q = |p: f64| {
        let want = (p * n as f64).ceil() as u64;
        let mut acc = 0;
        for (i, &c) in counts.iter().enumerate() {
            acc += c;
            if acc >= want.max(1) {
                return i * 10 + 5;
            }
        }
        BUCKETS * 10
    };
    let mut out = format!(
        "n {n} mean_us {:.0} p50_us {} p90_us {} p99_us {} p999_us {} max_us {}\nhist",
        sum / n as f64,
        q(0.5),
        q(0.9),
        q(0.99),
        q(0.999),
        counts
            .iter()
            .rposition(|&c| c > 0)
            .map_or(0, |i| i * 10 + 10)
    );
    for (i, &c) in counts.iter().enumerate().filter(|(_, c)| **c > 0) {
        out.push_str(&format!(" {}:{c}", i * 10));
    }
    out.push('\n');
    out
}

fn builder(multi: bool) -> Builder {
    let mut b = if multi {
        Builder::new_multi_thread()
    } else {
        Builder::new_current_thread()
    };
    b.enable_all();
    #[cfg(feature = "alt")]
    if multi && std::env::var("PLAIN_ALT").is_ok_and(|v| v == "1") {
        b.enable_alt_timer();
    }
    #[cfg(feature = "res")]
    if let Some(us) = std::env::var("PLAIN_RES_US")
        .ok()
        .and_then(|v| v.parse().ok())
    {
        b.timer_resolution(Duration::from_micros(us));
    }
    b
}

fn main() -> std::io::Result<()> {
    let per_core = std::env::var("PLAIN_RT").is_ok_and(|v| v == "pc");
    if std::env::var("PLAIN_CHECK").is_ok_and(|v| v == "1") {
        return builder(!per_core).build()?.block_on(check());
    }
    if per_core {
        let n = std::thread::available_parallelism().map_or(1, |n| n.get());
        let threads: Vec<_> = (0..n)
            .map(|_| {
                std::thread::spawn(|| {
                    let rt = builder(false).build()?;
                    // The listener registers with this runtime's reactor, so make it inside.
                    rt.block_on(async { accept(listener(true)?).await })
                })
            })
            .collect();
        for t in threads {
            t.join().expect("worker panicked")?;
        }
        return Ok(());
    }
    builder(true)
        .build()?
        .block_on(async { accept(listener(false)?).await })
}

fn stats(mut late: Vec<i64>) -> String {
    late.sort_unstable();
    let n = late.len();
    let mean = late.iter().sum::<i64>() / n as i64;
    format!(
        "mean {mean} p50 {} p99 {} max {}",
        late[n / 2],
        late[n * 99 / 100],
        late[n - 1]
    )
}

async fn check() -> std::io::Result<()> {
    // Sequential sleeps: each starts when the previous one's task runs again.
    let mut late = Vec::with_capacity(300);
    let start = Instant::now();
    for _ in 0..300 {
        let t = Instant::now();
        tokio::time::sleep(Duration::from_millis(10)).await;
        late.push(t.elapsed().as_micros() as i64 - 10_000);
    }
    let total = start.elapsed();
    println!(
        "sleep(10ms) x300 lateness us: {}; loop took {:.1} ms for 3000 ms asked (drift {:.1} ms)",
        stats(late),
        total.as_secs_f64() * 1e3,
        total.as_secs_f64() * 1e3 - 3000.0
    );
    // An interval: each tick's lateness against its schedule (start + k * 10 ms).
    let mut interval = tokio::time::interval(Duration::from_millis(10));
    let start = Instant::now();
    let mut late = Vec::with_capacity(300);
    for k in 0..300u32 {
        interval.tick().await;
        late.push(start.elapsed().as_micros() as i64 - i64::from(k) * 10_000);
    }
    println!("interval(10ms) x300 tick lateness us: {}", stats(late));
    Ok(())
}

fn listener(reuseport: bool) -> std::io::Result<TcpListener> {
    let socket = TcpSocket::new_v4()?;
    socket.set_reuseaddr(true)?;
    if reuseport {
        socket.set_reuseport(true)?;
    }
    socket.bind("0.0.0.0:8080".parse().unwrap())?;
    socket.listen(65_535)
}

async fn accept(listener: TcpListener) -> std::io::Result<()> {
    loop {
        let (stream, _) = listener.accept().await?;
        tokio::spawn(async move {
            let _ = serve(stream).await;
        });
    }
}

async fn serve(mut stream: TcpStream) -> std::io::Result<()> {
    stream.set_nodelay(true)?;
    let mut buf = Vec::with_capacity(4096);
    let mut out = Vec::with_capacity(256);
    loop {
        // Answer every complete request in the buffer, in order.
        while let Some(end) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            let (ms, path) = parse(&buf[..end]);
            buf.drain(..end + 4);
            let body = match (ms, path) {
                (Some(ms), _) if ms > 0 => {
                    let asked = Duration::from_millis(ms);
                    let t = Instant::now();
                    tokio::time::sleep(asked).await;
                    record(t.elapsed().saturating_sub(asked));
                    ms.to_string()
                }
                (_, Some(Path::Lateness)) => summary(false),
                (_, Some(Path::Reset)) => summary(true),
                _ => "0".to_string(),
            };
            out.clear();
            out.extend_from_slice(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: ",
            );
            out.extend_from_slice(body.len().to_string().as_bytes());
            out.extend_from_slice(b"\r\n\r\n");
            out.extend_from_slice(body.as_bytes());
            stream.write_all(&out).await?;
        }
        let mut chunk = [0u8; 4096];
        let n = stream.read(&mut chunk).await?;
        if n == 0 {
            return Ok(());
        }
        buf.extend_from_slice(&chunk[..n]);
    }
}

enum Path {
    Lateness,
    Reset,
}

/// The `{ms}` of a `GET /delay/{ms}` request head, or which lateness path it asks for.
fn parse(head: &[u8]) -> (Option<u64>, Option<Path>) {
    let line = head.split(|&b| b == b'\r').next().unwrap_or_default();
    let mut parts = line.split(|&b| b == b' ');
    let (Some(b"GET"), Some(path)) = (parts.next(), parts.next()) else {
        return (None, None);
    };
    match path {
        b"/lateness" => (None, Some(Path::Lateness)),
        b"/lateness/reset" => (None, Some(Path::Reset)),
        _ => (
            path.strip_prefix(b"/delay/")
                .and_then(|ms| std::str::from_utf8(ms).ok()?.parse().ok()),
            None,
        ),
    }
}
