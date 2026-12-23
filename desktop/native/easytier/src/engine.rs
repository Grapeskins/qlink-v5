use std::collections::{HashMap, HashSet};
use std::net::Ipv4Addr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow};
use cidr::Ipv4Inet;
use easytier::common::global_ctx::GlobalCtxEvent;
use easytier::instance::factory::{
    NativeCoreInstance, create_native_instance, subscribe_native_instance_event,
};
use easytier_core::config::toml::{ConfigLoader, NetworkIdentity, PeerConfig, TomlConfig};
use easytier_core::peers::peer_manager::{NodeSnapshot, PeerSnapshot};
use easytier_proto::common::CompressionAlgoPb;
use easytier_proto::core_peer::peer::Route;
use tokio::sync::{Mutex, Semaphore};
use tokio::task::JoinSet;
use tokio_util::sync::CancellationToken;
use url::Url;
use uuid::Uuid;

use crate::forward::{
    DiscoveryError, InboundProxy, OutboundProxy, PeerDiscoveryResult, probe_host_tcp,
    query_peer_discovery,
};
use crate::protocol::{
    Command, DEFAULT_BASE_PORT, Event, MAX_WAIT_DIRECT_TIMEOUT_MS, PeerInfo, allowed_ports,
    direct_addr_ip_family, is_sidelantern_hostname, sanitize_hostname, sort_peers,
};
use crate::rtsp::parse_rtsp_key_hex;

const ALLOWED_PEER_SCHEMES: &[&str] = &["tcp", "udp"];

const POLL_INTERVAL_STARTING: Duration = Duration::from_millis(250);
const POLL_INTERVAL_UNREACHABLE: Duration = Duration::from_secs(1);
const POLL_INTERVAL_RUNNING: Duration = Duration::from_secs(3);
const SIGNALING_UNREACHABLE_THRESHOLD: Duration = Duration::from_secs(6);
const DEFAULT_UNREACHABLE_MESSAGE: &str =
    "Unable to reach configured EasyTier node(s); check node address, port, DNS, or firewall";
const FAST_BURST_DURATION: Duration = Duration::from_secs(3);
const FAST_BURST_INTERVAL: Duration = Duration::from_millis(350);
const WAIT_DIRECT_POLL_INTERVAL: Duration = Duration::from_millis(150);
const PEER_PORT_COOLDOWN: Duration = Duration::from_secs(15);
const PEER_PORT_TIMEOUT: Duration = Duration::from_millis(1500);
const WARMUP_COOLDOWN: Duration = Duration::from_secs(2);
const MAX_CONCURRENT_PORT_PROBES: usize = 4;
const MAX_CONCURRENT_WARMUP_PROBES: usize = 4;
const MAX_CONCURRENT_WAIT_DIRECT: usize = 8;

/// Thread-safe event sink used by `EasyTierHelper` to emit NDJSON events.
pub type EventSink = Arc<dyn Fn(Event) + Send + Sync>;

/// Pure-userspace EasyTier lifecycle, peer/route mapping, and GameStream proxy controller.
#[derive(Clone)]
pub struct EasyTierHelper {
    sink: EventSink,
    inner: Arc<Mutex<HelperState>>,
    inbound: Arc<InboundProxy>,
    outbound: Arc<OutboundProxy>,
    port_probe_sem: Arc<Semaphore>,
    warmup_sem: Arc<Semaphore>,
    wait_direct_sem: Arc<Semaphore>,
}

struct HelperState {
    instance: Option<Arc<NativeCoreInstance>>,
    cancel: Option<CancellationToken>,
    tasks: JoinSet<()>,
    base_port: u16,
    hostname: String,
    hosting_enabled: bool,
    requires_signaling: bool,
    was_connected: bool,
    is_running: bool,
    disconnected_since: Option<Instant>,
    last_connect_error: Option<String>,
    unreachable_threshold: Duration,
    last_state_json: String,
    last_peers_json: String,
    peer_discovery: HashMap<Ipv4Addr, PeerDiscoveryResult>,
    peer_port_last_probe: HashMap<Ipv4Addr, Instant>,
    warmup_last_probe: HashMap<Ipv4Addr, Instant>,
    burst_cancel: Option<CancellationToken>,
    burst_targets: HashSet<Ipv4Addr>,
    burst_gen: u64,
}

impl HelperState {
    fn reap_finished_tasks(&mut self) {
        while self.tasks.try_join_next().is_some() {}
    }
}

impl EasyTierHelper {
    pub fn new(sink: EventSink) -> Self {
        Self::with_unreachable_threshold(sink, SIGNALING_UNREACHABLE_THRESHOLD)
    }

    /// Creates a helper with a custom signaling-unreachable diagnostic threshold (useful for tests).
    pub fn with_unreachable_threshold(sink: EventSink, unreachable_threshold: Duration) -> Self {
        Self {
            sink,
            inner: Arc::new(Mutex::new(HelperState {
                instance: None,
                cancel: None,
                tasks: JoinSet::new(),
                base_port: DEFAULT_BASE_PORT,
                hostname: "sidelantern-desktop".to_string(),
                hosting_enabled: true,
                requires_signaling: false,
                was_connected: false,
                is_running: false,
                disconnected_since: None,
                last_connect_error: None,
                unreachable_threshold,
                last_state_json: String::new(),
                last_peers_json: String::new(),
                peer_discovery: HashMap::new(),
                peer_port_last_probe: HashMap::new(),
                warmup_last_probe: HashMap::new(),
                burst_cancel: None,
                burst_targets: HashSet::new(),
                burst_gen: 0,
            })),
            inbound: Arc::new(InboundProxy::new()),
            outbound: Arc::new(OutboundProxy::new()),
            port_probe_sem: Arc::new(Semaphore::new(MAX_CONCURRENT_PORT_PROBES)),
            warmup_sem: Arc::new(Semaphore::new(MAX_CONCURRENT_WARMUP_PROBES)),
            wait_direct_sem: Arc::new(Semaphore::new(MAX_CONCURRENT_WAIT_DIRECT)),
        }
    }

    /// Returns the active EasyTier instance (primarily for integration tests).
    pub async fn instance(&self) -> Option<Arc<NativeCoreInstance>> {
        self.inner.lock().await.instance.clone()
    }

    /// Returns whether the outbound proxy currently has active loopback forwarders bound.
    pub async fn has_active_target(&self) -> bool {
        self.outbound.is_active().await
    }

    fn emit(&self, event: Event) {
        (self.sink)(event);
    }

    fn emit_error(&self, message: impl Into<String>, request_id: Option<String>) {
        self.emit(Event::error(message, request_id));
    }

    /// Dispatches one parsed NDJSON command. Returns `true` if the process should exit (`stop`).
    pub async fn handle_command(&self, cmd: Command) -> bool {
        match cmd.command_type() {
            "start" => {
                self.start(cmd).await;
                false
            }
            "stop" => {
                self.stop().await;
                true
            }
            "set_hosting" => {
                self.set_hosting(cmd).await;
                false
            }
            "refresh_peers" => {
                self.refresh_peers(true).await;
                false
            }
            "probe_host" => {
                self.probe_host(cmd).await;
                false
            }
            "warmup_peers" | "warmup" => {
                self.warmup_peers(cmd).await;
                false
            }
            "wait_for_direct" | "wait_direct" => {
                self.wait_for_direct(cmd).await;
                false
            }
            "select_target" => {
                self.select_target(cmd).await;
                false
            }
            "set_target_rtsp_key" => {
                self.set_target_rtsp_key(cmd).await;
                false
            }
            "clear_target" => {
                self.clear_target().await;
                false
            }
            "state" | "status" => {
                self.refresh_state_and_peers(true, false).await;
                false
            }
            other => {
                self.emit_error(
                    format!("unknown command \"{other}\""),
                    opt_non_empty(&cmd.request_id),
                );
                false
            }
        }
    }

