use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, bail};
use easytier::instance::factory::NativeCoreInstance;
use easytier_core::gateway::{DataPlaneErrorKind, DataPlaneTcpListener, DataPlaneUdpSocket};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream, UdpSocket};
use tokio::sync::{Mutex, Semaphore, mpsc, watch};
use tokio::task::JoinSet;
use tokio_util::sync::CancellationToken;

use crate::protocol::{
    DEFAULT_BASE_PORT, DISCOVERY_PORT, LocalPorts, allowed_ports, is_discovery_port_collision,
};
use crate::rtsp::{copy_with_rtsp_rewrite_or_encrypted, parse_rtsp_key_hex};
use crate::udp_buf::tune_local_udp_socket;

const UDP_BUFFER_SIZE: usize = 65536;
const UDP_SEND_QUEUE_CAPACITY: usize = 512;
const UDP_DP_SEND_TIMEOUT: Duration = Duration::from_millis(50);
const DEFAULT_UDP_IDLE_TIMEOUT: Duration = Duration::from_secs(120);
const TCP_LOCAL_DIAL_TIMEOUT: Duration = Duration::from_secs(5);
const DATA_PLANE_BIND_TIMEOUT: Duration = Duration::from_secs(5);
const OUTBOUND_DIAL_TIMEOUT: Duration = Duration::from_secs(10);
const DEFAULT_PROBE_TIMEOUT: Duration = Duration::from_secs(3);
const MIN_PROBE_TIMEOUT: Duration = Duration::from_millis(200);
const MAX_PROBE_TIMEOUT: Duration = Duration::from_secs(30);
const DEFAULT_DISCOVERY_TIMEOUT: Duration = Duration::from_millis(1500);
const SERVERINFO_FETCH_TIMEOUT: Duration = Duration::from_millis(500);
const MAX_SERVERINFO_BODY_BYTES: u64 = 64 * 1024;
const UNIQUE_ID_CACHE_TTL: Duration = Duration::from_secs(30);
const MAX_UNIQUE_ID_LENGTH: usize = 128;
const MAX_CONCURRENT_DISCOVERY_CONNS: usize = 16;

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct HostDiscoveryInfo {
    base_port: u16,
    version: u8,
    #[serde(rename = "uniqueId", default, skip_serializing_if = "Option::is_none")]
    unique_id: Option<String>,
    #[serde(rename = "hostReady", default, skip_serializing_if = "Option::is_none")]
    host_ready: Option<bool>,
}

/// Metadata advertised by a SideLantern host on virtual discovery port `47980`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PeerDiscoveryResult {
    pub base_port: u16,
    pub unique_id: Option<String>,
    pub host_ready: Option<bool>,
}

fn sanitize_unique_id(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_UNIQUE_ID_LENGTH {
        return None;
    }
    if trimmed.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return None;
    }
    Some(trimmed.to_string())
}

fn extract_unique_id_from_serverinfo(body: &[u8]) -> Option<String> {
    if body.is_empty() {
        return None;
    }
    let text = String::from_utf8_lossy(body);
    // ASCII-only lowercasing preserves byte indices 1:1 with `text`, even with non-ASCII UTF-8.
    let lower = text.to_ascii_lowercase();
    const OPEN_TAG: &str = "<uniqueid";
    const CLOSE_TAG: &str = "</uniqueid>";

    let mut search_from = 0usize;
    while let Some(rel) = lower[search_from..].find(OPEN_TAG) {
        let start = search_from + rel;
        let after_tag = start + OPEN_TAG.len();
        let &next_byte = lower.as_bytes().get(after_tag)?;
        if !matches!(next_byte, b'>' | b' ' | b'\t' | b'\r' | b'\n') {
            search_from = after_tag;
            continue;
        }
        let open_end_rel = lower[after_tag..].find('>')?;
        let val_start = after_tag + open_end_rel + 1;
        let close_rel = lower[val_start..].find(CLOSE_TAG)?;
        return sanitize_unique_id(&text[val_start..val_start + close_rel]);
    }
    None
}

async fn fetch_local_server_unique_id(base_port: u16) -> Option<String> {
    let raw = tokio::time::timeout(SERVERINFO_FETCH_TIMEOUT, async {
        let mut stream = TcpStream::connect((Ipv4Addr::LOCALHOST, base_port)).await?;
        let req = format!(
            "GET /serverinfo HTTP/1.0\r\nHost: 127.0.0.1:{base_port}\r\nConnection: close\r\n\r\n"
        );
        stream.write_all(req.as_bytes()).await?;
        stream.flush().await?;
        let mut buf = Vec::with_capacity(2048);
        let mut limited = stream.take(MAX_SERVERINFO_BODY_BYTES);
        limited.read_to_end(&mut buf).await?;
        Ok::<Vec<u8>, std::io::Error>(buf)
    })
    .await
    .ok()?
    .ok()?;

    let status_end = raw.iter().position(|&b| b == b'\n').unwrap_or(raw.len());
    let status_line = std::str::from_utf8(&raw[..status_end]).ok()?.trim();
    let mut status_parts = status_line.split_whitespace();
    let proto = status_parts.next()?;
    let code = status_parts.next()?;
    if !proto.starts_with("HTTP/1.") || code != "200" {
        return None;
    }

    let body = if let Some(idx) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
        &raw[idx + 4..]
    } else {
        let idx = raw.windows(2).position(|w| w == b"\n\n")?;
        &raw[idx + 2..]
    };
    extract_unique_id_from_serverinfo(body)
}

struct UniqueIdCacheEntry {
    id: String,
    fetched_at: Instant,
}

struct UniqueIdCacheState {
    entry: Option<UniqueIdCacheEntry>,
    in_flight: Option<(u64, watch::Receiver<Option<Option<String>>>)>,
    next_gen: u64,
}

struct LeaderGuard<'a> {
    state: &'a std::sync::Mutex<UniqueIdCacheState>,
    gen_id: u64,
    tx: Option<watch::Sender<Option<Option<String>>>>,
}

impl LeaderGuard<'_> {
    fn finish(mut self, result: Option<String>, fetched_at: Instant) {
        {
            let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(ref id) = result {
                guard.entry = Some(UniqueIdCacheEntry {
                    id: id.clone(),
                    fetched_at,
                });
            }
            if guard
                .in_flight
                .as_ref()
                .is_some_and(|(g, _)| *g == self.gen_id)
            {
                guard.in_flight = None;
            }
        }
        if let Some(tx) = self.tx.take() {
            let _ = tx.send(Some(result));
        }
    }
}

impl Drop for LeaderGuard<'_> {
    fn drop(&mut self) {
        if let Some(tx) = self.tx.take() {
            {
                let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
                if guard
                    .in_flight
                    .as_ref()
                    .is_some_and(|(g, _)| *g == self.gen_id)
                {
                    guard.in_flight = None;
                }
            }
            drop(tx);
        }
    }
}

