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
use tokio::sync::Mutex;
use tokio::task::JoinSet;
use tokio_util::sync::CancellationToken;

use crate::protocol::{
    DEFAULT_BASE_PORT, DISCOVERY_PORT, LocalPorts, allowed_ports, is_discovery_port_collision,
};
use crate::rtsp::{copy_with_rtsp_rewrite_or_encrypted, parse_rtsp_key_hex};
use crate::udp_buf::tune_local_udp_socket;

const UDP_BUFFER_SIZE: usize = 65536;
const DEFAULT_UDP_IDLE_TIMEOUT: Duration = Duration::from_secs(120);
const TCP_LOCAL_DIAL_TIMEOUT: Duration = Duration::from_secs(5);
const DATA_PLANE_BIND_TIMEOUT: Duration = Duration::from_secs(5);
const OUTBOUND_DIAL_TIMEOUT: Duration = Duration::from_secs(10);
const DEFAULT_PROBE_TIMEOUT: Duration = Duration::from_secs(3);
const MIN_PROBE_TIMEOUT: Duration = Duration::from_millis(200);
const MAX_PROBE_TIMEOUT: Duration = Duration::from_secs(30);
const DEFAULT_DISCOVERY_TIMEOUT: Duration = Duration::from_millis(1500);

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct HostDiscoveryInfo {
    base_port: u16,
    version: u8,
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
            let Ok(Ok(mut dst)) = dst_res else {
                return;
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

struct InboundUdpSession {
    local_sock: Arc<UdpSocket>,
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
    // Serialize outbound send_to calls on the shared smoltcp DataPlaneUdpSocket because
    // tokio_smoltcp::UdpSocket only retains a single send waker per socket.
    let dp_send_lock: Arc<Mutex<()>> = Arc::new(Mutex::new(()));
    let mut session_tasks = JoinSet::new();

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
                let sess = Arc::new(InboundUdpSession {
                    local_sock: local_sock.clone(),
                    last_active_ms: AtomicU64::new(now_ms),
                    cancel: sess_cancel.clone(),
                });
                guard.insert(remote_addr, sess.clone());

                while session_tasks.try_join_next().is_some() {}
                let reply_dp = dp_sock.clone();
                let reply_send_lock = dp_send_lock.clone();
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
                            let send_guard = tokio::select! {
                                biased;
                                _ = sess_cancel.cancelled() => break,
                                g = reply_send_lock.lock() => g,
                            };
                            let send_res = tokio::select! {
                                biased;
                                _ = sess_cancel.cancelled() => break,
                                res = reply_dp.send_to(&rbuf[..rn], remote_addr) => res,
                            };
                            drop(send_guard);
                            if send_res.is_err() {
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
        let _ = sess.local_sock.send(&buf[..n]).await;
    }

    alive.store(false, Ordering::Release);
    cancel.cancel();
    let _ = reaper_handle.await;
    while session_tasks.join_next().await.is_some() {}
}

async fn run_discovery_listener(
    mut listener: DataPlaneTcpListener,
    base_port: u16,
    cancel: CancellationToken,
) {
    let mut body = serde_json::to_vec(&HostDiscoveryInfo {
        base_port,
        version: 1,
    })
    .unwrap_or_default();
    body.push(b'\n');
    let body = Arc::new(body);

    let mut handlers = JoinSet::new();
    loop {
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
        let body = body.clone();
        let conn_cancel = cancel.child_token();
        handlers.spawn(async move {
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
            let resp = if method.eq_ignore_ascii_case("GET") {
                let mut out = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                )
                .into_bytes();
                out.extend_from_slice(&body);
                out
            } else if method.eq_ignore_ascii_case("HEAD") {
                format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                )
                .into_bytes()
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
            let Ok(dst) = dst_res else {
                return;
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
    dp_sock: Arc<DataPlaneUdpSocket>,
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
                    let sess = Arc::new(OutboundUdpSession {
                        dp_sock: dp_sock.clone(),
                        last_active_ms: AtomicU64::new(now_ms),
                        cancel: sess_cancel.clone(),
                    });
                    guard.insert(client_addr, sess.clone());

                    while session_tasks.try_join_next().is_some() {}
                    let reply_local = local_sock.clone();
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
                                let _ = reply_local.send_to(&rbuf[..rn], client_addr).await;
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
        tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            _ = sess.dp_sock.send_to(&buf[..n], target_addr) => {}
        }
    }

    alive.store(false, Ordering::Release);
    cancel.cancel();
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

/// Queries a SideLantern EasyTier peer's virtual discovery port (`47980`) to learn its
/// configured GameStream `basePort`.
pub async fn query_peer_base_port(
    instance: &NativeCoreInstance,
    target_ip: Ipv4Addr,
    timeout: Duration,
) -> std::result::Result<u16, DiscoveryError> {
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

    let body = if let Some(idx) = io_res.windows(4).position(|w| w == b"\r\n\r\n") {
        &io_res[idx + 4..]
    } else if let Some(idx) = io_res.windows(2).position(|w| w == b"\n\n") {
        &io_res[idx + 2..]
    } else {
        &io_res[..]
    };

    let trimmed = std::str::from_utf8(body)
        .map_err(|e| DiscoveryError::ActiveRefusal(format!("invalid discovery utf8: {e}")))?
        .trim();
    let info: HostDiscoveryInfo = serde_json::from_str(trimmed)
        .map_err(|e| DiscoveryError::ActiveRefusal(format!("invalid discovery json: {e}")))?;
    allowed_ports(info.base_port)
        .map_err(|e| DiscoveryError::ActiveRefusal(format!("invalid discovery basePort: {e}")))?;
    Ok(info.base_port)
}