    pub async fn start(&self, cmd: Command) {
        self.stop_internal(false).await;

        let req_id = opt_non_empty(&cmd.request_id);
        let network_name = cmd.network_name.trim().to_string();
        if network_name.is_empty() {
            self.emit_error("networkName is required", req_id);
            return;
        }
        let network_secret = cmd.network_secret.trim().to_string();
        if network_secret.is_empty() {
            self.emit_error("networkSecret is required", req_id);
            return;
        }

        let base_port = if cmd.base_port == 0 {
            DEFAULT_BASE_PORT
        } else {
            cmd.base_port
        };
        if let Err(err) = allowed_ports(base_port) {
            self.emit_error(err.to_string(), req_id);
            return;
        }

        let hosting_enabled = cmd.hosting_enabled.unwrap_or(true);
        let hostname = sanitize_hostname(&cmd.hostname);

        let config = match build_easytier_config(
            &network_name,
            &network_secret,
            &hostname,
            cmd.peers.as_deref(),
            cmd.listeners.as_deref(),
            cmd.ipv4.as_deref(),
            &cmd.state_dir,
        ) {
            Ok(cfg) => cfg,
            Err(err) => {
                self.emit_error(format!("invalid easytier config: {err:#}"), req_id);
                return;
            }
        };

        let requires_signaling = !config.get_peers().is_empty();

        let starting_event = Event {
            kind: "state".to_string(),
            phase: Some("starting".to_string()),
            hostname: Some(hostname.clone()),
            connection_mode: Some("idle".to_string()),
            hosting_enabled: Some(hosting_enabled),
            signaling_connected: Some(false),
            base_port: Some(base_port),
            ..Default::default()
        };
        let starting_json = serde_json::to_string(&starting_event).unwrap_or_default();
        self.emit(starting_event);

        let instance = match create_native_instance(config) {
            Ok(inst) => inst,
            Err(err) => {
                let msg = format!("create easytier instance: {err:#}");
                self.emit_error(msg.clone(), req_id);
                self.emit(Event {
                    kind: "state".to_string(),
                    phase: Some("error".to_string()),
                    hostname: Some(hostname),
                    hosting_enabled: Some(hosting_enabled),
                    signaling_connected: Some(false),
                    base_port: Some(base_port),
                    message: Some(msg),
                    ..Default::default()
                });
                return;
            }
        };

        if let Err(err) = instance.start().await {
            let msg = format!("start easytier instance: {err:#}");
            self.emit_error(msg.clone(), req_id);
            self.emit(Event {
                kind: "state".to_string(),
                phase: Some("error".to_string()),
                hostname: Some(hostname),
                hosting_enabled: Some(hosting_enabled),
                signaling_connected: Some(false),
                base_port: Some(base_port),
                message: Some(msg),
                ..Default::default()
            });
            return;
        }

        let cancel = CancellationToken::new();
        {
            let mut guard = self.inner.lock().await;
            guard.instance = Some(instance.clone());
            guard.cancel = Some(cancel.clone());
            guard.base_port = base_port;
            guard.hostname = hostname;
            guard.hosting_enabled = hosting_enabled;
            guard.requires_signaling = requires_signaling;
            guard.was_connected = false;
            guard.is_running = false;
            guard.disconnected_since = if requires_signaling {
                Some(Instant::now())
            } else {
                None
            };
            guard.last_connect_error = None;
            guard.last_state_json = starting_json;
            guard.last_peers_json.clear();
            guard.peer_discovery.clear();
            guard.peer_port_last_probe.clear();
            guard.warmup_last_probe.clear();
            guard.burst_cancel = None;
            guard.burst_targets.clear();
            guard.burst_gen = 0;

            let poll_helper = self.clone_handle();
            let poll_cancel = cancel.child_token();
            guard.reap_finished_tasks();
            guard.tasks.spawn(async move {
                poll_helper.poll_loop(poll_cancel).await;
            });

            if let Some(mut event_rx) = subscribe_native_instance_event(&instance) {
                let ev_helper = self.clone_handle();
                let ev_inst = instance.clone();
                let ev_cancel = cancel.child_token();
                guard.tasks.spawn(async move {
                    loop {
                        tokio::select! {
                            biased;
                            _ = ev_cancel.cancelled() => break,
                            res = event_rx.recv() => match res {
                                Ok(GlobalCtxEvent::ConnectError(dst, _ip_ver, err_msg)) => {
                                    let detail = format_connect_error(&dst, &err_msg);
                                    eprintln!("[easytier] connect error: {detail}");
                                    let mut g = ev_helper.inner.lock().await;
                                    if g.instance.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, &ev_inst))
                                        && !g.is_running
                                    {
                                        g.last_connect_error = Some(detail);
                                    }
                                }
                                Ok(GlobalCtxEvent::PeerConnAdded(_))
                                | Ok(GlobalCtxEvent::PeerConnRemoved(_)) => {
                                    ev_helper.refresh_state_and_peers(false, false).await;
                                }
                                Ok(_) => {}
                                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                            }
                        }
                    }
                });
            }
        }

        self.refresh_state_and_peers(false, false).await;
    }

    pub async fn stop(&self) {
        self.stop_internal(true).await;
    }

    async fn stop_internal(&self, emit_stopped: bool) {
        let (instance, cancel, mut tasks, burst_cancel, hosting_enabled, hostname, base_port) = {
            let mut guard = self.inner.lock().await;
            let tasks = std::mem::replace(&mut guard.tasks, JoinSet::new());
            guard.requires_signaling = false;
            guard.was_connected = false;
            guard.is_running = false;
            guard.disconnected_since = None;
            guard.last_connect_error = None;
            guard.last_state_json.clear();
            guard.last_peers_json.clear();
            guard.peer_discovery.clear();
            guard.peer_port_last_probe.clear();
            guard.warmup_last_probe.clear();
            guard.burst_targets.clear();
            (
                guard.instance.take(),
                guard.cancel.take(),
                tasks,
                guard.burst_cancel.take(),
                guard.hosting_enabled,
                guard.hostname.clone(),
                guard.base_port,
            )
        };

        if let Some(bc) = burst_cancel {
            bc.cancel();
        }
        if let Some(c) = cancel {
            c.cancel();
        }

        let had_target = self.outbound.is_active().await;
        self.outbound.clear().await;
        if had_target && emit_stopped {
            self.emit(Event {
                kind: "target_cleared".to_string(),
                ..Default::default()
            });
        }
        self.inbound.stop().await;

        while tasks.join_next().await.is_some() {}

        if let Some(inst) = instance {
            inst.stop().await;
        }

        if emit_stopped {
            self.emit(Event {
                kind: "state".to_string(),
                phase: Some("stopped".to_string()),
                hostname: Some(hostname),
                hosting_enabled: Some(hosting_enabled),
                signaling_connected: Some(false),
                base_port: Some(base_port),
                ..Default::default()
            });
        }
    }

    pub async fn set_hosting(&self, cmd: Command) {
        let req_id = opt_non_empty(&cmd.request_id);
        let Some(enabled) = cmd.enabled.or(cmd.hosting_enabled) else {
            self.emit_error("set_hosting requires enabled boolean", req_id);
            return;
        };
        if cmd.base_port != 0
            && let Err(err) = allowed_ports(cmd.base_port)
        {
            self.emit_error(err.to_string(), req_id);
            return;
        }

        let (has_instance, hostname, base_port) = {
            let mut guard = self.inner.lock().await;
            guard.hosting_enabled = enabled;
            if cmd.base_port != 0 {
                guard.base_port = cmd.base_port;
            }
            (
                guard.instance.is_some(),
                guard.hostname.clone(),
                guard.base_port,
            )
        };

        if !enabled {
            self.inbound.stop().await;
        }

        if has_instance {
            self.refresh_state_and_peers(true, false).await;
        } else {
            self.emit(Event {
                kind: "state".to_string(),
                phase: Some("stopped".to_string()),
                hostname: Some(hostname),
                hosting_enabled: Some(enabled),
                base_port: Some(base_port),
                ..Default::default()
            });
        }
    }

    pub async fn refresh_peers(&self, force_emit: bool) {
        let inst = self.inner.lock().await.instance.clone();
        if inst.is_none() {
            if force_emit {
                self.emit(Event {
                    kind: "peers".to_string(),
                    peers: Some(Vec::new()),
                    ..Default::default()
                });
            }
            return;
        }
        self.refresh_state_and_peers(false, force_emit).await;
    }

    pub async fn probe_host(&self, cmd: Command) {
        let request_id = cmd.request_id.trim().to_string();
        let base_port = if cmd.base_port == 0 {
            DEFAULT_BASE_PORT
        } else {
            cmd.base_port
        };

        let Ok(target_ip) = cmd.target_ip.trim().parse::<Ipv4Addr>() else {
            self.emit(Event {
                kind: "probe_result".to_string(),
                request_id: opt_non_empty(&request_id),
                ok: Some(false),
                target_ip: Some(cmd.target_ip.trim().to_string()),
                base_port: Some(base_port),
                error: Some(format!("invalid target IP address {:?}", cmd.target_ip)),
                ..Default::default()
            });
            return;
        };

        let (instance, cancel) = {
            let guard = self.inner.lock().await;
            (guard.instance.clone(), guard.cancel.clone())
        };
        let (Some(instance), Some(cancel)) = (instance, cancel) else {
            self.emit(Event {
                kind: "probe_result".to_string(),
                request_id: opt_non_empty(&request_id),
                ok: Some(false),
                target_ip: Some(target_ip.to_string()),
                base_port: Some(base_port),
                error: Some("easytier service is not running".to_string()),
                ..Default::default()
            });
            return;
        };

        let timeout = if cmd.timeout_ms > 0 {
            Duration::from_millis(cmd.timeout_ms as u64)
        } else {
            Duration::ZERO
        };

        let helper = self.clone_handle();
        let mut guard = self.inner.lock().await;
        if guard.instance.as_ref().is_none_or(|cur| !Arc::ptr_eq(cur, &instance)) {
            return;
        }
        guard.reap_finished_tasks();
        guard.tasks.spawn(async move {
            let res = tokio::select! {
                biased;
                _ = cancel.cancelled() => Err(anyhow!("easytier service stopped")),
                r = probe_host_tcp(&instance, target_ip, base_port, timeout) => r,
            };
            match res {
                Ok(()) => helper.emit(Event {
                    kind: "probe_result".to_string(),
                    request_id: opt_non_empty(&request_id),
                    ok: Some(true),
                    target_ip: Some(target_ip.to_string()),
                    base_port: Some(base_port),
                    ..Default::default()
                }),
                Err(err) => helper.emit(Event {
                    kind: "probe_result".to_string(),
                    request_id: opt_non_empty(&request_id),
                    ok: Some(false),
                    target_ip: Some(target_ip.to_string()),
                    base_port: Some(base_port),
                    error: Some(err.to_string()),
                    ..Default::default()
                }),
            }
        });
    }

    pub async fn warmup_peers(&self, cmd: Command) {
        let mut raw_ips = cmd.target_ips;
        if raw_ips.is_empty() && !cmd.target_ip.trim().is_empty() {
            raw_ips.push(cmd.target_ip);
        }
        let addrs = parse_unique_ipv4s(&raw_ips);
        if addrs.is_empty() {
            return;
        }

        let now = Instant::now();
        let (instance, cancel, to_probe) = {
            let mut guard = self.inner.lock().await;
            let (Some(inst), Some(cancel)) = (guard.instance.clone(), guard.cancel.clone()) else {
                return;
            };
            let mut to_probe = Vec::new();
            for ip in &addrs {
                let due = guard
                    .warmup_last_probe
                    .get(ip)
                    .is_none_or(|last| now.saturating_duration_since(*last) >= WARMUP_COOLDOWN);
                if due {
                    guard.warmup_last_probe.insert(*ip, now);
                    to_probe.push(*ip);
                }
            }
            (inst, cancel, to_probe)
        };

        if !to_probe.is_empty() {
            let helper = self.clone_handle();
            let sem = self.warmup_sem.clone();
            let mut guard = self.inner.lock().await;
            if guard.instance.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, &instance)) {
                guard.reap_finished_tasks();
                for ip in to_probe {
                    let inst = instance.clone();
                    let helper = helper.clone();
                    let sem = sem.clone();
                    let task_cancel = cancel.child_token();
                    guard.tasks.spawn(async move {
                        let permit = tokio::select! {
                            biased;
                            _ = task_cancel.cancelled() => return,
                            p = sem.acquire_owned() => p,
                        };
                        let Ok(_permit) = permit else {
                            return;
                        };
                        // Lightweight non-disruptive overlay touch to nudge route/hole-punch traffic
                        // and refresh cached discovery port / uniqueId if available.
                        let res = tokio::select! {
                            biased;
                            _ = task_cancel.cancelled() => return,
                            r = query_peer_discovery(&inst, ip, Duration::from_millis(800)) => r,
                        };
                        if let Ok(info) = res {
                            let mut g = helper.inner.lock().await;
                            if g.instance.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, &inst)) {
                                update_peer_discovery_cache(&mut g.peer_discovery, ip, info);
                            }
                        }
                        if !task_cancel.is_cancelled() {
                            helper.refresh_state_and_peers(false, false).await;
                        }
                    });
                }
            }
        }

        self.trigger_fast_status_burst(&addrs).await;
    }

    async fn trigger_fast_status_burst(&self, targets: &[Ipv4Addr]) {
        let (burst_cancel, gen_id) = {
            let mut guard = self.inner.lock().await;
            let Some(root_cancel) = guard.cancel.clone() else {
                return;
            };
            for ip in targets {
                guard.burst_targets.insert(*ip);
            }
            if let Some(prev) = guard.burst_cancel.take() {
                prev.cancel();
            }
            let bc = root_cancel.child_token();
            guard.burst_gen = guard.burst_gen.wrapping_add(1);
            let gen_id = guard.burst_gen;
            guard.burst_cancel = Some(bc.clone());
            (bc, gen_id)
        };

        let helper = self.clone_handle();
        let mut guard = self.inner.lock().await;
        guard.reap_finished_tasks();
        guard.tasks.spawn(async move {
            let deadline = Instant::now() + FAST_BURST_DURATION;
            let mut ticker = tokio::time::interval(FAST_BURST_INTERVAL);
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                tokio::select! {
                    biased;
                    _ = burst_cancel.cancelled() => break,
                    _ = ticker.tick() => {
                        if Instant::now() >= deadline {
                            break;
                        }
                        let peers = helper.refresh_state_and_peers(false, false).await;
                        if helper.all_burst_targets_direct(&peers).await {
                            break;
                        }
                    }
                }
            }
            let mut g = helper.inner.lock().await;
            if g.burst_gen == gen_id {
                g.burst_cancel = None;
                g.burst_targets.clear();
            }
        });
    }

    async fn all_burst_targets_direct(&self, peers: &[PeerInfo]) -> bool {
        let targets: Vec<Ipv4Addr> = {
            let guard = self.inner.lock().await;
            if guard.burst_targets.is_empty() {
                return false;
            }
            guard.burst_targets.iter().copied().collect()
        };
        targets.iter().all(|ip| {
            let ip_str = ip.to_string();
            peers
                .iter()
                .any(|p| p.ip == ip_str && p.connection_mode == "direct")
        })
    }

    pub async fn wait_for_direct(&self, cmd: Command) {
        let request_id = cmd.request_id.trim().to_string();
        let raw_ip = cmd.target_ip.trim().to_string();
        let Ok(target_ip) = raw_ip.parse::<Ipv4Addr>() else {
            self.emit(Event {
                kind: "wait_direct_result".to_string(),
                request_id: opt_non_empty(&request_id),
                target_ip: Some(raw_ip),
                connection_mode: Some("idle".to_string()),
                ..Default::default()
            });
            return;
        };

        let timeout_ms = (cmd.timeout_ms.max(0) as u64).min(MAX_WAIT_DIRECT_TIMEOUT_MS);
        let (instance, cancel) = {
            let guard = self.inner.lock().await;
            (guard.instance.clone(), guard.cancel.clone())
        };
        let (Some(instance), Some(cancel)) = (instance, cancel) else {
            self.emit(Event {
                kind: "wait_direct_result".to_string(),
                request_id: opt_non_empty(&request_id),
                target_ip: Some(target_ip.to_string()),
                connection_mode: Some("idle".to_string()),
                ..Default::default()
            });
            return;
        };

        let helper = self.clone_handle();
        let sem = self.wait_direct_sem.clone();
        let mut guard = self.inner.lock().await;
        if guard.instance.as_ref().is_none_or(|cur| !Arc::ptr_eq(cur, &instance)) {
            return;
        }
        guard.reap_finished_tasks();
        guard.tasks.spawn(async move {
            let deadline = Instant::now() + Duration::from_millis(timeout_ms);
            let target_str = target_ip.to_string();

            let emit_for_peers = |peers: &[PeerInfo]| {
                let details = peer_details_by_ip(peers, &target_str);
                helper.emit(Event {
                    kind: "wait_direct_result".to_string(),
                    request_id: opt_non_empty(&request_id),
                    target_ip: Some(target_str.clone()),
                    connection_mode: Some(details.mode),
                    relay: opt_non_empty(&details.relay),
                    direct_ip_family: opt_non_empty(&details.direct_ip_family),
                    rtt_ms: details.rtt_ms,
                    ..Default::default()
                });
            };

            let _permit = if timeout_ms > 0 {
                let remaining = deadline.saturating_duration_since(Instant::now());
                let acquired = tokio::select! {
                    biased;
                    _ = cancel.cancelled() => {
                        emit_for_peers(&[]);
                        return;
                    }
                    res = tokio::time::timeout(remaining, sem.acquire_owned()) => res,
                };
                match acquired {
                    Ok(Ok(p)) => Some(p),
                    _ => {
                        let peers = helper.refresh_state_and_peers(false, false).await;
                        emit_for_peers(&peers);
                        return;
                    }
                }
            } else {
                None
            };

            let mut peers = helper.refresh_state_and_peers(false, false).await;
            if peer_details_by_ip(&peers, &target_str).mode == "direct" || timeout_ms == 0 {
                emit_for_peers(&peers);
                return;
            }

            let mut ticker = tokio::time::interval(WAIT_DIRECT_POLL_INTERVAL);
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    peers = helper.refresh_state_and_peers(false, false).await;
                    emit_for_peers(&peers);
                    return;
                }
                tokio::select! {
                    biased;
                    _ = cancel.cancelled() => {
                        emit_for_peers(&peers);
                        return;
                    }
                    _ = tokio::time::sleep(remaining) => {
                        peers = helper.refresh_state_and_peers(false, false).await;
                        emit_for_peers(&peers);
                        return;
                    }
                    _ = ticker.tick() => {
                        peers = helper.refresh_state_and_peers(false, false).await;
                        if peer_details_by_ip(&peers, &target_str).mode == "direct" {
                            emit_for_peers(&peers);
                            return;
                        }
                    }
                }
            }
        });
    }

    pub async fn select_target(&self, cmd: Command) {
        let req_id = opt_non_empty(&cmd.request_id);
        let instance = self.inner.lock().await.instance.clone();
        let Some(instance) = instance else {
            self.emit_error("easytier service is not running", req_id);
            return;
        };

        let Ok(target_ip) = cmd.target_ip.trim().parse::<Ipv4Addr>() else {
            self.emit_error(
                format!("invalid target IP address {:?}", cmd.target_ip),
                req_id,
            );
            return;
        };
        let base_port = if cmd.base_port == 0 {
            DEFAULT_BASE_PORT
        } else {
            cmd.base_port
        };

        // Validate riKeyHex before binding local ports so an invalid key never leaves
        // 6 ephemeral loopback ports bound without emitting target_selected.
        let parsed_rtsp_key = if !cmd.ri_key_hex.trim().is_empty() {
            match parse_rtsp_key_hex(&cmd.ri_key_hex) {
                Ok(key) => key,
                Err(err) => {
                    self.emit_error(err.to_string(), req_id);
                    return;
                }
            }
        } else {
            None
        };

        let local_ports = match self
            .outbound
            .select_target(instance, target_ip, base_port)
            .await
        {
            Ok(ports) => ports,
            Err(err) => {
                self.emit_error(err.to_string(), req_id);
                return;
            }
        };

        if let Some(key) = parsed_rtsp_key {
            self.outbound.set_rtsp_key(Some(key));
        }

        self.emit(Event {
            kind: "target_selected".to_string(),
            request_id: req_id,
            target_ip: Some(target_ip.to_string()),
            base_port: Some(base_port),
            local_ports: Some(local_ports),
            ..Default::default()
        });
    }

    pub async fn set_target_rtsp_key(&self, cmd: Command) {
        let req_id = opt_non_empty(&cmd.request_id);
        if self.inner.lock().await.instance.is_none() {
            self.emit_error("easytier service is not running", req_id);
            return;
        }
        if let Err(err) = self.outbound.set_rtsp_key_hex(&cmd.ri_key_hex) {
            self.emit_error(err.to_string(), req_id);
            return;
        }
        self.emit(Event {
            kind: "target_key_ready".to_string(),
            request_id: req_id,
            ok: Some(true),
            ..Default::default()
        });
    }

    pub async fn clear_target(&self) {
        self.outbound.clear().await;
        self.emit(Event {
            kind: "target_cleared".to_string(),
            ..Default::default()
        });
    }

    async fn poll_loop(&self, cancel: CancellationToken) {
        loop {
            let sleep_dur = {
                let guard = self.inner.lock().await;
                if guard.instance.is_none() {
                    break;
                }
                if guard.is_running {
                    POLL_INTERVAL_RUNNING
                } else if guard.disconnected_since.is_some_and(|since| {
                    Instant::now().saturating_duration_since(since) >= guard.unreachable_threshold
                }) {
                    POLL_INTERVAL_UNREACHABLE
                } else {
                    POLL_INTERVAL_STARTING
                }
            };
            tokio::select! {
                biased;
                _ = cancel.cancelled() => break,
                _ = tokio::time::sleep(sleep_dur) => {
                    self.refresh_state_and_peers(false, false).await;
                }
            }
        }
    }

    async fn refresh_state_and_peers(
        &self,
        force_emit_state: bool,
        force_emit_peers: bool,
    ) -> Vec<PeerInfo> {
        let (instance, peers, has_ip) = self
            .refresh_state_and_peers_core(force_emit_state, force_emit_peers)
            .await;
        if has_ip
            && let Some(inst) = instance
        {
            self.schedule_peer_port_discovery(&inst, &peers, force_emit_peers)
                .await;
        }
        peers
    }

    async fn refresh_state_and_peers_core(
        &self,
        force_emit_state: bool,
        force_emit_peers: bool,
    ) -> (Option<Arc<NativeCoreInstance>>, Vec<PeerInfo>, bool) {
        let (instance, base_port, fallback_hostname, hosting_enabled) = {
            let guard = self.inner.lock().await;
            (
                guard.instance.clone(),
                guard.base_port,
                guard.hostname.clone(),
                guard.hosting_enabled,
            )
        };

        let Some(instance) = instance else {
            if force_emit_state {
                self.emit(Event {
                    kind: "state".to_string(),
                    phase: Some("stopped".to_string()),
                    hostname: Some(fallback_hostname),
                    hosting_enabled: Some(hosting_enabled),
                    signaling_connected: Some(false),
                    base_port: Some(base_port),
                    ..Default::default()
                });
            }
            return (None, Vec::new(), false);
        };

        let node = instance.node_snapshot().await;
        let routes = instance.route_snapshots().await;
        let peer_snaps = instance.peer_snapshots().await;

        let has_active_conn = has_active_connection(&node, &peer_snaps);
        let mut peers = extract_peers(&node, &routes, &peer_snaps);

        // Apply cached discovered basePorts and update signaling connectivity tracking.
        let (
            requires_signaling,
            was_connected,
            disconnected_since,
            last_connect_error,
            unreachable_threshold,
        ) = {
            let mut guard = self.inner.lock().await;
            if guard
                .instance
                .as_ref()
                .is_none_or(|cur| !Arc::ptr_eq(cur, &instance))
            {
                return (None, Vec::new(), false);
            }
            for peer in &mut peers {
                if let Ok(ip) = peer.ip.parse::<Ipv4Addr>()
                    && let Some(info) = guard.peer_discovery.get(&ip)
                {
                    peer.base_port = info.base_port;
                    peer.unique_id = info.unique_id.clone();
                }
            }
            if has_active_conn {
                if node.ipv4_addr.is_some() {
                    guard.was_connected = true;
                }
                guard.disconnected_since = None;
                guard.last_connect_error = None;
            } else if guard.requires_signaling && guard.disconnected_since.is_none() {
                guard.disconnected_since = Some(Instant::now());
            }
            (
                guard.requires_signaling,
                guard.was_connected,
                guard.disconnected_since,
                guard.last_connect_error.clone(),
                guard.unreachable_threshold,
            )
        };

        // Bind or close inbound Host forwarders once virtual IPv4 is available.
        let mut inbound_err: Option<String> = None;
        if let Some(ipv4_inet) = node.ipv4_addr {
            if hosting_enabled {
                if let Err(err) = self
                    .inbound
                    .start(instance.clone(), base_port, ipv4_inet.address())
                    .await
                {
                    inbound_err = Some(err.to_string());
                }
            } else {
                self.inbound.stop().await;
            }
        } else {
            self.inbound.stop().await;
        }

        let unreachable_msg = if requires_signaling
            && !has_active_conn
            && disconnected_since.is_some_and(|since| {
                Instant::now().saturating_duration_since(since) >= unreachable_threshold
            }) {
            Some(
                last_connect_error
                    .as_deref()
                    .map(|detail| format!("{DEFAULT_UNREACHABLE_MESSAGE} ({detail})"))
                    .unwrap_or_else(|| DEFAULT_UNREACHABLE_MESSAGE.to_string()),
            )
        } else {
            None
        };

        let state_event = build_state_event(StateEventInputs {
            node: &node,
            peers: &peers,
            fallback_hostname: &fallback_hostname,
            hosting_enabled,
            base_port,
            requires_signaling,
            has_active_conn,
            was_connected,
            unreachable_msg: unreachable_msg.as_deref(),
            inbound_err: inbound_err.as_deref(),
        });

        let state_json = serde_json::to_string(&state_event).unwrap_or_default();
        let peers_json = serde_json::to_string(&peers).unwrap_or_default();

        let (emit_state, emit_peers) = {
            let mut guard = self.inner.lock().await;
            guard.reap_finished_tasks();
            if guard
                .instance
                .as_ref()
                .is_none_or(|cur| !Arc::ptr_eq(cur, &instance))
            {
                return (None, Vec::new(), false);
            }
            guard.is_running = state_event.phase.as_deref() == Some("running");
            let state_changed = state_json != guard.last_state_json;
            if state_changed {
                guard.last_state_json = state_json;
            }
            let peers_changed = peers_json != guard.last_peers_json;
            let emit_peers = node.ipv4_addr.is_some() && (force_emit_peers || peers_changed);
            if emit_peers {
                guard.last_peers_json = peers_json;
            }
            (force_emit_state || state_changed, emit_peers)
        };

        if let Some(err_msg) = inbound_err {
            self.emit_error(err_msg, None);
        }
        if emit_state {
            self.emit(state_event);
        }
        if emit_peers {
            self.emit(Event {
                kind: "peers".to_string(),
                peers: Some(peers.clone()),
                ..Default::default()
            });
        }

        (Some(instance), peers, node.ipv4_addr.is_some())
    }

    async fn schedule_peer_port_discovery(
        &self,
        instance: &Arc<NativeCoreInstance>,
        peers: &[PeerInfo],
        force: bool,
    ) {
        let now = Instant::now();
        let (targets, cancel) = {
            let mut guard = self.inner.lock().await;
            if guard
                .instance
                .as_ref()
                .is_none_or(|cur| !Arc::ptr_eq(cur, instance))
            {
                return;
            }
            let Some(cancel) = guard.cancel.clone() else {
                return;
            };
            let mut targets = Vec::new();
            for peer in peers {
                if !peer.online || !peer.side_lantern_host {
                    continue;
                }
                let Ok(ip) = peer.ip.parse::<Ipv4Addr>() else {
                    continue;
                };
                if !force
                    && let Some(&last) = guard.peer_port_last_probe.get(&ip)
                    && now.saturating_duration_since(last) < PEER_PORT_COOLDOWN
                {
                    continue;
                }
                guard.peer_port_last_probe.insert(ip, now);
                targets.push(ip);
            }
            (targets, cancel)
        };

        if targets.is_empty() {
            return;
        }

        let helper = self.clone_handle();
        let sem = self.port_probe_sem.clone();
        let mut guard = self.inner.lock().await;
        if guard
            .instance
            .as_ref()
            .is_none_or(|cur| !Arc::ptr_eq(cur, instance))
        {
            return;
        }

        guard.reap_finished_tasks();
        for ip in targets {
            let inst = instance.clone();
            let helper = helper.clone();
            let sem = sem.clone();
            let task_cancel = cancel.child_token();
            guard.tasks.spawn(async move {
                let permit = tokio::select! {
                    biased;
                    _ = task_cancel.cancelled() => return,
                    p = sem.acquire_owned() => p,
                };
                let Ok(_permit) = permit else {
                    return;
                };
                let res = tokio::select! {
                    biased;
                    _ = task_cancel.cancelled() => return,
                    r = query_peer_discovery(&inst, ip, PEER_PORT_TIMEOUT) => r,
                };
                if task_cancel.is_cancelled() {
                    return;
                }
                let changed = {
                    let mut g = helper.inner.lock().await;
                    if g.instance.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, &inst)) {
                        apply_peer_discovery_outcome(&mut g.peer_discovery, ip, &res)
                    } else {
                        false
                    }
                };
                if changed {
                    let _ = helper.refresh_state_and_peers_core(false, false).await;
                }
            });
        }
    }

    fn clone_handle(&self) -> Self {
        Self {
            sink: self.sink.clone(),
            inner: self.inner.clone(),
            inbound: self.inbound.clone(),
            outbound: self.outbound.clone(),
            port_probe_sem: self.port_probe_sem.clone(),
            warmup_sem: self.warmup_sem.clone(),
            wait_direct_sem: self.wait_direct_sem.clone(),
        }
    }
}