struct LocalUniqueIdCache {
    base_port: u16,
    ttl: Duration,
    state: std::sync::Mutex<UniqueIdCacheState>,
}

impl LocalUniqueIdCache {
    fn new(base_port: u16, ttl: Duration) -> Self {
        Self {
            base_port,
            ttl,
            state: std::sync::Mutex::new(UniqueIdCacheState {
                entry: None,
                in_flight: None,
                next_gen: 0,
            }),
        }
    }

    async fn get(&self) -> Option<String> {
        self.get_with(Instant::now(), || fetch_local_server_unique_id(self.base_port))
            .await
    }

    async fn get_with<F, Fut>(&self, now: Instant, fetch: F) -> Option<String>
    where
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = Option<String>>,
    {
        let mut fetch = Some(fetch);
        loop {
            let action = {
                let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(entry) = guard.entry.as_ref()
                    && now.saturating_duration_since(entry.fetched_at) < self.ttl
                {
                    return Some(entry.id.clone());
                }
                if let Some((_, rx)) = guard.in_flight.as_ref() {
                    Ok(rx.clone())
                } else {
                    guard.next_gen = guard.next_gen.wrapping_add(1);
                    let gen_id = guard.next_gen;
                    let (tx, rx) = watch::channel(None);
                    guard.in_flight = Some((gen_id, rx));
                    Err(LeaderGuard {
                        state: &self.state,
                        gen_id,
                        tx: Some(tx),
                    })
                }
            };

            match action {
                Ok(mut rx) => loop {
                    if let Some(res) = rx.borrow_and_update().clone() {
                        return res;
                    }
                    if rx.changed().await.is_err() {
                        // Leader was cancelled/dropped before finishing; loop around so a waiter
                        // can promote itself to leader or join the new leader cleanly.
                        break;
                    }
                },
                Err(leader_guard) => {
                    let fetch_fn = fetch.take().expect("fetch only invoked once per call");
                    let fetched = fetch_fn().await.and_then(|raw| sanitize_unique_id(&raw));
                    leader_guard.finish(fetched.clone(), now);
                    return fetched;
                }
            }
        }
    }
}

#[derive(Debug, Clone)]
pub enum DiscoveryError {
    ActiveRefusal(String),
    Transient(String),
}

impl std::fmt::Display for DiscoveryError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::ActiveRefusal(msg) | Self::Transient(msg) => f.write_str(msg),
        }
    }
}

impl std::error::Error for DiscoveryError {}

impl DiscoveryError {
    pub fn is_active_refusal(&self) -> bool {
        matches!(self, Self::ActiveRefusal(_))
    }
}

/// Manages inbound Host GameStream forwarding (strict 6-port whitelist + optional `47980`
/// read-only discovery endpoint) on the EasyTier virtual IP.
pub struct InboundProxy {
    inner: Mutex<InboundProxyInner>,
}

struct InboundProxyInner {
    bound_key: Option<(usize, u16, Ipv4Addr)>,
    cancel: Option<CancellationToken>,
    tasks: JoinSet<()>,
    alive_flags: Vec<Arc<AtomicBool>>,
}

impl Default for InboundProxy {
    fn default() -> Self {
        Self::new()
    }
}

impl InboundProxy {
    pub fn new() -> Self {
        Self {
            inner: Mutex::new(InboundProxyInner {
                bound_key: None,
                cancel: None,
                tasks: JoinSet::new(),
                alive_flags: Vec::new(),
            }),
        }
    }

    /// Starts (or idempotently keeps) inbound TCP/UDP forwarders for the strict 6-port whitelist
    /// plus `47980` discovery unless `base_port` collides with `47980`.
    pub async fn start(
        &self,
        instance: Arc<NativeCoreInstance>,
        base_port: u16,
        bind_ip: Ipv4Addr,
    ) -> Result<()> {
        let spec = allowed_ports(base_port)?;
        let key = (Arc::as_ptr(&instance) as usize, base_port, bind_ip);

        let mut guard = self.inner.lock().await;
        if guard.bound_key == Some(key)
            && !guard.alive_flags.is_empty()
            && guard.alive_flags.iter().all(|f| f.load(Ordering::Acquire))
        {
            return Ok(());
        }

        Self::stop_locked(&mut guard).await;

        let cancel = CancellationToken::new();
        let drop_guard = cancel.clone().drop_guard();
        let mut tasks = JoinSet::new();
        let mut alive_flags = Vec::new();

        // Bind 3 whitelisted GameStream TCP ports (base-5, base, base+21).
        for port in spec.tcp {
            let listener = match instance
                .data_plane_tcp_bind(port, DATA_PLANE_BIND_TIMEOUT)
                .await
            {
                Ok(ln) => ln,
                Err(err) => {
                    cancel.cancel();
                    while tasks.join_next().await.is_some() {}
                    bail!("listen data-plane tcp:{port}: {err}");
                }
            };
            let alive = Arc::new(AtomicBool::new(true));
            alive_flags.push(alive.clone());
            let task_cancel = cancel.child_token();
            tasks.spawn(run_inbound_tcp_listener(listener, port, task_cancel, alive));
        }

        // Bind 3 whitelisted GameStream UDP ports (base+9, base+10, base+11).
        for port in spec.udp {
            let socket = match instance
                .data_plane_udp_bind(port, DATA_PLANE_BIND_TIMEOUT)
                .await
            {
                Ok(sock) => Arc::new(sock),
                Err(err) => {
                    cancel.cancel();
                    while tasks.join_next().await.is_some() {}
                    bail!("listen data-plane udp:{port}: {err}");
                }
            };
            let alive = Arc::new(AtomicBool::new(true));
            alive_flags.push(alive.clone());
            let task_cancel = cancel.child_token();
            tasks.spawn(run_inbound_udp_forwarder(
                socket,
                port,
                DEFAULT_UDP_IDLE_TIMEOUT,
                task_cancel,
                alive,
            ));
        }

        // Bind overlay-only read-only discovery port 47980 unless colliding with spec.tcp.
        if !is_discovery_port_collision(base_port) {
            match instance
                .data_plane_tcp_bind(DISCOVERY_PORT, DATA_PLANE_BIND_TIMEOUT)
                .await
            {
                Ok(disc_ln) => {
                    let task_cancel = cancel.child_token();
                    tasks.spawn(run_discovery_listener(disc_ln, base_port, task_cancel));
                }
                Err(err) => {
                    eprintln!(
                        "easytier discovery port {DISCOVERY_PORT} listen skipped: {err}"
                    );
                }
            }
        }

        guard.bound_key = Some(key);
        guard.cancel = Some(cancel);
        guard.tasks = tasks;
        guard.alive_flags = alive_flags;
        drop_guard.disarm();
        Ok(())
    }

    pub async fn is_active(&self) -> bool {
        let guard = self.inner.lock().await;
        guard.bound_key.is_some()
            && !guard.alive_flags.is_empty()
            && guard.alive_flags.iter().all(|f| f.load(Ordering::Acquire))
    }