fn merge_peer_discovery(
    prev: Option<&PeerDiscoveryResult>,
    mut incoming: PeerDiscoveryResult,
) -> PeerDiscoveryResult {
    if let Some(prev) = prev
        && incoming.base_port == prev.base_port
        && incoming.unique_id.is_none()
        && prev.unique_id.is_some()
    {
        incoming.unique_id = prev.unique_id.clone();
    }
    incoming
}

/// Updates `cache[ip]` with `incoming`, preserving a cached `unique_id` when `base_port`
/// is unchanged and `incoming.unique_id` is transiently `None`. Returns `true` if changed.
fn update_peer_discovery_cache(
    cache: &mut HashMap<Ipv4Addr, PeerDiscoveryResult>,
    ip: Ipv4Addr,
    incoming: PeerDiscoveryResult,
) -> bool {
    let merged = merge_peer_discovery(cache.get(&ip), incoming);
    if cache.get(&ip) == Some(&merged) {
        return false;
    }
    cache.insert(ip, merged);
    true
}

/// Applies a discovery probe outcome to `cache`. Returns `true` if `cache` changed.
fn apply_peer_discovery_outcome(
    cache: &mut HashMap<Ipv4Addr, PeerDiscoveryResult>,
    ip: Ipv4Addr,
    outcome: &std::result::Result<PeerDiscoveryResult, DiscoveryError>,
) -> bool {
    match outcome {
        Ok(info) => update_peer_discovery_cache(cache, ip, info.clone()),
        Err(err) if err.is_active_refusal() => cache.remove(&ip).is_some(),
        Err(_) => false,
    }
}