    pub async fn stop(&self) {
        let mut guard = self.inner.lock().await;
        Self::stop_locked(&mut guard).await;
    }

    async fn stop_locked(guard: &mut InboundProxyInner) {
        if let Some(cancel) = guard.cancel.take() {
            cancel.cancel();
        }
        while guard.tasks.join_next().await.is_some() {}
        guard.alive_flags.clear();
        guard.bound_key = None;
    }
}

async fn run_inbound_tcp_listener(
    mut listener: DataPlaneTcpListener,
    target_port: u16,
    cancel: CancellationToken,
    alive: Arc<AtomicBool>,
) {
    let mut conns = JoinSet::new();
    loop {
        let accepted = tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            _ = conns.join_next(), if !conns.is_empty() => continue,
            res = listener.accept() => res,
        };
        let Ok((mut src, _peer_addr)) = accepted else {
            break;
        };
        while conns.try_join_next().is_some() {}
        let conn_cancel = cancel.child_token();
        conns.spawn(async move {
            let dst_res = tokio::select! {
                biased;
                _ = conn_cancel.cancelled() => return,
                res = tokio::time::timeout(
                    TCP_LOCAL_DIAL_TIMEOUT,
                    TcpStream::connect((Ipv4Addr::LOCALHOST, target_port)),
                ) => res,
            };
            let mut dst = match dst_res {
                Ok(Ok(stream)) => stream,
                Ok(Err(err)) => {
                    eprintln!("[easytier] inbound tcp dial 127.0.0.1:{target_port} failed: {err}");
                    return;
                }
                Err(_) => {
                    eprintln!("[easytier] inbound tcp dial 127.0.0.1:{target_port} timed out");
                    return;
                }
            };
            let _ = dst.set_nodelay(true);
            tokio::select! {
                biased;
                _ = conn_cancel.cancelled() => {}
                _ = tokio::io::copy_bidirectional(&mut src, &mut dst) => {}
            }
        });
    }
    alive.store(false, Ordering::Release);
    cancel.cancel();
    while conns.join_next().await.is_some() {}
}

fn enqueue_udp_drop_on_full<T>(tx: &mpsc::Sender<T>, item: T) -> bool {
    match tx.try_send(item) {
        Ok(()) | Err(mpsc::error::TrySendError::Full(_)) => true,
        Err(mpsc::error::TrySendError::Closed(_)) => false,
    }
}

struct InboundUdpSession {
    local_tx: mpsc::Sender<Vec<u8>>,
    last_active_ms: AtomicU64,
    cancel: CancellationToken,
}

async fn run_inbound_udp_forwarder(
    dp_sock: Arc<DataPlaneUdpSocket>,
    target_port: u16,
    idle_timeout: Duration,
    cancel: CancellationToken,
    alive: Arc<AtomicBool>,
) {
    let epoch = Instant::now();
    let sessions: Arc<Mutex<HashMap<SocketAddr, Arc<InboundUdpSession>>>> =
        Arc::new(Mutex::new(HashMap::new()));
    let mut session_tasks = JoinSet::new();

    // Decouple DataPlaneUdpSocket send_to into a dedicated bounded-channel writer task so
    // smoltcp send backpressure never stalls local_sock.recv or dp_sock.recv_from, while also
    // preserving tokio_smoltcp::UdpSocket's single-send-waker invariant without a shared mutex.
    let (dp_send_tx, mut dp_send_rx) =
        mpsc::channel::<(Vec<u8>, SocketAddr)>(UDP_SEND_QUEUE_CAPACITY);
    let dp_writer_sock = dp_sock.clone();
    let dp_writer_cancel = cancel.child_token();
    let _dp_writer_guard = dp_writer_cancel.clone().drop_guard();
    let dp_writer_handle = tokio::spawn(async move {
        loop {
            let item = tokio::select! {
                biased;
                _ = dp_writer_cancel.cancelled() => break,
                res = dp_send_rx.recv() => res,
            };
            let Some((pkt, remote_addr)) = item else {
                break;
            };
            tokio::select! {
                biased;
                _ = dp_writer_cancel.cancelled() => break,
                _ = tokio::time::timeout(
                    UDP_DP_SEND_TIMEOUT,
                    dp_writer_sock.send_to(&pkt, remote_addr),
                ) => {}
            }
        }
    });

    // Reaper task
    let reaper_sessions = sessions.clone();
    let reaper_cancel = cancel.child_token();
    let _reaper_guard = reaper_cancel.clone().drop_guard();
    let reaper_handle = tokio::spawn(async move {
        let interval_dur = (idle_timeout / 2).max(Duration::from_millis(25));
        let mut ticker = tokio::time::interval(interval_dur);
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                biased;
                _ = reaper_cancel.cancelled() => break,
                _ = ticker.tick() => {
                    let now_ms = epoch.elapsed().as_millis() as u64;
                    let timeout_ms = idle_timeout.as_millis() as u64;
                    let mut guard = reaper_sessions.lock().await;
                    guard.retain(|_, sess| {
                        let last = sess.last_active_ms.load(Ordering::Relaxed);
                        if now_ms.saturating_sub(last) > timeout_ms {
                            sess.cancel.cancel();
                            false
                        } else {
                            true
                        }
                    });
                }
            }
        }
    });

    let mut buf = vec![0u8; UDP_BUFFER_SIZE];
    loop {
        let recv_res = tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            _ = session_tasks.join_next(), if !session_tasks.is_empty() => continue,
            res = dp_sock.recv_from(&mut buf) => res,
        };
        let Ok((n, remote_addr)) = recv_res else {
            break;
        };
        if n == 0 {
            continue;
        }
        let now_ms = epoch.elapsed().as_millis() as u64;
        let sess = {
            let mut guard = sessions.lock().await;
            if let Some(existing) = guard.get(&remote_addr) {
                existing.clone()
            } else {
                let Ok(local_sock) = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await else {
                    continue;
                };
                let _ = tune_local_udp_socket(&local_sock);
                if local_sock
                    .connect((Ipv4Addr::LOCALHOST, target_port))
                    .await
                    .is_err()
                {
                    continue;
                }
                let local_sock = Arc::new(local_sock);
                let sess_cancel = cancel.child_token();
                let (local_tx, mut local_rx) = mpsc::channel::<Vec<u8>>(UDP_SEND_QUEUE_CAPACITY);
                let sess = Arc::new(InboundUdpSession {
                    local_tx,
                    last_active_ms: AtomicU64::new(now_ms),
                    cancel: sess_cancel.clone(),
                });
                guard.insert(remote_addr, sess.clone());

                while session_tasks.try_join_next().is_some() {}
                let local_writer_sock = local_sock.clone();
                let local_writer_cancel = sess_cancel.clone();
                session_tasks.spawn(async move {
                    loop {
                        let pkt = tokio::select! {
                            biased;
                            _ = local_writer_cancel.cancelled() => break,
                            res = local_rx.recv() => res,
                        };
                        let Some(pkt) = pkt else {
                            break;
                        };
                        if local_writer_sock.send(&pkt).await.is_err() {
                            break;
                        }
                    }
                });

                let reply_dp_tx = dp_send_tx.clone();
                let reply_sessions = sessions.clone();
                let reply_sess = sess.clone();
                session_tasks.spawn(async move {
                    let mut rbuf = vec![0u8; UDP_BUFFER_SIZE];
                    loop {
                        let r = tokio::select! {
                            biased;
                            _ = sess_cancel.cancelled() => break,
                            res = local_sock.recv(&mut rbuf) => res,
                        };
                        let Ok(rn) = r else {
                            break;
                        };
                        if rn > 0 {
                            reply_sess
                                .last_active_ms
                                .store(epoch.elapsed().as_millis() as u64, Ordering::Relaxed);
                            if !enqueue_udp_drop_on_full(
                                &reply_dp_tx,
                                (rbuf[..rn].to_vec(), remote_addr),
                            ) {
                                break;
                            }
                        }
                    }
                    let mut g = reply_sessions.lock().await;
                    if let Some(cur) = g.get(&remote_addr)
                        && Arc::ptr_eq(cur, &reply_sess)
                    {
                        g.remove(&remote_addr);
                    }
                });
                sess
            }
        };
        sess.last_active_ms.store(now_ms, Ordering::Relaxed);
        if !enqueue_udp_drop_on_full(&sess.local_tx, buf[..n].to_vec()) {
            sess.cancel.cancel();
            let mut g = sessions.lock().await;
            if let Some(cur) = g.get(&remote_addr)
                && Arc::ptr_eq(cur, &sess)
            {
                g.remove(&remote_addr);
            }
        }
    }

    alive.store(false, Ordering::Release);
    cancel.cancel();
    drop(dp_send_tx);
    let _ = dp_writer_handle.await;
    let _ = reaper_handle.await;
    while session_tasks.join_next().await.is_some() {}
}