/// Builds a streaming-safe pure-userspace EasyTier `TomlConfig`.
pub fn build_easytier_config(
    network_name: &str,
    network_secret: &str,
    hostname: &str,
    peers: Option<&[String]>,
    listeners: Option<&[String]>,
    static_ipv4: Option<&str>,
    state_dir: &str,
) -> Result<TomlConfig> {
    let config = TomlConfig::default();

    // Persist or load stable instance UUID in stateDir when provided.
    if !state_dir.trim().is_empty() {
        let dir = Path::new(state_dir.trim());
        std::fs::create_dir_all(dir)
            .with_context(|| format!("create stateDir {}", dir.display()))?;
        let id = load_or_create_instance_id(dir)?;
        config.set_id(id);
    }

    config.set_hostname(Some(hostname.to_string()));
    config.set_network_identity(NetworkIdentity::new(
        network_name.to_string(),
        network_secret.to_string(),
    ));

    // Configure IPv4: optional static CIDR, otherwise EasyTier DHCP (default 10.126.126.0/24).
    if let Some(raw_ip) = static_ipv4.map(str::trim).filter(|s| !s.is_empty()) {
        let inet: Ipv4Inet = raw_ip
            .parse()
            .with_context(|| format!("invalid ipv4 CIDR {raw_ip:?}"))?;
        config.set_ipv4(Some(inet));
        config.set_dhcp(false);
    } else {
        config.set_ipv4(None);
        config.set_dhcp(true);
    }

    // Signaling/relay peers: BYO Node mode — at least one peer URL is required unless explicit
    // underlay listeners are configured (pure-listener hub / E2E host mode).
    let peer_urls: Vec<String> = peers
        .map(|list| {
            list.iter()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .map(ToString::to_string)
                .collect()
        })
        .unwrap_or_default();

    let explicit_listeners: Vec<String> = listeners
        .map(|list| {
            list.iter()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .map(ToString::to_string)
                .collect()
        })
        .unwrap_or_default();

    if peer_urls.is_empty() && explicit_listeners.is_empty() {
        anyhow::bail!(
            "at least one signaling peer URL is required (e.g., tcp://host:11010 or udp://host:11010)"
        );
    }

    let mut parsed_peers = Vec::with_capacity(peer_urls.len());
    for raw_url in peer_urls {
        let uri = Url::parse(&raw_url).with_context(|| format!("invalid peer URL {raw_url:?}"))?;
        if !ALLOWED_PEER_SCHEMES.contains(&uri.scheme()) {
            anyhow::bail!(
                "unsupported peer URL protocol {:?} in {raw_url:?} (only tcp:// and udp:// are supported)",
                uri.scheme()
            );
        }
        if uri.host_str().is_none() {
            anyhow::bail!("peer URL {raw_url:?} is missing a host");
        }
        if uri.port().is_none_or(|p| p == 0) {
            anyhow::bail!("peer URL {raw_url:?} is missing a valid port");
        }
        parsed_peers.push(PeerConfig {
            uri,
            peer_public_key: None,
        });
    }
    config.set_peers(parsed_peers);

    // Listeners: default to ephemeral UDP + TCP on 0.0.0.0:0 (IPv6 shadow added automatically).
    let listener_urls: Vec<String> = if listeners.is_some() {
        explicit_listeners
    } else {
        vec![
            "udp://0.0.0.0:0".to_string(),
            "tcp://0.0.0.0:0".to_string(),
        ]
    };
    let mut parsed_listeners = Vec::with_capacity(listener_urls.len());
    for raw_url in listener_urls {
        let uri =
            Url::parse(&raw_url).with_context(|| format!("invalid listener URL {raw_url:?}"))?;
        parsed_listeners.push(uri);
    }
    config.set_listeners(parsed_listeners);

    // Streaming-safe flags: no TUN, AES-GCM, IPv6 underlay hole punching, NO KCP/QUIC proxy or FEC.
    // Because no OS TUN / system route is created (`no_tun = true`), disable `bind_device` so
    // EasyTier lets the OS route outbound signaling/peer sockets normally (critical on Linux/Windows
    // for loopback & multi-NIC/proxy coexistence).
    let mut flags = config.get_flags();
    flags.no_tun = true;
    flags.bind_device = false;
    flags.enable_encryption = true;
    flags.encryption_algorithm = "aes-gcm".to_string();
    flags.enable_ipv6 = true;
    flags.enable_kcp_proxy = false;
    flags.disable_kcp_input = true;
    flags.disable_relay_kcp = true;
    flags.enable_quic_proxy = false;
    flags.disable_quic_input = true;
    flags.disable_relay_quic = true;
    flags.enable_udp_fec = false;
    flags.enable_udp_fec_kcp = false;
    flags.enable_udp_fec_quic = false;
    flags.data_compress_algo = CompressionAlgoPb::None as i32;
    flags.disable_p2p = false;
    flags.disable_udp_hole_punching = false;
    flags.disable_tcp_hole_punching = false;
    flags.disable_upnp = false;
    flags.multi_thread = true;
    flags.multi_thread_count = 2;
    config.set_flags(flags);

    Ok(config)
}

fn load_or_create_instance_id(state_dir: &Path) -> Result<Uuid> {
    let id_path: PathBuf = state_dir.join("instance_id");
    if let Ok(raw) = std::fs::read_to_string(&id_path)
        && let Ok(parsed) = Uuid::parse_str(raw.trim())
    {
        return Ok(parsed);
    }
    let fresh = Uuid::new_v4();
    std::fs::write(&id_path, fresh.to_string())
        .with_context(|| format!("write {}", id_path.display()))?;
    Ok(fresh)
}

/// Maps EasyTier route + peer snapshots into normalized `PeerInfo` entries.
pub fn extract_peers(
    node: &NodeSnapshot,
    routes: &[Route],
    peer_snaps: &[PeerSnapshot],
) -> Vec<PeerInfo> {
    let snap_by_id: HashMap<u32, &PeerSnapshot> =
        peer_snaps.iter().map(|p| (p.peer_id, p)).collect();
    let hostname_by_id: HashMap<u32, &str> = routes
        .iter()
        .map(|r| (r.peer_id, r.hostname.trim()))
        .collect();

    let mut peers = Vec::new();
    for route in routes {
        if route.peer_id == node.peer_id {
            continue;
        }
        if route
            .feature_flag
            .as_ref()
            .is_some_and(|f| f.is_public_server)
        {
            continue;
        }
        let Some(ipv4_pb) = route.ipv4_addr else {
            continue;
        };
        let inet: Ipv4Inet = ipv4_pb.into();
        let ip = inet.address();
        if ip.is_unspecified() {
            continue;
        }

        let (connection_mode, direct_ip_family, relay, rtt_ms) = if route.cost == 1 {
            let (fam, conn_rtt) = snap_by_id
                .get(&route.peer_id)
                .map(|snap| direct_conn_metrics(snap))
                .unwrap_or_default();
            let rtt = conn_rtt.or_else(|| positive_i32_to_u32(route.path_latency));
            ("direct".to_string(), fam, String::new(), rtt)
        } else if route.cost > 1 {
            let next_hop_name = hostname_by_id
                .get(&route.next_hop_peer_id)
                .copied()
                .filter(|s| !s.is_empty())
                .unwrap_or("public-relay");
            let rtt = route
                .path_latency_latency_first
                .and_then(positive_i32_to_u32)
                .or_else(|| positive_i32_to_u32(route.path_latency));
            (
                "relay".to_string(),
                String::new(),
                next_hop_name.to_string(),
                rtt,
            )
        } else {
            ("idle".to_string(), String::new(), String::new(), None)
        };

        let hostname = route.hostname.trim().to_string();
        peers.push(PeerInfo {
            id: route.peer_id.to_string(),
            side_lantern_host: is_sidelantern_hostname(&hostname),
            hostname,
            dns_name: String::new(),
            ip: ip.to_string(),
            os: String::new(),
            online: true,
            base_port: 0,
            unique_id: None,
            connection_mode,
            direct_ip_family,
            relay,
            rtt_ms,
        });
    }

    sort_peers(&mut peers);
    peers
}