async fn run_discovery_listener(
    mut listener: DataPlaneTcpListener,
    base_port: u16,
    cancel: CancellationToken,
) {
    let uid_cache = Arc::new(LocalUniqueIdCache::new(base_port, UNIQUE_ID_CACHE_TTL));
    let conn_sem = Arc::new(Semaphore::new(MAX_CONCURRENT_DISCOVERY_CONNS));

    let mut handlers = JoinSet::new();
    loop {
        let permit = tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            _ = handlers.join_next(), if !handlers.is_empty() => continue,
            res = conn_sem.clone().acquire_owned() => match res {
                Ok(p) => p,
                Err(_) => break,
            },
        };
        let accepted = tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            _ = handlers.join_next(), if !handlers.is_empty() => continue,
            res = listener.accept() => res,
        };
        let Ok((mut stream, _)) = accepted else {
            break;
        };
        while handlers.try_join_next().is_some() {}
        let uid_cache = uid_cache.clone();
        let conn_cancel = cancel.child_token();
        handlers.spawn(async move {
            let _permit = permit;
            let mut req_buf = [0u8; 1024];
            let read_res = tokio::select! {
                biased;
                _ = conn_cancel.cancelled() => return,
                res = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut req_buf)) => res,
            };
            let Ok(Ok(n)) = read_res else {
                return;
            };
            let req_line = std::str::from_utf8(&req_buf[..n])
                .unwrap_or("")
                .lines()
                .next()
                .unwrap_or("");
            let method = req_line.split_whitespace().next().unwrap_or("");
            let resp = if method.eq_ignore_ascii_case("GET") || method.eq_ignore_ascii_case("HEAD")
            {
                let unique_id = tokio::select! {
                    biased;
                    _ = conn_cancel.cancelled() => return,
                    id = uid_cache.get() => id,
                };
                let host_ready = unique_id.is_some();
                let mut body = serde_json::to_vec(&HostDiscoveryInfo {
                    base_port,
                    version: 1,
                    unique_id,
                    host_ready: Some(host_ready),
                })
                .unwrap_or_default();
                body.push(b'\n');

                let mut out = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                )
                .into_bytes();
                if method.eq_ignore_ascii_case("GET") {
                    out.extend_from_slice(&body);
                }
                out
            } else {
                b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    .to_vec()
            };
            let _ = tokio::time::timeout(Duration::from_secs(2), async {
                let _ = stream.write_all(&resp).await;
                let _ = stream.flush().await;
                let _ = stream.shutdown().await;
            })
            .await;
        });
    }
    cancel.cancel();
    while handlers.join_next().await.is_some() {}
}

/// Manages 6 ephemeral `127.0.0.1` loopback forwarders targeting one remote EasyTier peer,
/// with plaintext and AES-128-GCM RTSP `server_port=` rewriting on `basePort + 21`.
pub struct OutboundProxy {
    inner: Mutex<OutboundProxyInner>,
    rtsp_key: Arc<RwLock<Option<[u8; 16]>>>,
}

struct OutboundProxyInner {
    bound_key: Option<(usize, Ipv4Addr, u16)>,
    local_ports: Option<LocalPorts>,
    cancel: Option<CancellationToken>,
    tasks: JoinSet<()>,
    alive_flags: Vec<Arc<AtomicBool>>,
}

impl Default for OutboundProxy {
    fn default() -> Self {
        Self::new()
    }
}

impl OutboundProxy {
    pub fn new() -> Self {
        Self {
            inner: Mutex::new(OutboundProxyInner {
                bound_key: None,
                local_ports: None,
                cancel: None,
                tasks: JoinSet::new(),
                alive_flags: Vec::new(),
            }),
            rtsp_key: Arc::new(RwLock::new(None)),
        }
    }

    pub fn set_rtsp_key(&self, key: Option<[u8; 16]>) {
        let mut guard = self.rtsp_key.write().unwrap();
        if let Some(prev) = guard.as_mut() {
            prev.fill(0);
        }
        *guard = key;
    }

    pub fn set_rtsp_key_hex(&self, raw_hex: &str) -> Result<()> {
        let parsed = parse_rtsp_key_hex(raw_hex)?;
        self.set_rtsp_key(parsed);
        Ok(())
    }

    fn clear_rtsp_key(&self) {
        let mut guard = self.rtsp_key.write().unwrap();
        if let Some(prev) = guard.as_mut() {
            prev.fill(0);
        }
        *guard = None;
    }