fn direct_conn_metrics(snap: &PeerSnapshot) -> (String, Option<u32>) {
    let mut has_v4 = false;
    let mut has_v6 = false;
    let mut min_latency_us: Option<u64> = None;

    for conn in &snap.conns {
        if conn.is_closed {
            continue;
        }
        if let Some(tunnel) = conn.tunnel.as_ref() {
            let addr_str = tunnel
                .resolved_remote_addr
                .as_ref()
                .or(tunnel.remote_addr.as_ref())
                .map(|u| u.url.as_str())
                .unwrap_or("");
            match direct_addr_ip_family(addr_str) {
                "ipv6" => has_v6 = true,
                "ipv4" => has_v4 = true,
                _ => {}
            }
        }
        if let Some(stats) = conn.stats.as_ref()
            && stats.latency_us > 0
        {
            min_latency_us = Some(match min_latency_us {
                Some(cur) => cur.min(stats.latency_us),
                None => stats.latency_us,
            });
        }
    }

    let family = if has_v6 {
        "ipv6".to_string()
    } else if has_v4 {
        "ipv4".to_string()
    } else {
        String::new()
    };
    let rtt_ms = min_latency_us.map(|us| ((us + 500) / 1000).max(1) as u32);
    (family, rtt_ms)
}

fn positive_i32_to_u32(val: i32) -> Option<u32> {
    if val > 0 { Some(val as u32) } else { None }
}

/// Reports whether at least one remote signaling/peer tunnel connection is currently open.
/// Intentionally ignores OSPF routes alone so stale routes after `PeerConnRemoved` never
/// keep `phase="running"` alive when zero active tunnels exist.
pub fn has_active_connection(node: &NodeSnapshot, peer_snaps: &[PeerSnapshot]) -> bool {
    peer_snaps
        .iter()
        .filter(|snap| snap.peer_id != node.peer_id)
        .any(|snap| snap.conns.iter().any(|conn| !conn.is_closed))
}

fn format_connect_error(dst: &str, err_msg: &str) -> String {
    let dst = dst.trim();
    let msg = err_msg.trim();
    let combined = if dst.is_empty() {
        msg.to_string()
    } else if msg.is_empty() {
        dst.to_string()
    } else {
        format!("{dst}: {msg}")
    };
    const MAX_LEN: usize = 200;
    if combined.chars().count() > MAX_LEN {
        let truncated: String = combined.chars().take(MAX_LEN).collect();
        format!("{truncated}...")
    } else {
        combined
    }
}

struct StateEventInputs<'a> {
    node: &'a NodeSnapshot,
    peers: &'a [PeerInfo],
    fallback_hostname: &'a str,
    hosting_enabled: bool,
    base_port: u16,
    requires_signaling: bool,
    has_active_conn: bool,
    was_connected: bool,
    unreachable_msg: Option<&'a str>,
    inbound_err: Option<&'a str>,
}

fn build_state_event(inputs: StateEventInputs<'_>) -> Event {
    let StateEventInputs {
        node,
        peers,
        fallback_hostname,
        hosting_enabled,
        base_port,
        requires_signaling,
        has_active_conn,
        was_connected,
        unreachable_msg,
        inbound_err,
    } = inputs;

    let hostname = if node.hostname.trim().is_empty() {
        fallback_hostname.to_string()
    } else {
        node.hostname.trim().to_string()
    };

    if let Some(err) = inbound_err {
        return Event {
            kind: "state".to_string(),
            phase: Some("error".to_string()),
            ip: node.ipv4_addr.map(|v| v.address().to_string()),
            cidr: node.ipv4_addr.map(|v| v.network().to_string()),
            hostname: Some(hostname),
            hosting_enabled: Some(hosting_enabled),
            signaling_connected: Some(has_active_conn),
            base_port: Some(base_port),
            message: Some(err.to_string()),
            ..Default::default()
        };
    }

    let ip = node.ipv4_addr.map(|v| v.address().to_string());
    let cidr = node.ipv4_addr.map(|v| v.network().to_string());

    let is_running = if requires_signaling {
        node.ipv4_addr.is_some() && has_active_conn
    } else {
        node.ipv4_addr.is_some()
    };

    let (phase, message) = if is_running {
        ("running".to_string(), None)
    } else if requires_signaling {
        let phase = if was_connected && !has_active_conn {
            "reconnecting".to_string()
        } else {
            "starting".to_string()
        };
        (phase, unreachable_msg.map(ToString::to_string))
    } else {
        ("starting".to_string(), None)
    };

    let (connection_mode, direct_ip_family, relay) = if phase == "running" {
        let mut has_direct = false;
        let mut has_v6 = false;
        let mut has_v4 = false;
        let mut first_relay: Option<String> = None;

        for p in peers {
            if p.connection_mode == "direct" {
                has_direct = true;
                if p.direct_ip_family == "ipv6" {
                    has_v6 = true;
                } else if p.direct_ip_family == "ipv4" {
                    has_v4 = true;
                }
            } else if p.connection_mode == "relay" && first_relay.is_none() {
                first_relay = Some(p.relay.clone());
            }
        }
        if has_direct {
            let fam = if has_v6 {
                Some("ipv6".to_string())
            } else if has_v4 {
                Some("ipv4".to_string())
            } else {
                None
            };
            (Some("direct".to_string()), fam, None)
        } else if let Some(r) = first_relay {
            (Some("relay".to_string()), None, opt_non_empty(&r))
        } else {
            (Some("idle".to_string()), None, None)
        }
    } else {
        (Some("idle".to_string()), None, None)
    };

    Event {
        kind: "state".to_string(),
        phase: Some(phase),
        ip,
        cidr,
        hostname: Some(hostname),
        connection_mode,
        direct_ip_family,
        relay,
        hosting_enabled: Some(hosting_enabled),
        signaling_connected: Some(has_active_conn),
        base_port: Some(base_port),
        message,
        ..Default::default()
    }
}

struct PeerDetails {
    mode: String,
    relay: String,
    direct_ip_family: String,
    rtt_ms: Option<u32>,
}

fn peer_details_by_ip(peers: &[PeerInfo], target_ip: &str) -> PeerDetails {
    if let Some(peer) = peers.iter().find(|p| p.ip == target_ip) {
        let mode = if peer.connection_mode.is_empty() {
            "idle".to_string()
        } else {
            peer.connection_mode.clone()
        };
        return PeerDetails {
            mode,
            relay: peer.relay.clone(),
            direct_ip_family: peer.direct_ip_family.clone(),
            rtt_ms: peer.rtt_ms,
        };
    }
    PeerDetails {
        mode: "idle".to_string(),
        relay: String::new(),
        direct_ip_family: String::new(),
        rtt_ms: None,
    }
}

fn parse_unique_ipv4s(raw: &[String]) -> Vec<Ipv4Addr> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for s in raw {
        if let Ok(ip) = s.trim().parse::<Ipv4Addr>()
            && !ip.is_unspecified()
            && seen.insert(ip)
        {
            out.push(ip);
        }
    }
    out
}