    /// Binds 6 ephemeral `127.0.0.1` loopback listeners/sockets forwarding the whitelisted
    /// GameStream ports to `target_ip:base_port` over `instance`'s DataPlane.
    /// Management port (`base_port + 1`) is never forwarded.
    pub async fn select_target(
        &self,
        instance: Arc<NativeCoreInstance>,
        target_ip: Ipv4Addr,
        base_port: u16,
    ) -> Result<LocalPorts> {
        if target_ip.is_unspecified() {
            bail!("invalid target IP address {target_ip}");
        }
        let effective_base = if base_port == 0 {
            DEFAULT_BASE_PORT
        } else {
            base_port
        };
        let spec = allowed_ports(effective_base)?;
        let key = (Arc::as_ptr(&instance) as usize, target_ip, effective_base);

        let mut guard = self.inner.lock().await;
        if guard.bound_key == Some(key)
            && let Some(ports) = guard.local_ports
            && guard.alive_flags.len() == 6
            && guard.alive_flags.iter().all(|f| f.load(Ordering::Acquire))
        {
            return Ok(ports);
        }

        Self::stop_locked(&mut guard, &self.rtsp_key).await;

        // Bind all 3 UDP loopback sockets and 3 TCP loopback listeners before spawning any tasks so
        // partial bind failure never leaks forwarder or detached reaper tasks.
        let mut udp_sockets = Vec::with_capacity(3);
        let mut udp_ports = [0u16; 3];
        for (i, remote_port) in spec.udp.iter().copied().enumerate() {
            let local_sock = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0))
                .await
                .with_context(|| format!("bind loopback udp for remote {remote_port}"))?;
            let _ = tune_local_udp_socket(&local_sock);
            udp_ports[i] = local_sock.local_addr()?.port();
            udp_sockets.push((local_sock, remote_port));
        }

        let mut tcp_listeners = Vec::with_capacity(3);
        let mut tcp_ports = [0u16; 3];
        for (i, remote_port) in spec.tcp.iter().copied().enumerate() {
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
                .await
                .with_context(|| format!("bind loopback tcp for remote {remote_port}"))?;
            tcp_ports[i] = listener.local_addr()?.port();
            tcp_listeners.push((listener, remote_port));
        }

        let cancel = CancellationToken::new();
        let drop_guard = cancel.clone().drop_guard();
        let mut tasks = JoinSet::new();
        let mut alive_flags = Vec::with_capacity(6);

        for (local_sock, remote_port) in udp_sockets {
            let alive = Arc::new(AtomicBool::new(true));
            alive_flags.push(alive.clone());
            let task_cancel = cancel.child_token();
            tasks.spawn(run_outbound_udp_forwarder(
                Arc::new(local_sock),
                instance.clone(),
                SocketAddr::new(IpAddr::V4(target_ip), remote_port),
                DEFAULT_UDP_IDLE_TIMEOUT,
                task_cancel,
                alive,
            ));
        }

        let rtsp_port_map = Arc::new(HashMap::from([
            (spec.udp[0], udp_ports[0]),
            (spec.udp[1], udp_ports[1]),
            (spec.udp[2], udp_ports[2]),
        ]));

        for (listener, remote_port) in tcp_listeners {
            let alive = Arc::new(AtomicBool::new(true));
            alive_flags.push(alive.clone());
            let task_cancel = cancel.child_token();
            let rtsp_cfg = if remote_port == effective_base + 21 {
                Some((rtsp_port_map.clone(), self.rtsp_key.clone()))
            } else {
                None
            };
            tasks.spawn(run_outbound_tcp_forwarder(
                listener,
                instance.clone(),
                SocketAddr::new(IpAddr::V4(target_ip), remote_port),
                rtsp_cfg,
                task_cancel,
                alive,
            ));
        }

        let local_ports = LocalPorts {
            https: tcp_ports[0],
            http: tcp_ports[1],
            rtsp: tcp_ports[2],
            video: udp_ports[0],
            control: udp_ports[1],
            audio: udp_ports[2],
        };

        guard.bound_key = Some(key);
        guard.local_ports = Some(local_ports);
        guard.cancel = Some(cancel);
        guard.tasks = tasks;
        guard.alive_flags = alive_flags;
        drop_guard.disarm();
        Ok(local_ports)
    }

    pub async fn is_active(&self) -> bool {
        let guard = self.inner.lock().await;
        guard.bound_key.is_some()
            && guard.alive_flags.len() == 6
            && guard.alive_flags.iter().all(|f| f.load(Ordering::Acquire))
    }

    pub async fn clear(&self) {
        let mut guard = self.inner.lock().await;
        Self::stop_locked(&mut guard, &self.rtsp_key).await;
    }

    async fn stop_locked(
        guard: &mut OutboundProxyInner,
        rtsp_key: &Arc<RwLock<Option<[u8; 16]>>>,
    ) {
        if let Some(cancel) = guard.cancel.take() {
            cancel.cancel();
        }
        while guard.tasks.join_next().await.is_some() {}
        guard.alive_flags.clear();
        guard.bound_key = None;
        guard.local_ports = None;
        let mut k = rtsp_key.write().unwrap();
        if let Some(prev) = k.as_mut() {
            prev.fill(0);
        }
        *k = None;
    }
}

impl Drop for OutboundProxy {
    fn drop(&mut self) {
        self.clear_rtsp_key();
    }
}

type RtspRewriteConfig = (Arc<HashMap<u16, u16>>, Arc<RwLock<Option<[u8; 16]>>>);

async fn run_outbound_tcp_forwarder(
    listener: TcpListener,
    instance: Arc<NativeCoreInstance>,
    target_addr: SocketAddr,
    rtsp_cfg: Option<RtspRewriteConfig>,
    cancel: CancellationToken,
    alive: Arc<AtomicBool>,
) {
    let mut conns = JoinSet::new();
    loop {
        let accepted = tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            _ = conns.join_next(), if !conns.is_empty() => continue,
            res = listener.accept() => res,
        };
        let Ok((src, _)) = accepted else {
            break;
        };
        while conns.try_join_next().is_some() {}
        let _ = src.set_nodelay(true);
        let inst = instance.clone();
        let rtsp = rtsp_cfg.clone();
        let conn_cancel = cancel.child_token();
        conns.spawn(async move {
            let dst_res = tokio::select! {
                biased;
                _ = conn_cancel.cancelled() => return,
                res = inst.data_plane_tcp_connect(target_addr, OUTBOUND_DIAL_TIMEOUT) => res,
            };
            let dst = match dst_res {
                Ok(stream) => stream,
                Err(err) => {
                    eprintln!("[easytier] outbound tcp connect {target_addr} failed: {err}");
                    return;
                }
            };
            if let Some((port_map, key_lock)) = rtsp {
                let key_snapshot = *key_lock.read().unwrap();
                let (mut src_r, mut src_w) = tokio::io::split(src);
                let (dst_r, mut dst_w) = tokio::io::split(dst);
                let c2s = async {
                    let _ = tokio::io::copy(&mut src_r, &mut dst_w).await;
                    let _ = dst_w.shutdown().await;
                };
                let s2c = async {
                    let _ = copy_with_rtsp_rewrite_or_encrypted(
                        dst_r,
                        &mut src_w,
                        &port_map,
                        key_snapshot,
                    )
                    .await;
                    let _ = src_w.shutdown().await;
                };
                tokio::select! {
                    biased;
                    _ = conn_cancel.cancelled() => {}
                    _ = async { tokio::join!(c2s, s2c); } => {}
                }
            } else {
                let mut src = src;
                let mut dst = dst;
                tokio::select! {
                    biased;
                    _ = conn_cancel.cancelled() => {}
                    _ = tokio::io::copy_bidirectional(&mut src, &mut dst) => {}
                }
            }
        });
    }
    alive.store(false, Ordering::Release);
    cancel.cancel();
    while conns.join_next().await.is_some() {}
}

struct OutboundUdpSession {
    dp_send_tx: mpsc::Sender<Vec<u8>>,
    last_active_ms: AtomicU64,
    cancel: CancellationToken,
}

async fn run_outbound_udp_forwarder(
    local_sock: Arc<UdpSocket>,
    instance: Arc<NativeCoreInstance>,
    target_addr: SocketAddr,
    idle_timeout: Duration,
    cancel: CancellationToken,
    alive: Arc<AtomicBool>,
) {
    let epoch = Instant::now();
    let sessions: Arc<Mutex<HashMap<SocketAddr, Arc<OutboundUdpSession>>>> =
        Arc::new(Mutex::new(HashMap::new()));
    let mut session_tasks = JoinSet::new();

    // Decouple local_sock.send_to into a dedicated bounded-channel writer task so local UDP
    // backpressure never stalls dp_sock.recv_from.
    let (local_send_tx, mut local_send_rx) =
        mpsc::channel::<(Vec<u8>, SocketAddr)>(UDP_SEND_QUEUE_CAPACITY);
    let local_writer_sock = local_sock.clone();
    let local_writer_cancel = cancel.child_token();
    let _local_writer_guard = local_writer_cancel.clone().drop_guard();
    let local_writer_handle = tokio::spawn(async move {
        loop {
            let item = tokio::select! {
                biased;
                _ = local_writer_cancel.cancelled() => break,
                res = local_send_rx.recv() => res,
            };
            let Some((pkt, client_addr)) = item else {
                break;
            };
            let _ = local_writer_sock.send_to(&pkt, client_addr).await;
        }
    });

    let reaper_sessions = sessions.clone();
    let reaper_cancel = cancel.child_token();
    let _reaper_guard = reaper_cancel.clone().drop_guard();
    let reaper_handle = tokio::spawn(async move {
        let interval_dur = (idle_timeout / 2).max(Duration::from_millis(25));
        let mut ticker = tokio::time::interval(interval_dur);
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                biased;
                _ = reaper_cancel.cancelled() => break,
                _ = ticker.tick() => {
                    let now_ms = epoch.elapsed().as_millis() as u64;
                    let timeout_ms = idle_timeout.as_millis() as u64;
                    let mut guard = reaper_sessions.lock().await;
                    guard.retain(|_, sess| {
                        let last = sess.last_active_ms.load(Ordering::Relaxed);
                        if now_ms.saturating_sub(last) > timeout_ms {
                            sess.cancel.cancel();
                            false
                        } else {
                            true
                        }
                    });
                }
            }
        }
    });

    let mut buf = vec![0u8; UDP_BUFFER_SIZE];
    loop {
        let recv_res = tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            _ = session_tasks.join_next(), if !session_tasks.is_empty() => continue,
            res = local_sock.recv_from(&mut buf) => res,
        };
        let (n, client_addr) = match recv_res {
            Ok(pair) => pair,
            Err(_) => {
                if cancel.is_cancelled() {
                    break;
                }
                // Ignore transient per-packet socket errors (e.g. Windows WSAECONNRESET) while active.
                continue;
            }
        };
        if n == 0 {
            continue;
        }
        let now_ms = epoch.elapsed().as_millis() as u64;
        let existing = sessions.lock().await.get(&client_addr).cloned();
        let sess = match existing {
            Some(s) => s,
            None => {
                let dp_res = tokio::select! {
                    biased;
                    _ = cancel.cancelled() => break,
                    res = instance.data_plane_udp_bind(0, OUTBOUND_DIAL_TIMEOUT) => res,
                };
                let Ok(dp_sock) = dp_res else {
                    continue;
                };
                let dp_sock = Arc::new(dp_sock);
                let mut guard = sessions.lock().await;
                if let Some(race) = guard.get(&client_addr) {
                    race.clone()
                } else {
                    let sess_cancel = cancel.child_token();
                    let (dp_send_tx, mut dp_send_rx) =
                        mpsc::channel::<Vec<u8>>(UDP_SEND_QUEUE_CAPACITY);
                    let sess = Arc::new(OutboundUdpSession {
                        dp_send_tx,
                        last_active_ms: AtomicU64::new(now_ms),
                        cancel: sess_cancel.clone(),
                    });
                    guard.insert(client_addr, sess.clone());

                    while session_tasks.try_join_next().is_some() {}
                    let dp_writer_sock = dp_sock.clone();
                    let dp_writer_cancel = sess_cancel.clone();
                    session_tasks.spawn(async move {
                        loop {
                            let pkt = tokio::select! {
                                biased;
                                _ = dp_writer_cancel.cancelled() => break,
                                res = dp_send_rx.recv() => res,
                            };
                            let Some(pkt) = pkt else {
                                break;
                            };
                            tokio::select! {
                                biased;
                                _ = dp_writer_cancel.cancelled() => break,
                                res = tokio::time::timeout(
                                    UDP_DP_SEND_TIMEOUT,
                                    dp_writer_sock.send_to(&pkt, target_addr),
                                ) => {
                                    if let Ok(Err(_)) = res {
                                        break;
                                    }
                                }
                            }
                        }
                    });

                    let reply_local_tx = local_send_tx.clone();
                    let reply_sessions = sessions.clone();
                    let reply_sess = sess.clone();
                    session_tasks.spawn(async move {
                        let mut rbuf = vec![0u8; UDP_BUFFER_SIZE];
                        loop {
                            let r = tokio::select! {
                                biased;
                                _ = sess_cancel.cancelled() => break,
                                res = dp_sock.recv_from(&mut rbuf) => res,
                            };
                            let Ok((rn, _src_addr)) = r else {
                                break;
                            };
                            if rn > 0 {
                                reply_sess
                                    .last_active_ms
                                    .store(epoch.elapsed().as_millis() as u64, Ordering::Relaxed);
                                if !enqueue_udp_drop_on_full(
                                    &reply_local_tx,
                                    (rbuf[..rn].to_vec(), client_addr),
                                ) {
                                    break;
                                }
                            }
                        }
                        let mut g = reply_sessions.lock().await;
                        if let Some(cur) = g.get(&client_addr)
                            && Arc::ptr_eq(cur, &reply_sess)
                        {
                            g.remove(&client_addr);
                        }
                    });
                    sess
                }
            }
        };
        sess.last_active_ms.store(now_ms, Ordering::Relaxed);
        if !enqueue_udp_drop_on_full(&sess.dp_send_tx, buf[..n].to_vec()) {
            sess.cancel.cancel();
            let mut g = sessions.lock().await;
            if let Some(cur) = g.get(&client_addr)
                && Arc::ptr_eq(cur, &sess)
            {
                g.remove(&client_addr);
            }
        }
    }

    alive.store(false, Ordering::Release);
    cancel.cancel();
    drop(local_send_tx);
    let _ = local_writer_handle.await;
    let _ = reaper_handle.await;
    while session_tasks.join_next().await.is_some() {}
}