fn opt_non_empty(s: &str) -> Option<String> {
    let t = s.trim();
    if t.is_empty() {
        None
    } else {
        Some(t.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn build_config_enforces_streaming_safe_flags_and_persists_instance_id() {
        let dir = tempfile::tempdir().unwrap();
        let peer_list = vec!["tcp://node.example.com:11010".to_string()];
        let cfg1 = build_easytier_config(
            "sl-test-net",
            "sl-test-secret",
            "homepc-sl-server",
            Some(&peer_list),
            None,
            None,
            dir.path().to_str().unwrap(),
        )
        .unwrap();
        let flags = cfg1.get_flags();
        assert!(flags.no_tun);
        assert!(!flags.bind_device);
        assert!(flags.enable_encryption);
        assert_eq!(flags.encryption_algorithm, "aes-gcm");
        assert!(flags.enable_ipv6);
        assert!(!flags.enable_kcp_proxy);
        assert!(flags.disable_kcp_input);
        assert!(!flags.enable_quic_proxy);
        assert!(flags.disable_quic_input);
        assert!(!flags.enable_udp_fec);
        assert_eq!(flags.data_compress_algo, CompressionAlgoPb::None as i32);
        assert!(cfg1.get_dhcp());
        assert_eq!(cfg1.get_peers().len(), 1);
        assert_eq!(
            cfg1.get_peers()[0].uri.as_str(),
            "tcp://node.example.com:11010"
        );

        // Pure-listener hub mode: peers: Some(&[]) is allowed ONLY when explicit listeners are given.
        let hub_listeners = vec!["tcp://127.0.0.1:0".to_string()];
        let cfg2 = build_easytier_config(
            "sl-test-net",
            "sl-test-secret",
            "homepc-sl-server",
            Some(&[]),
            Some(&hub_listeners),
            Some("10.126.126.5/24"),
            dir.path().to_str().unwrap(),
        )
        .unwrap();
        assert_eq!(cfg1.get_id(), cfg2.get_id());
        assert!(!cfg2.get_dhcp());
        assert_eq!(
            cfg2.get_ipv4().unwrap().address(),
            Ipv4Addr::new(10, 126, 126, 5)
        );
        assert!(cfg2.get_peers().is_empty());
        assert_eq!(cfg2.get_listeners().unwrap().len(), 1);
    }

    #[test]
    fn build_config_rejects_empty_peers_without_explicit_listeners_and_supports_ipv6() {
        let dir = tempfile::tempdir().unwrap();
        let state_dir = dir.path().to_str().unwrap();

        for (peers, listeners) in [
            (None, None),
            (Some(&[][..]), None),
            (Some(&[][..]), Some(&[][..])),
            (None, Some(&[][..])),
        ] {
            let err = build_easytier_config(
                "sl-test-net",
                "sl-test-secret",
                "homepc-sl-server",
                peers,
                listeners,
                None,
                state_dir,
            )
            .unwrap_err();
            assert!(
                err.to_string()
                    .contains("at least one signaling peer URL is required"),
                "expected missing-peer error, got: {err:#}"
            );
        }

        // Bracketed IPv6 literal peer URLs (TCP & UDP) must parse and validate cleanly.
        let ipv6_peers = vec![
            "tcp://[240e:1234::1]:11010".to_string(),
            "udp://[240e:1234::1]:11010".to_string(),
        ];
        let cfg = build_easytier_config(
            "sl-test-net",
            "sl-test-secret",
            "homepc-sl-server",
            Some(&ipv6_peers),
            None,
            None,
            state_dir,
        )
        .unwrap();
        assert_eq!(cfg.get_peers().len(), 2);
        assert_eq!(
            cfg.get_peers()[0].uri.as_str(),
            "tcp://[240e:1234::1]:11010"
        );
        assert_eq!(
            cfg.get_peers()[1].uri.as_str(),
            "udp://[240e:1234::1]:11010"
        );
    }

    #[test]
    fn signaling_connectivity_gates_running_phase_and_surfaces_unreachable_state() {
        use easytier_proto::common::{PeerFeatureFlag, StunInfo};
        use easytier_proto::core_peer::peer::PeerConnInfo;

        let node_with_ip = NodeSnapshot {
            peer_id: 1,
            ipv4_addr: Some("10.126.126.1/24".parse().unwrap()),
            ipv6_addr: None,
            proxy_networks: Vec::new(),
            hostname: "self-sl-desktop".to_string(),
            stun_info: StunInfo::default(),
            instance_id: Uuid::new_v4(),
            listeners: Vec::new(),
            version: "2.7.1".to_string(),
            feature_flags: PeerFeatureFlag::default(),
            ip_list: Default::default(),
            public_ipv6_addr: None,
            ipv6_public_addr_prefix: None,
        };

        // Closed connections (even if stale routes exist elsewhere) do NOT count as active connectivity.
        let closed_snap = vec![PeerSnapshot {
            peer_id: 99,
            default_conn_id: None,
            directly_connected_conns: Vec::new(),
            conns: vec![PeerConnInfo {
                is_closed: true,
                ..Default::default()
            }],
        }];
        assert!(!has_active_connection(&node_with_ip, &closed_snap));

        // Open connection to signaling/relay peer DOES count as active signaling connectivity.
        let open_snap = vec![PeerSnapshot {
            peer_id: 99,
            default_conn_id: None,
            directly_connected_conns: Vec::new(),
            conns: vec![PeerConnInfo {
                is_closed: false,
                ..Default::default()
            }],
        }];
        assert!(has_active_connection(&node_with_ip, &open_snap));

        // Connected tunnel BEFORE DHCP assigns an IPv4 must stay "starting", never "reconnecting".
        let mut node_without_ip = node_with_ip.clone();
        node_without_ip.ipv4_addr = None;
        let pre_dhcp_ev = build_state_event(StateEventInputs {
            node: &node_without_ip,
            peers: &[],
            fallback_hostname: "self-sl-desktop",
            hosting_enabled: true,
            base_port: DEFAULT_BASE_PORT,
            requires_signaling: true,
            has_active_conn: true,
            was_connected: false,
            unreachable_msg: None,
            inbound_err: None,
        });
        assert_eq!(pre_dhcp_ev.phase.as_deref(), Some("starting"));
        assert_eq!(pre_dhcp_ev.signaling_connected, Some(true));

        // Local DHCP IP alone with requires_signaling == true MUST NOT report running!
        let starting_ev = build_state_event(StateEventInputs {
            node: &node_with_ip,
            peers: &[],
            fallback_hostname: "self-sl-desktop",
            hosting_enabled: true,
            base_port: DEFAULT_BASE_PORT,
            requires_signaling: true,
            has_active_conn: false,
            was_connected: false,
            unreachable_msg: Some(DEFAULT_UNREACHABLE_MESSAGE),
            inbound_err: None,
        });
        assert_eq!(starting_ev.phase.as_deref(), Some("starting"));
        assert_eq!(starting_ev.signaling_connected, Some(false));
        assert_eq!(starting_ev.connection_mode.as_deref(), Some("idle"));
        assert_eq!(
            starting_ev.message.as_deref(),
            Some(DEFAULT_UNREACHABLE_MESSAGE)
        );

        // If it was previously connected and dropped, report "reconnecting".
        let reconnecting_ev = build_state_event(StateEventInputs {
            node: &node_with_ip,
            peers: &[],
            fallback_hostname: "self-sl-desktop",
            hosting_enabled: true,
            base_port: DEFAULT_BASE_PORT,
            requires_signaling: true,
            has_active_conn: false,
            was_connected: true,
            unreachable_msg: None,
            inbound_err: None,
        });
        assert_eq!(reconnecting_ev.phase.as_deref(), Some("reconnecting"));
        assert_eq!(reconnecting_ev.signaling_connected, Some(false));
        assert_eq!(reconnecting_ev.connection_mode.as_deref(), Some("idle"));
        assert_eq!(reconnecting_ev.message, None);

        // Once signaling connects AND DHCP IP is assigned -> running + signalingConnected: true.
        let running_ev = build_state_event(StateEventInputs {
            node: &node_with_ip,
            peers: &[],
            fallback_hostname: "self-sl-desktop",
            hosting_enabled: true,
            base_port: DEFAULT_BASE_PORT,
            requires_signaling: true,
            has_active_conn: true,
            was_connected: true,
            unreachable_msg: None,
            inbound_err: None,
        });
        assert_eq!(running_ev.phase.as_deref(), Some("running"));
        assert_eq!(running_ev.signaling_connected, Some(true));
        assert_eq!(running_ev.message, None);

        // Pure-listener hub mode (requires_signaling == false) enters running once IP is assigned.
        let hub_ev = build_state_event(StateEventInputs {
            node: &node_with_ip,
            peers: &[],
            fallback_hostname: "hub-sl-server",
            hosting_enabled: true,
            base_port: DEFAULT_BASE_PORT,
            requires_signaling: false,
            has_active_conn: false,
            was_connected: false,
            unreachable_msg: None,
            inbound_err: None,
        });
        assert_eq!(hub_ev.phase.as_deref(), Some("running"));
        assert_eq!(hub_ev.signaling_connected, Some(false));
    }

    #[test]
    fn extract_peers_maps_direct_relay_idle_and_filters_public_servers() {
        use easytier_proto::common::{
            PeerFeatureFlag, StunInfo, TunnelInfo, Url as PbUrl,
        };
        use easytier_proto::core_peer::peer::{PeerConnInfo, PeerConnStats};

        let node = NodeSnapshot {
            peer_id: 1,
            ipv4_addr: Some("10.126.126.1/24".parse().unwrap()),
            ipv6_addr: None,
            proxy_networks: Vec::new(),
            hostname: "self-sl-desktop".to_string(),
            stun_info: StunInfo::default(),
            instance_id: Uuid::new_v4(),
            listeners: Vec::new(),
            version: "2.7.1".to_string(),
            feature_flags: PeerFeatureFlag::default(),
            ip_list: Default::default(),
            public_ipv6_addr: None,
            ipv6_public_addr_prefix: None,
        };

        let routes = vec![
            // Self (should be skipped)
            Route {
                peer_id: 1,
                ipv4_addr: Some("10.126.126.1/24".parse::<Ipv4Inet>().unwrap().into()),
                cost: 0,
                hostname: "self-sl-desktop".to_string(),
                ..Default::default()
            },
            // Public relay server (should be skipped from peers, used for relay label)
            Route {
                peer_id: 99,
                ipv4_addr: None,
                cost: 1,
                hostname: "public-hk-1".to_string(),
                feature_flag: Some(PeerFeatureFlag {
                    is_public_server: true,
                    ..Default::default()
                }),
                ..Default::default()
            },
            // Direct IPv6 SideLantern host
            Route {
                peer_id: 2,
                ipv4_addr: Some("10.126.126.2/24".parse::<Ipv4Inet>().unwrap().into()),
                next_hop_peer_id: 2,
                cost: 1,
                path_latency: 15,
                hostname: "HomePC-sl-server".to_string(),
                ..Default::default()
            },
            // Relayed peer via public-hk-1
            Route {
                peer_id: 3,
                ipv4_addr: Some("10.126.126.3/24".parse::<Ipv4Inet>().unwrap().into()),
                next_hop_peer_id: 99,
                cost: 2,
                path_latency: 48,
                hostname: "StudioPC-sl-server".to_string(),
                ..Default::default()
            },
            // Relayed peer with unknown next-hop -> fallback "public-relay"
            Route {
                peer_id: 4,
                ipv4_addr: Some("10.126.126.4/24".parse::<Ipv4Inet>().unwrap().into()),
                next_hop_peer_id: 777,
                cost: 2,
                path_latency: 65,
                hostname: "Laptop".to_string(),
                ..Default::default()
            },
            // Route with cost == 0 -> idle
            Route {
                peer_id: 5,
                ipv4_addr: Some("10.126.126.5/24".parse::<Ipv4Inet>().unwrap().into()),
                cost: 0,
                hostname: "Tablet".to_string(),
                ..Default::default()
            },
        ];

        let snaps = vec![PeerSnapshot {
            peer_id: 2,
            default_conn_id: None,
            directly_connected_conns: Vec::new(),
            conns: vec![PeerConnInfo {
                is_closed: false,
                tunnel: Some(TunnelInfo {
                    tunnel_type: "udp".to_string(),
                    remote_addr: Some(PbUrl {
                        url: "udp://[2001:db8::2]:11010".to_string(),
                    }),
                    ..Default::default()
                }),
                stats: Some(PeerConnStats {
                    latency_us: 12_400,
                    ..Default::default()
                }),
                ..Default::default()
            }],
        }];

        let peers = extract_peers(&node, &routes, &snaps);
        assert_eq!(peers.len(), 4);

        // Sorted: SideLantern hosts first (HomePC-sl-server, StudioPC-sl-server), then Laptop, Tablet.
        assert_eq!(peers[0].hostname, "HomePC-sl-server");
        assert!(peers[0].side_lantern_host);
        assert_eq!(peers[0].connection_mode, "direct");
        assert_eq!(peers[0].direct_ip_family, "ipv6");
        assert_eq!(peers[0].relay, "");
        assert_eq!(peers[0].rtt_ms, Some(12));

        assert_eq!(peers[1].hostname, "StudioPC-sl-server");
        assert!(peers[1].side_lantern_host);
        assert_eq!(peers[1].connection_mode, "relay");
        assert_eq!(peers[1].direct_ip_family, "");
        assert_eq!(peers[1].relay, "public-hk-1");
        assert_eq!(peers[1].rtt_ms, Some(48));

        assert_eq!(peers[2].hostname, "Laptop");
        assert!(!peers[2].side_lantern_host);
        assert_eq!(peers[2].connection_mode, "relay");
        assert_eq!(peers[2].relay, "public-relay");
        assert_eq!(peers[2].rtt_ms, Some(65));

        assert_eq!(peers[3].hostname, "Tablet");
        assert_eq!(peers[3].connection_mode, "idle");
        assert_eq!(peers[3].rtt_ms, None);
    }

    #[test]
    fn build_config_restricts_peer_protocols_to_tcp_and_udp() {
        let dir = tempfile::tempdir().unwrap();
        let state_dir = dir.path().to_str().unwrap();

        let ok_peers = vec![
            "tcp://relay1.example.com:11010".to_string(),
            "udp://relay2.example.com:11010".to_string(),
        ];
        let cfg = build_easytier_config(
            "sl-test-net",
            "sl-test-secret",
            "homepc-sl-server",
            Some(&ok_peers),
            None,
            None,
            state_dir,
        )
        .unwrap();
        assert_eq!(cfg.get_peers().len(), 2);

        for unsupported in [
            "quic://relay.example.com:11012",
            "ws://relay.example.com:11011",
            "wss://relay.example.com:11011",
            "http://relay.example.com:11010",
            "https://relay.example.com:11010",
            "ftp://relay.example.com:21",
            "tcp://:11010",
            "tcp://relay.example.com",
            "tcp://relay.example.com:0",
        ] {
            let err = build_easytier_config(
                "sl-test-net",
                "sl-test-secret",
                "homepc-sl-server",
                Some(&[unsupported.to_string()]),
                None,
                None,
                state_dir,
            )
            .unwrap_err();
            assert!(
                err.to_string().contains("unsupported peer URL protocol")
                    || err.to_string().contains("invalid peer URL")
                    || err.to_string().contains("missing a host")
                    || err.to_string().contains("missing a valid port"),
                "unexpected error for {unsupported}: {err:#}"
            );
        }
    }

    #[tokio::test]
    async fn select_target_validates_ri_key_hex_before_binding_local_ports() {
        let dir = tempfile::tempdir().unwrap();
        let events: Arc<std::sync::Mutex<Vec<Event>>> =
            Arc::new(std::sync::Mutex::new(Vec::new()));
        let events_clone = events.clone();
        let helper = EasyTierHelper::new(Arc::new(move |ev| {
            events_clone.lock().unwrap().push(ev);
        }));

        helper
            .handle_command(Command {
                kind: "start".to_string(),
                network_name: format!("sl-key-val-{}", Uuid::new_v4().simple()),
                network_secret: "sl-key-val-secret-1234567890".to_string(),
                peers: Some(vec![]),
                listeners: Some(vec!["tcp://127.0.0.1:0".to_string()]),
                ipv4: Some("10.126.126.9/24".to_string()),
                state_dir: dir.path().to_string_lossy().to_string(),
                hostname: "TestClient".to_string(),
                hosting_enabled: Some(false),
                ..Default::default()
            })
            .await;

        assert!(!helper.has_active_target().await);

        helper
            .handle_command(Command {
                kind: "select_target".to_string(),
                request_id: "bad-key-req".to_string(),
                target_ip: "10.126.126.2".to_string(),
                base_port: DEFAULT_BASE_PORT,
                ri_key_hex: "not-a-valid-32-hex-key".to_string(),
                ..Default::default()
            })
            .await;

        assert!(
            !helper.has_active_target().await,
            "invalid riKeyHex must not leave outbound proxy ports bound"
        );
        {
            let recorded = events.lock().unwrap();
            assert!(
                recorded.iter().any(|ev| {
                    ev.kind == "error"
                        && ev.request_id.as_deref() == Some("bad-key-req")
                        && ev
                            .message
                            .as_deref()
                            .is_some_and(|m| m.contains("riKeyHex"))
                }),
                "expected error event for invalid riKeyHex, got: {recorded:#?}"
            );
            assert!(
                !recorded.iter().any(|ev| ev.kind == "target_selected"),
                "must not emit target_selected on invalid riKeyHex"
            );
        }

        helper.stop().await;
    }

    #[test]
    fn peer_discovery_cache_preserves_unique_id_on_transient_empty_and_clears_on_refusal() {
        let mut cache: HashMap<Ipv4Addr, PeerDiscoveryResult> = HashMap::new();
        let ip = Ipv4Addr::new(10, 126, 126, 5);

        // 1. Initial discovery stores base_port and unique_id.
        let initial = Ok(PeerDiscoveryResult {
            base_port: 48989,
            unique_id: Some("HOST-UID-1".to_string()),
            host_ready: None,
        });
        assert!(apply_peer_discovery_outcome(&mut cache, ip, &initial));
        assert_eq!(
            cache.get(&ip),
            Some(&PeerDiscoveryResult {
                base_port: 48989,
                unique_id: Some("HOST-UID-1".to_string()),
                host_ready: None,
            })
        );

        // 2. Transient empty unique_id with unchanged base_port MUST preserve cached unique_id.
        let transient_empty = Ok(PeerDiscoveryResult {
            base_port: 48989,
            unique_id: None,
            host_ready: None,
        });
        assert!(!apply_peer_discovery_outcome(
            &mut cache,
            ip,
            &transient_empty
        ));
        assert_eq!(
            cache.get(&ip),
            Some(&PeerDiscoveryResult {
                base_port: 48989,
                unique_id: Some("HOST-UID-1".to_string()),
                host_ready: None,
            })
        );

        // 3. New non-empty unique_id replaces cached unique_id.
        let updated_uid = Ok(PeerDiscoveryResult {
            base_port: 48989,
            unique_id: Some("HOST-UID-2".to_string()),
            host_ready: None,
        });
        assert!(apply_peer_discovery_outcome(&mut cache, ip, &updated_uid));
        assert_eq!(
            cache.get(&ip),
            Some(&PeerDiscoveryResult {
                base_port: 48989,
                unique_id: Some("HOST-UID-2".to_string()),
                host_ready: None,
            })
        );

        // 4. Changed base_port with empty unique_id does NOT carry over stale unique_id.
        let port_changed = Ok(PeerDiscoveryResult {
            base_port: 49989,
            unique_id: None,
            host_ready: None,
        });
        assert!(apply_peer_discovery_outcome(&mut cache, ip, &port_changed));
        assert_eq!(
            cache.get(&ip),
            Some(&PeerDiscoveryResult {
                base_port: 49989,
                unique_id: None,
                host_ready: None,
            })
        );

        // 5. Transient network error leaves cache untouched; active refusal deletes it.
        let transient_err = Err(DiscoveryError::Transient("timeout".to_string()));
        assert!(!apply_peer_discovery_outcome(&mut cache, ip, &transient_err));
        assert!(cache.contains_key(&ip));

        let active_refusal = Err(DiscoveryError::ActiveRefusal("connection refused".to_string()));
        assert!(apply_peer_discovery_outcome(&mut cache, ip, &active_refusal));
        assert!(!cache.contains_key(&ip));
    }
}