/// Non-disruptive TCP reachability probe to `target_ip:base_port` over EasyTier DataPlane.
/// Does NOT disturb any active `OutboundProxy` target.
pub async fn probe_host_tcp(
    instance: &NativeCoreInstance,
    target_ip: Ipv4Addr,
    base_port: u16,
    timeout: Duration,
) -> Result<()> {
    if target_ip.is_unspecified() {
        bail!("invalid target IP address {target_ip}");
    }
    let effective_base = if base_port == 0 {
        DEFAULT_BASE_PORT
    } else {
        base_port
    };
    allowed_ports(effective_base)?;

    let effective_timeout = if timeout.is_zero() {
        DEFAULT_PROBE_TIMEOUT
    } else {
        timeout.clamp(MIN_PROBE_TIMEOUT, MAX_PROBE_TIMEOUT)
    };

    let dst = SocketAddr::new(IpAddr::V4(target_ip), effective_base);
    let stream = instance
        .data_plane_tcp_connect(dst, effective_timeout)
        .await
        .map_err(|e| anyhow!("probe tcp {dst}: {e}"))?;
    drop(stream);
    Ok(())
}

fn parse_discovery_response(raw: &[u8]) -> std::result::Result<PeerDiscoveryResult, DiscoveryError> {
    let body = if let Some(idx) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
        &raw[idx + 4..]
    } else if let Some(idx) = raw.windows(2).position(|w| w == b"\n\n") {
        &raw[idx + 2..]
    } else {
        raw
    };

    let trimmed = std::str::from_utf8(body)
        .map_err(|e| DiscoveryError::ActiveRefusal(format!("invalid discovery utf8: {e}")))?
        .trim();
    let info: HostDiscoveryInfo = serde_json::from_str(trimmed)
        .map_err(|e| DiscoveryError::ActiveRefusal(format!("invalid discovery json: {e}")))?;
    allowed_ports(info.base_port)
        .map_err(|e| DiscoveryError::ActiveRefusal(format!("invalid discovery basePort: {e}")))?;
    Ok(PeerDiscoveryResult {
        base_port: info.base_port,
        unique_id: info.unique_id.as_deref().and_then(sanitize_unique_id),
        host_ready: info.host_ready,
    })
}

/// Queries a SideLantern EasyTier peer's virtual discovery port (`47980`) to learn its
/// configured GameStream `basePort` and optional Sunshine `uniqueId`.
/// Backward-compatible with older hosts that omit `uniqueId`.
pub async fn query_peer_discovery(
    instance: &NativeCoreInstance,
    target_ip: Ipv4Addr,
    timeout: Duration,
) -> std::result::Result<PeerDiscoveryResult, DiscoveryError> {
    if target_ip.is_unspecified() {
        return Err(DiscoveryError::Transient(format!(
            "invalid target IP address {target_ip}"
        )));
    }
    let effective_timeout = if timeout.is_zero() {
        DEFAULT_DISCOVERY_TIMEOUT
    } else {
        timeout
    };
    let deadline = Instant::now() + effective_timeout;
    let dst = SocketAddr::new(IpAddr::V4(target_ip), DISCOVERY_PORT);

    let mut stream = instance
        .data_plane_tcp_connect(dst, effective_timeout)
        .await
        .map_err(|err| match err.kind() {
            DataPlaneErrorKind::ConnectionRefused => DiscoveryError::ActiveRefusal(err.to_string()),
            _ => DiscoveryError::Transient(err.to_string()),
        })?;

    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        return Err(DiscoveryError::Transient("discovery timeout".to_string()));
    }

    let io_res = tokio::time::timeout(remaining, async {
        stream
            .write_all(b"GET /info HTTP/1.0\r\nHost: sidelantern\r\nConnection: close\r\n\r\n")
            .await?;
        stream.flush().await?;
        let mut raw = Vec::with_capacity(512);
        let mut limited = stream.take(4096);
        limited.read_to_end(&mut raw).await?;
        Ok::<Vec<u8>, std::io::Error>(raw)
    })
    .await
    .map_err(|_| DiscoveryError::Transient("discovery read timeout".to_string()))?
    .map_err(|e| DiscoveryError::Transient(e.to_string()))?;

    parse_discovery_response(&io_res)
}

/// Queries a SideLantern EasyTier peer's virtual discovery port (`47980`) to learn its
/// configured GameStream `basePort`.
pub async fn query_peer_base_port(
    instance: &NativeCoreInstance,
    target_ip: Ipv4Addr,
    timeout: Duration,
) -> std::result::Result<u16, DiscoveryError> {
    query_peer_discovery(instance, target_ip, timeout)
        .await
        .map(|info| info.base_port)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extract_unique_id_from_serverinfo_handles_valid_and_edge_cases() {
        assert_eq!(
            extract_unique_id_from_serverinfo(
                br#"<?xml version="1.0"?><root status_code="200"><hostname>StudioPC</hostname><uniqueid>ABCDEF-1234</uniqueid></root>"#
            ),
            Some("ABCDEF-1234".to_string())
        );
        // Non-ASCII UTF-8 before tag preserves byte indices and exact casing
        assert_eq!(
            extract_unique_id_from_serverinfo(
                "<root><hostname>我的台式机</hostname><UniqueID attr=\"1\">  Host-Id-99  </UniqueID></root>".as_bytes()
            ),
            Some("Host-Id-99".to_string())
        );
        // Skips similarly prefixed tag <uniqueid2>
        assert_eq!(
            extract_unique_id_from_serverinfo(
                b"<root><uniqueid2>WRONG</uniqueid2><uniqueid>RIGHT</uniqueid></root>"
            ),
            Some("RIGHT".to_string())
        );
        // Rejects empty, missing, control chars, and overlong values
        assert_eq!(
            extract_unique_id_from_serverinfo(b"<root><uniqueid>   </uniqueid></root>"),
            None
        );
        assert_eq!(
            extract_unique_id_from_serverinfo(b"<root><hostname>PC</hostname></root>"),
            None
        );
        assert_eq!(
            extract_unique_id_from_serverinfo(b"<root><uniqueid>abc\ndef</uniqueid></root>"),
            None
        );
        let overlong = format!("<root><uniqueid>{}</uniqueid></root>", "A".repeat(129));
        assert_eq!(extract_unique_id_from_serverinfo(overlong.as_bytes()), None);
    }

    #[test]
    fn parse_discovery_response_supports_unique_id_and_legacy_json() {
        let modern = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"basePort\":48989,\"version\":1,\"uniqueId\":\"  UID-001  \"}\n";
        let res = parse_discovery_response(modern).expect("modern response should parse");
        assert_eq!(
            res,
            PeerDiscoveryResult {
                base_port: 48989,
                unique_id: Some("UID-001".to_string()),
                host_ready: None,
            }
        );

        let legacy = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"basePort\":47989,\"version\":1}\n";
        let res_legacy = parse_discovery_response(legacy).expect("legacy response should parse");
        assert_eq!(
            res_legacy,
            PeerDiscoveryResult {
                base_port: 47989,
                unique_id: None,
                host_ready: None,
            }
        );

        let invalid = b"HTTP/1.1 200 OK\r\n\r\n{\"basePort\":80,\"version\":1}\n";
        assert!(parse_discovery_response(invalid).unwrap_err().is_active_refusal());
    }

    #[tokio::test]
    async fn local_unique_id_cache_ttl_and_unavailable_fallback() {
        let cache = LocalUniqueIdCache::new(47989, Duration::from_secs(30));
        let t0 = Instant::now();

        // Unavailable initially -> returns None and does NOT cache failure
        assert_eq!(cache.get_with(t0, || async { None }).await, None);

        // Available next -> returns ID and caches it
        assert_eq!(
            cache
                .get_with(t0 + Duration::from_secs(1), || async {
                    Some("  UID-1  ".to_string())
                })
                .await,
            Some("UID-1".to_string())
        );

        // Within TTL -> returns cached value without invoking fetcher
        let called = Arc::new(AtomicBool::new(false));
        let called_clone = called.clone();
        assert_eq!(
            cache
                .get_with(t0 + Duration::from_secs(15), move || async move {
                    called_clone.store(true, Ordering::SeqCst);
                    Some("SHOULD-NOT-RUN".to_string())
                })
                .await,
            Some("UID-1".to_string())
        );
        assert!(!called.load(Ordering::SeqCst));

        // After TTL expiry -> refreshes uniqueId
        assert_eq!(
            cache
                .get_with(t0 + Duration::from_secs(35), || async {
                    Some("UID-2".to_string())
                })
                .await,
            Some("UID-2".to_string())
        );
    }

    #[tokio::test]
    async fn fetch_local_server_unique_id_reads_loopback_http_and_handles_unavailable() {
        let ln = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let port = ln.local_addr().unwrap().port();
        let srv = tokio::spawn(async move {
            if let Ok((mut s, _)) = ln.accept().await {
                let mut req = [0u8; 512];
                let _ = s.read(&mut req).await;
                let resp = "HTTP/1.0 200 OK\r\nContent-Type: application/xml\r\n\r\n<root status_code=\"200\"><hostname>PC</hostname><uniqueid>LOOPBACK-UID-42</uniqueid></root>";
                let _ = s.write_all(resp.as_bytes()).await;
                let _ = s.shutdown().await;
            }
        });

        let got = fetch_local_server_unique_id(port).await;
        assert_eq!(got.as_deref(), Some("LOOPBACK-UID-42"));
        let _ = srv.await;

        // After server closes, returns None cleanly without erroring
        assert_eq!(fetch_local_server_unique_id(port).await, None);
    }

    #[tokio::test]
    async fn local_unique_id_cache_coalesces_concurrent_misses() {
        let cache = Arc::new(LocalUniqueIdCache::new(47989, Duration::from_secs(30)));
        let now = Instant::now();
        let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let started = Arc::new(tokio::sync::Notify::new());
        let release = Arc::new(tokio::sync::Notify::new());

        let mut tasks = JoinSet::new();
        for _ in 0..12 {
            let cache = cache.clone();
            let calls = calls.clone();
            let started = started.clone();
            let release = release.clone();
            tasks.spawn(async move {
                cache
                    .get_with(now, move || async move {
                        if calls.fetch_add(1, Ordering::SeqCst) == 0 {
                            started.notify_one();
                        }
                        release.notified().await;
                        Some("COALESCED-UID-42".to_string())
                    })
                    .await
            });
        }

        started.notified().await;
        tokio::time::sleep(Duration::from_millis(20)).await;
        release.notify_waiters();

        while let Some(res) = tasks.join_next().await {
            assert_eq!(res.unwrap(), Some("COALESCED-UID-42".to_string()));
        }
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn local_unique_id_cache_leader_cancel_unblocks_waiters() {
        let cache = Arc::new(LocalUniqueIdCache::new(47989, Duration::from_secs(30)));
        let now = Instant::now();
        let leader_started = Arc::new(tokio::sync::Notify::new());
        let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));

        // Spawn leader whose fetch never completes, then abort it while a waiter is subscribed.
        let leader_cache = cache.clone();
        let leader_started_clone = leader_started.clone();
        let leader_calls = calls.clone();
        let leader_handle = tokio::spawn(async move {
            leader_cache
                .get_with(now, move || async move {
                    leader_calls.fetch_add(1, Ordering::SeqCst);
                    leader_started_clone.notify_one();
                    std::future::pending::<Option<String>>().await
                })
                .await
        });

        leader_started.notified().await;

        let waiter_cache = cache.clone();
        let waiter_calls = calls.clone();
        let waiter_handle = tokio::spawn(async move {
            waiter_cache
                .get_with(now, move || async move {
                    waiter_calls.fetch_add(1, Ordering::SeqCst);
                    Some("RECOVERED-AFTER-CANCEL".to_string())
                })
                .await
        });

        // Give waiter time to subscribe to the leader's in-flight watch channel.
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        // Cancel/drop leader mid-flight: Drop guard must clear in_flight and wake waiter.
        leader_handle.abort();
        let _ = leader_handle.await;

        let waiter_res = tokio::time::timeout(Duration::from_secs(2), waiter_handle)
            .await
            .expect("waiter must not hang when leader is cancelled")
            .expect("waiter task should succeed");
        assert_eq!(waiter_res, Some("RECOVERED-AFTER-CANCEL".to_string()));
        assert_eq!(calls.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn enqueue_udp_drop_on_full_never_blocks_recv_and_reports_closed() {
        let (tx, mut rx) = mpsc::channel::<Vec<u8>>(2);
        assert!(enqueue_udp_drop_on_full(&tx, vec![1]));
        assert!(enqueue_udp_drop_on_full(&tx, vec![2]));
        // Full queue drops new item immediately without blocking, keeping receiver alive
        assert!(enqueue_udp_drop_on_full(&tx, vec![3]));

        assert_eq!(rx.recv().await, Some(vec![1]));
        assert_eq!(rx.recv().await, Some(vec![2]));
        assert!(enqueue_udp_drop_on_full(&tx, vec![4]));
        assert_eq!(rx.recv().await, Some(vec![4]));

        drop(rx);
        assert!(!enqueue_udp_drop_on_full(&tx, vec![5]));
    }
}
