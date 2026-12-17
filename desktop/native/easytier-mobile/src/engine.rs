use std::collections::{HashMap, HashSet};
use std::net::Ipv4Addr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use cidr::Ipv4Inet;
use easytier::common::global_ctx::GlobalCtxEvent;
use easytier::instance::factory::{
    NativeCoreInstance, create_native_instance, subscribe_native_instance_event,
};
use easytier_core::config::toml::{ConfigLoader, NetworkIdentity, PeerConfig, TomlConfig};
use easytier_core::peers::peer_manager::{NodeSnapshot, PeerSnapshot};
use easytier_proto::common::CompressionAlgoPb;
use easytier_proto::core_peer::peer::Route;
use tokio::runtime::{Builder as RuntimeBuilder, Runtime};
use tokio::sync::{Mutex, Semaphore};
use tokio::task::JoinSet;
use tokio_util::sync::CancellationToken;
use url::Url;
use uuid::Uuid;

use crate::forward::{
    DiscoveryError, MobileLoopbackProxy, PeerDiscoveryResult, probe_host_tcp, query_peer_discovery,
};
use crate::protocol::{
    DEFAULT_BASE_PORT, MAX_NETWORK_NAME_LEN, MAX_NETWORK_SECRET_LEN, MAX_WAIT_DIRECT_TIMEOUT_MS,
    MobilePeer, MobileState, StartConfig, allowed_ports, direct_addr_ip_family,
    is_sidelantern_hostname, sanitize_hostname, sort_peers, validate_credential_field,
    validate_peer_urls,
};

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
const RUNTIME_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(3);

/// Owned state-change callback invoked with each normalized `MobileState` JSON string.
pub type StateCallback = Box<dyn Fn(&str) + Send + Sync + 'static>;

/// Thread-safe callback slot guaranteeing that once cleared during `destroy`,
/// no callback is currently executing and no future callback can ever be invoked.
/// Uses an `RwLock` so concurrent state emissions never serialize or deadlock
/// against each other while preserving a hard write-lock barrier for `take()`.
struct CallbackSlot {
    cb: std::sync::RwLock<Option<StateCallback>>,
}

impl CallbackSlot {
    fn new(cb: Option<StateCallback>) -> Self {
        Self {
            cb: std::sync::RwLock::new(cb),
        }
    }

    fn emit(&self, state_json: &str) {
        let guard = self.cb.read().unwrap_or_else(|e| e.into_inner());
        if let Some(ref f) = *guard {
            f(state_json);
        }
    }

    /// Atomically removes and returns the callback closure. Acts as a synchronization barrier
    /// against any in-flight `emit` call.
    fn take(&self) -> Option<StateCallback> {
        let mut guard = self.cb.write().unwrap_or_else(|e| e.into_inner());
        guard.take()
    }
}

/// Pure-userspace EasyTier mobile engine owning a lightweight 2-worker Tokio runtime,
/// BYO Node lifecycle management, signaling connectivity gating, `47980 /info` discovery,
/// and client-only fixed-port loopback forwarding.
pub struct MobileEngine {
    runtime: Option<Runtime>,
    core: EngineCore,
    callback: Arc<CallbackSlot>,
}

impl MobileEngine {
    pub fn new(state_dir: String, on_state: Option<StateCallback>) -> Result<Self> {
        Self::with_unreachable_threshold(state_dir, on_state, SIGNALING_UNREACHABLE_THRESHOLD)
    }

    pub fn with_unreachable_threshold(
        state_dir: String,
        on_state: Option<StateCallback>,
        unreachable_threshold: Duration,
    ) -> Result<Self> {
        let runtime = RuntimeBuilder::new_multi_thread()
            .worker_threads(2)
            .thread_name("easytier-mobile")
            .enable_all()
            .build()
            .context("create easytier-mobile tokio runtime")?;

        let callback = Arc::new(CallbackSlot::new(on_state));
        let core = EngineCore::new(state_dir.trim().to_string(), callback.clone(), unreachable_threshold);

        Ok(Self {
            runtime: Some(runtime),
            core,
            callback,
        })
    }

    fn rt(&self) -> &Runtime {
        self.runtime
            .as_ref()
            .expect("MobileEngine runtime active until destroy")
    }

    /// Starts (or restarts) EasyTier from a JSON config string.
    /// Strictly enforces BYO Node mode (valid non-empty networkName, networkSecret, and peers).
    pub fn start(&self, config_json: &str) -> Result<()> {
        let cfg: StartConfig =
            serde_json::from_str(config_json).context("parse easytier start config JSON")?;
        self.rt().block_on(self.core.start(cfg))
    }

    /// Stops EasyTier, clears loopback forwarders, joins background tasks, and emits `"stopped"`.
    pub fn stop(&self) {
        self.rt().block_on(self.core.stop());
    }

    /// Re-initializes the EasyTier instance from the last validated `StartConfig` if it was
    /// stopped or lost signaling connectivity (intended for mobile foreground / network-change hooks).
    pub fn recover_if_needed(&self) -> Result<()> {
        self.rt().block_on(self.core.recover_if_needed())
    }

    /// Returns the latest normalized `MobileState` JSON string without blocking the Tokio runtime.
    pub fn state_json(&self) -> String {
        self.core.state_json()
    }

    /// Forces an immediate route/peer snapshot refresh and bypasses `47980` discovery cooldown.
    pub fn refresh_peers(&self) {
        self.rt().block_on(self.core.refresh_peers());
    }

    /// Triggers non-blocking overlay reachability/hole-punch probes and fast status burst.
    /// Accepts a JSON array of IPv4 strings (e.g. `["10.126.126.2"]`).
    pub fn warmup_peers(&self, ips_json: &str) {
        let ips = parse_ips_json(ips_json);
        if ips.is_empty() {
            return;
        }
        self.rt().block_on(self.core.warmup_peers(ips));
    }

    /// Polls peer route state up to `timeout_ms` (clamped `[0, 3000]`) waiting for
    /// `connectionMode == "direct"`. Returns `"direct"`, `"relay"`, or `"idle"`.
    pub fn wait_for_direct(&self, target_ip: &str, timeout_ms: i32) -> String {
        self.rt()
            .block_on(self.core.wait_for_direct(target_ip, timeout_ms))
    }

    /// Non-disruptive overlay TCP reachability probe to `target_ip:base_port`.
    pub fn probe_host(&self, target_ip: &str, base_port: i32, timeout_ms: i32) -> bool {
        let Ok(ip) = target_ip.trim().parse::<Ipv4Addr>() else {
            return false;
        };
        let port = match parse_base_port_arg(base_port) {
            Ok(p) => p,
            Err(_) => return false,
        };
        let timeout = if timeout_ms > 0 {
            Duration::from_millis(timeout_ms as u64)
        } else {
            Duration::ZERO
        };
        self.rt().block_on(self.core.probe_host(ip, port, timeout))
    }

    /// Binds the exact 6 fixed GameStream loopback ports on `127.0.0.1` forwarding to `target_ip`.
    pub fn select_target(&self, target_ip: &str, base_port: i32) -> Result<()> {
        let ip = target_ip
            .trim()
            .parse::<Ipv4Addr>()
            .with_context(|| format!("invalid target IP address {target_ip:?}"))?;
        let port = parse_base_port_arg(base_port)?;
        self.rt().block_on(self.core.select_target(ip, port))
    }

    /// Closes all active loopback forwarders and clears target state.
    pub fn clear_target(&self) {
        self.rt().block_on(self.core.clear_target());
    }

    /// Reports whether all 6 loopback forwarders are currently bound and alive.
    pub fn is_proxying_loopback(&self) -> bool {
        self.rt().block_on(self.core.is_proxying_loopback())
    }

    /// Tears down the engine, guarantees the state callback will NEVER be invoked again,
    /// shuts down the owned Tokio runtime, and drops the callback closure on the caller's thread.
    pub fn destroy(mut self) {
        let taken_cb = self.callback.take();
        if let Some(rt) = self.runtime.take() {
            rt.block_on(self.core.stop_without_emit());
            rt.shutdown_timeout(RUNTIME_SHUTDOWN_TIMEOUT);
        }
        drop(taken_cb);
    }
}

impl Drop for MobileEngine {
    fn drop(&mut self) {
        let taken_cb = self.callback.take();
        if let Some(rt) = self.runtime.take() {
            rt.block_on(self.core.stop_without_emit());
            rt.shutdown_timeout(RUNTIME_SHUTDOWN_TIMEOUT);
        }
        drop(taken_cb);
    }
}

#[derive(Clone)]
struct EngineCore {
    state_dir: String,
    callback: Arc<CallbackSlot>,
    latest_state_json: Arc<RwLock<String>>,
    lifecycle_lock: Arc<Mutex<()>>,
    refresh_lock: Arc<Mutex<()>>,
    inner: Arc<Mutex<EngineState>>,
    proxy: Arc<MobileLoopbackProxy>,
    port_probe_sem: Arc<Semaphore>,
    warmup_sem: Arc<Semaphore>,
    wait_direct_sem: Arc<Semaphore>,
}

struct EngineState {
    instance: Option<Arc<NativeCoreInstance>>,
    cancel: Option<CancellationToken>,
    tasks: JoinSet<()>,
    hostname: String,
    last_start_config: Option<StartConfig>,
    was_connected: bool,
    is_running: bool,
    disconnected_since: Option<Instant>,
    last_connect_error: Option<String>,
    unreachable_threshold: Duration,
    last_state_json: String,
    state_epoch: u64,
    peer_discovery: HashMap<Ipv4Addr, PeerDiscoveryResult>,
    peer_port_last_probe: HashMap<Ipv4Addr, Instant>,
    warmup_last_probe: HashMap<Ipv4Addr, Instant>,
    burst_cancel: Option<CancellationToken>,
    burst_targets: HashSet<Ipv4Addr>,
    burst_gen: u64,
}

impl EngineState {
    fn reap_finished_tasks(&mut self) {
        while self.tasks.try_join_next().is_some() {}
    }
}

impl EngineCore {
    fn new(
        state_dir: String,
        callback: Arc<CallbackSlot>,
        unreachable_threshold: Duration,
    ) -> Self {
        let default_hostname = "sidelantern-mobile".to_string();
        let initial_json = MobileState::stopped(&default_hostname).to_json_string();
        Self {
            state_dir,
            callback,
            latest_state_json: Arc::new(RwLock::new(initial_json.clone())),
            lifecycle_lock: Arc::new(Mutex::new(())),
            refresh_lock: Arc::new(Mutex::new(())),
            inner: Arc::new(Mutex::new(EngineState {
                instance: None,
                cancel: None,
                tasks: JoinSet::new(),
                hostname: default_hostname,
                last_start_config: None,
                was_connected: false,
                is_running: false,
                disconnected_since: None,
                last_connect_error: None,
                unreachable_threshold,
                last_state_json: initial_json,
                state_epoch: 0,
                peer_discovery: HashMap::new(),
                peer_port_last_probe: HashMap::new(),
                warmup_last_probe: HashMap::new(),
                burst_cancel: None,
                burst_targets: HashSet::new(),
                burst_gen: 0,
            })),
            proxy: Arc::new(MobileLoopbackProxy::new()),
            port_probe_sem: Arc::new(Semaphore::new(MAX_CONCURRENT_PORT_PROBES)),
            warmup_sem: Arc::new(Semaphore::new(MAX_CONCURRENT_WARMUP_PROBES)),
            wait_direct_sem: Arc::new(Semaphore::new(MAX_CONCURRENT_WAIT_DIRECT)),
        }
    }

    fn state_json(&self) -> String {
        self.latest_state_json
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    fn publish_state_json(&self, state_json: String) {
        {
            let mut latest = self
                .latest_state_json
                .write()
                .unwrap_or_else(|e| e.into_inner());
            *latest = state_json.clone();
        }
        self.callback.emit(&state_json);
    }

    async fn start(&self, cfg: StartConfig) -> Result<()> {
        let _lifecycle = self.lifecycle_lock.lock().await;
        self.start_locked(cfg).await
    }

    async fn start_locked(&self, cfg: StartConfig) -> Result<()> {
        // Validate BYO Node config BEFORE tearing down any existing running instance.
        let network_name =
            validate_credential_field(&cfg.network_name, "networkName", MAX_NETWORK_NAME_LEN)?;
        let network_secret = validate_credential_field(
            &cfg.network_secret,
            "networkSecret",
            MAX_NETWORK_SECRET_LEN,
        )?;
        let peer_urls = validate_peer_urls(&cfg.peers)?;
        let hostname = sanitize_hostname(&cfg.hostname);

        let toml_cfg = build_mobile_easytier_config(
            &network_name,
            &network_secret,
            &hostname,
            &peer_urls,
            cfg.ipv4.as_deref(),
            &self.state_dir,
        )?;

        self.stop_locked(false).await;

        let starting_json = MobileState::starting(&hostname).to_json_string();
        {
            let _refresh = self.refresh_lock.lock().await;
            {
                let mut guard = self.inner.lock().await;
                guard.hostname = hostname.clone();
                guard.state_epoch = guard.state_epoch.wrapping_add(1);
                guard.last_state_json = starting_json.clone();
            }
            self.publish_state_json(starting_json.clone());
        }

        let instance = match create_native_instance(toml_cfg) {
            Ok(inst) => inst,
            Err(err) => {
                let msg = format!("create easytier instance: {err:#}");
                let err_json = MobileState::error(&hostname, &msg).to_json_string();
                {
                    let _refresh = self.refresh_lock.lock().await;
                    {
                        let mut guard = self.inner.lock().await;
                        guard.hostname = hostname;
                        guard.state_epoch = guard.state_epoch.wrapping_add(1);
                        guard.last_state_json = err_json.clone();
                    }
                    self.publish_state_json(err_json);
                }
                bail!("{msg}");
            }
        };

        if let Err(err) = instance.start().await {
            let msg = format!("start easytier instance: {err:#}");
            let err_json = MobileState::error(&hostname, &msg).to_json_string();
            {
                let _refresh = self.refresh_lock.lock().await;
                {
                    let mut guard = self.inner.lock().await;
                    guard.hostname = hostname;
                    guard.state_epoch = guard.state_epoch.wrapping_add(1);
                    guard.last_state_json = err_json.clone();
                }
                self.publish_state_json(err_json);
            }
            bail!("{msg}");
        }

        let cancel = CancellationToken::new();
        {
            let mut guard = self.inner.lock().await;
            guard.instance = Some(instance.clone());
            guard.cancel = Some(cancel.clone());
            guard.hostname = hostname;
            guard.last_start_config = Some(cfg);
            guard.was_connected = false;
            guard.is_running = false;
            guard.disconnected_since = Some(Instant::now());
            guard.last_connect_error = None;
            guard.last_state_json = starting_json;
            guard.state_epoch = guard.state_epoch.wrapping_add(1);
            guard.peer_discovery.clear();
            guard.peer_port_last_probe.clear();
            guard.warmup_last_probe.clear();
            guard.burst_cancel = None;
            guard.burst_targets.clear();
            guard.burst_gen = 0;

            let poll_core = self.clone();
            let poll_cancel = cancel.child_token();
            guard.reap_finished_tasks();
            guard.tasks.spawn(async move {
                poll_core.poll_loop(poll_cancel).await;
            });

            if let Some(mut event_rx) = subscribe_native_instance_event(&instance) {
                let ev_core = self.clone();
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
                                    let mut g = ev_core.inner.lock().await;
                                    if g.instance.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, &ev_inst))
                                        && !g.is_running
                                    {
                                        g.last_connect_error = Some(detail);
                                    }
                                }
                                Ok(GlobalCtxEvent::PeerConnAdded(_))
                                | Ok(GlobalCtxEvent::PeerConnRemoved(_)) => {
                                    ev_core.refresh_state_and_peers(false, false).await;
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
        Ok(())
    }

    async fn stop(&self) {
        let _lifecycle = self.lifecycle_lock.lock().await;
        self.stop_locked(true).await;
    }

    async fn stop_without_emit(&self) {
        let _lifecycle = self.lifecycle_lock.lock().await;
        self.stop_locked(false).await;
    }

    async fn stop_locked(&self, emit_stopped: bool) {
        let (instance, cancel, mut tasks, burst_cancel, hostname) = {
            let mut guard = self.inner.lock().await;
            let tasks = std::mem::replace(&mut guard.tasks, JoinSet::new());
            guard.was_connected = false;
            guard.is_running = false;
            guard.disconnected_since = None;
            guard.last_connect_error = None;
            guard.state_epoch = guard.state_epoch.wrapping_add(1);
            guard.peer_discovery.clear();
            guard.peer_port_last_probe.clear();
            guard.warmup_last_probe.clear();
            guard.burst_targets.clear();
            (
                guard.instance.take(),
                guard.cancel.take(),
                tasks,
                guard.burst_cancel.take(),
                guard.hostname.clone(),
            )
        };

        if let Some(bc) = burst_cancel {
            bc.cancel();
        }
        // Cancelling the root token immediately aborts poll_loop, event/warmup/discovery tasks,
        // and any in-flight `wait_for_direct` or `probe_host` calls.
        if let Some(c) = cancel {
            c.cancel();
        }

        self.proxy.clear().await;

        while tasks.join_next().await.is_some() {}

        if let Some(inst) = instance {
            inst.stop().await;
        }

        let stopped_json = MobileState::stopped(&hostname).to_json_string();
        let _refresh = self.refresh_lock.lock().await;
        let should_emit = {
            let mut guard = self.inner.lock().await;
            let changed = guard.last_state_json != stopped_json;
            guard.last_state_json = stopped_json.clone();
            emit_stopped && changed
        };
        if emit_stopped {
            if should_emit {
                self.publish_state_json(stopped_json);
            } else {
                let mut latest = self
                    .latest_state_json
                    .write()
                    .unwrap_or_else(|e| e.into_inner());
                *latest = stopped_json;
            }
        }
    }

    async fn recover_if_needed(&self) -> Result<()> {
        {
            let _lifecycle = self.lifecycle_lock.lock().await;
            let (needs_restart, saved_cfg) = {
                let guard = self.inner.lock().await;
                let needs_restart = guard.instance.is_none() || !guard.is_running;
                (needs_restart, guard.last_start_config.clone())
            };
            if needs_restart && let Some(cfg) = saved_cfg {
                return self.start_locked(cfg).await;
            }
        }
        self.refresh_peers().await;
        Ok(())
    }

    async fn refresh_peers(&self) {
        self.refresh_state_and_peers(false, true).await;
    }

    async fn warmup_peers(&self, addrs: Vec<Ipv4Addr>) {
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
            let core = self.clone();
            let sem = self.warmup_sem.clone();
            let mut guard = self.inner.lock().await;
            if guard
                .instance
                .as_ref()
                .is_some_and(|cur| Arc::ptr_eq(cur, &instance))
            {
                guard.reap_finished_tasks();
                for ip in to_probe {
                    let inst = instance.clone();
                    let core = core.clone();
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
                            r = query_peer_discovery(&inst, ip, Duration::from_millis(800)) => r,
                        };
                        if let Ok(info) = res {
                            let mut g = core.inner.lock().await;
                            if g.instance.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, &inst)) {
                                update_peer_discovery_cache(&mut g.peer_discovery, ip, info);
                            }
                        }
                        if !task_cancel.is_cancelled() {
                            core.refresh_state_and_peers(false, false).await;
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

        let core = self.clone();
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
                        let peers = core.refresh_state_and_peers(false, false).await;
                        if core.all_burst_targets_direct(&peers).await {
                            break;
                        }
                    }
                }
            }
            let mut g = core.inner.lock().await;
            if g.burst_gen == gen_id {
                g.burst_cancel = None;
                g.burst_targets.clear();
            }
        });
    }

    async fn all_burst_targets_direct(&self, peers: &[MobilePeer]) -> bool {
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

    async fn wait_for_direct(&self, target_ip: &str, timeout_ms: i32) -> String {
        let Ok(parsed_ip) = target_ip.trim().parse::<Ipv4Addr>() else {
            return "idle".to_string();
        };
        let target_str = parsed_ip.to_string();
        let clamped_ms = (timeout_ms.max(0) as u64).min(MAX_WAIT_DIRECT_TIMEOUT_MS);

        let cancel = {
            let guard = self.inner.lock().await;
            if guard.instance.is_none() {
                return "idle".to_string();
            }
            match guard.cancel.clone() {
                Some(c) => c,
                None => return "idle".to_string(),
            }
        };

        let deadline = Instant::now() + Duration::from_millis(clamped_ms);
        let _permit = if clamped_ms > 0 {
            let remaining = deadline.saturating_duration_since(Instant::now());
            let acquired = tokio::select! {
                biased;
                _ = cancel.cancelled() => return "idle".to_string(),
                res = tokio::time::timeout(remaining, self.wait_direct_sem.clone().acquire_owned()) => res,
            };
            match acquired {
                Ok(Ok(p)) => Some(p),
                _ => {
                    if cancel.is_cancelled() {
                        return "idle".to_string();
                    }
                    let peers = tokio::select! {
                        biased;
                        _ = cancel.cancelled() => return "idle".to_string(),
                        p = self.refresh_state_and_peers(false, false) => p,
                    };
                    return peer_mode_by_ip(&peers, &target_str);
                }
            }
        } else {
            None
        };

        let mut peers = tokio::select! {
            biased;
            _ = cancel.cancelled() => return "idle".to_string(),
            p = self.refresh_state_and_peers(false, false) => p,
        };
        let mode = peer_mode_by_ip(&peers, &target_str);
        if mode == "direct" || clamped_ms == 0 {
            return mode;
        }

        let mut ticker = tokio::time::interval(WAIT_DIRECT_POLL_INTERVAL);
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            if cancel.is_cancelled() {
                return "idle".to_string();
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                peers = tokio::select! {
                    biased;
                    _ = cancel.cancelled() => return "idle".to_string(),
                    p = self.refresh_state_and_peers(false, false) => p,
                };
                return peer_mode_by_ip(&peers, &target_str);
            }
            tokio::select! {
                biased;
                _ = cancel.cancelled() => return "idle".to_string(),
                _ = tokio::time::sleep(remaining) => {
                    peers = tokio::select! {
                        biased;
                        _ = cancel.cancelled() => return "idle".to_string(),
                        p = self.refresh_state_and_peers(false, false) => p,
                    };
                    return peer_mode_by_ip(&peers, &target_str);
                }
                _ = ticker.tick() => {
                    peers = tokio::select! {
                        biased;
                        _ = cancel.cancelled() => return "idle".to_string(),
                        p = self.refresh_state_and_peers(false, false) => p,
                    };
                    let m = peer_mode_by_ip(&peers, &target_str);
                    if m == "direct" {
                        return m;
                    }
                }
            }
        }
    }

    async fn probe_host(&self, target_ip: Ipv4Addr, base_port: u16, timeout: Duration) -> bool {
        let (instance, cancel) = {
            let guard = self.inner.lock().await;
            (guard.instance.clone(), guard.cancel.clone())
        };
        let (Some(instance), Some(cancel)) = (instance, cancel) else {
            return false;
        };
        tokio::select! {
            biased;
            _ = cancel.cancelled() => false,
            res = probe_host_tcp(&instance, target_ip, base_port, timeout) => res.is_ok(),
        }
    }

    async fn select_target(&self, target_ip: Ipv4Addr, base_port: u16) -> Result<()> {
        let instance = self.inner.lock().await.instance.clone();
        let Some(instance) = instance else {
            bail!("easytier service is not running");
        };
        self.proxy
            .select_target(instance.clone(), target_ip, base_port)
            .await?;
        {
            let mut guard = self.inner.lock().await;
            if guard
                .instance
                .as_ref()
                .is_none_or(|cur| !Arc::ptr_eq(cur, &instance))
            {
                drop(guard);
                self.proxy.clear_if_instance(&instance).await;
                bail!("easytier service is not running");
            }
            guard.state_epoch = guard.state_epoch.wrapping_add(1);
        }
        self.refresh_state_and_peers(false, false).await;
        Ok(())
    }

    async fn clear_target(&self) {
        self.proxy.clear().await;
        {
            let mut guard = self.inner.lock().await;
            guard.state_epoch = guard.state_epoch.wrapping_add(1);
        }
        self.refresh_state_and_peers(false, false).await;
    }

    async fn is_proxying_loopback(&self) -> bool {
        self.proxy.is_active().await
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
        force_discovery: bool,
    ) -> Vec<MobilePeer> {
        let (instance, peers, has_ip) = self
            .refresh_state_and_peers_core(force_emit_state)
            .await;
        if has_ip && let Some(inst) = instance {
            self.schedule_peer_port_discovery(&inst, &peers, force_discovery)
                .await;
        }
        peers
    }

    async fn refresh_state_and_peers_core(
        &self,
        force_emit_state: bool,
    ) -> (Option<Arc<NativeCoreInstance>>, Vec<MobilePeer>, bool) {
        let _refresh_guard = self.refresh_lock.lock().await;
        let (instance, fallback_hostname, start_epoch) = {
            let guard = self.inner.lock().await;
            (
                guard.instance.clone(),
                guard.hostname.clone(),
                guard.state_epoch,
            )
        };

        let Some(instance) = instance else {
            let stopped_json = MobileState::stopped(&fallback_hostname).to_json_string();
            let should_emit = {
                let mut guard = self.inner.lock().await;
                if guard.instance.is_some() || guard.state_epoch != start_epoch {
                    return (None, Vec::new(), false);
                }
                let changed = guard.last_state_json != stopped_json;
                if changed {
                    guard.last_state_json = stopped_json.clone();
                }
                force_emit_state || changed
            };
            if should_emit {
                self.publish_state_json(stopped_json);
            }
            return (None, Vec::new(), false);
        };

        let node = instance.node_snapshot().await;
        let routes = instance.route_snapshots().await;
        let peer_snaps = instance.peer_snapshots().await;

        let has_active_conn = has_active_connection(&node, &peer_snaps);
        let mut peers = extract_peers(&node, &routes, &peer_snaps);

        let (was_connected, disconnected_since, last_connect_error, unreachable_threshold) = {
            let mut guard = self.inner.lock().await;
            if guard
                .instance
                .as_ref()
                .is_none_or(|cur| !Arc::ptr_eq(cur, &instance))
                || guard.state_epoch != start_epoch
            {
                return (None, Vec::new(), false);
            }
            for peer in &mut peers {
                if let Ok(ip) = peer.ip.parse::<Ipv4Addr>()
                    && let Some(info) = guard.peer_discovery.get(&ip)
                {
                    peer.base_port = info.base_port;
                    peer.has_discovered_base_port = true;
                    peer.unique_id = info.unique_id.clone().unwrap_or_default();
                }
            }
            if has_active_conn {
                if node.ipv4_addr.is_some() {
                    guard.was_connected = true;
                }
                guard.disconnected_since = None;
                guard.last_connect_error = None;
            } else if guard.disconnected_since.is_none() {
                guard.disconnected_since = Some(Instant::now());
            }
            (
                guard.was_connected,
                guard.disconnected_since,
                guard.last_connect_error.clone(),
                guard.unreachable_threshold,
            )
        };

        let unreachable_msg = if !has_active_conn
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

        // Re-read active target immediately before building state so a concurrent target switch
        // is never shadowed by an older pre-switch proxy snapshot.
        let active_target = self.proxy.active_target().await;

        let state = build_mobile_state(MobileStateInputs {
            node: &node,
            peers: peers.clone(),
            fallback_hostname: &fallback_hostname,
            has_active_conn,
            was_connected,
            unreachable_msg: unreachable_msg.as_deref(),
            active_target,
        });

        let state_json = state.to_json_string();
        let should_emit = {
            let mut guard = self.inner.lock().await;
            guard.reap_finished_tasks();
            if guard
                .instance
                .as_ref()
                .is_none_or(|cur| !Arc::ptr_eq(cur, &instance))
                || guard.state_epoch != start_epoch
            {
                return (None, Vec::new(), false);
            }
            guard.is_running = state.phase == "running";
            let changed = state_json != guard.last_state_json;
            if changed {
                guard.last_state_json = state_json.clone();
            }
            force_emit_state || changed
        };

        if should_emit {
            self.publish_state_json(state_json);
        }

        (Some(instance), peers, node.ipv4_addr.is_some())
    }

    async fn schedule_peer_port_discovery(
        &self,
        instance: &Arc<NativeCoreInstance>,
        peers: &[MobilePeer],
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
                if !peer.online || !peer.is_side_lantern {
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

        let core = self.clone();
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
            let core = core.clone();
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
                    let mut g = core.inner.lock().await;
                    if g.instance.as_ref().is_some_and(|cur| Arc::ptr_eq(cur, &inst)) {
                        apply_peer_discovery_outcome(&mut g.peer_discovery, ip, &res)
                    } else {
                        false
                    }
                };
                if changed {
                    let _ = core.refresh_state_and_peers_core(false).await;
                }
            });
        }
    }
}

/// Builds a streaming-safe pure-userspace EasyTier `TomlConfig` for mobile clients.
pub fn build_mobile_easytier_config(
    network_name: &str,
    network_secret: &str,
    hostname: &str,
    peer_urls: &[Url],
    static_ipv4: Option<&str>,
    state_dir: &str,
) -> Result<TomlConfig> {
    if peer_urls.is_empty() {
        bail!("at least one signaling peer URL is required");
    }

    let config = TomlConfig::default();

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

    config.set_peers(
        peer_urls
            .iter()
            .cloned()
            .map(|uri| PeerConfig {
                uri,
                peer_public_key: None,
            })
            .collect(),
    );

    // Ephemeral UDP + TCP listeners for P2P hole punching (IPv6 shadow added automatically).
    config.set_listeners(vec![
        Url::parse("udp://0.0.0.0:0").expect("valid static udp listener URL"),
        Url::parse("tcp://0.0.0.0:0").expect("valid static tcp listener URL"),
    ]);

    // Streaming-safe mobile flags: pure userspace (no_tun, bind_device=false), AES-GCM, IPv6
    // underlay hole punching, NO KCP/QUIC proxy, NO EasyTier FEC, NO UPnP.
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
    flags.disable_upnp = true;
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
pub fn update_peer_discovery_cache(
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
pub fn apply_peer_discovery_outcome(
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

/// Maps EasyTier route + peer snapshots into normalized `MobilePeer` entries.
pub fn extract_peers(
    node: &NodeSnapshot,
    routes: &[Route],
    peer_snaps: &[PeerSnapshot],
) -> Vec<MobilePeer> {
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
            let rtt = conn_rtt
                .or_else(|| positive_i32_to_u32(route.path_latency))
                .unwrap_or(0);
            ("direct".to_string(), fam, String::new(), rtt)
        } else if route.cost > 1 {
            let next_hop_name = hostname_by_id
                .get(&route.next_hop_peer_id)
                .copied()
                .filter(|s| !s.is_empty())
                .unwrap_or("relay");
            let rtt = route
                .path_latency_latency_first
                .and_then(positive_i32_to_u32)
                .or_else(|| positive_i32_to_u32(route.path_latency))
                .unwrap_or(0);
            (
                "relay".to_string(),
                String::new(),
                next_hop_name.to_string(),
                rtt,
            )
        } else {
            ("idle".to_string(), String::new(), String::new(), 0)
        };

        let hostname = route.hostname.trim().to_string();
        peers.push(MobilePeer {
            id: route.peer_id.to_string(),
            is_side_lantern: is_sidelantern_hostname(&hostname),
            hostname,
            ip: ip.to_string(),
            os: String::new(),
            online: true,
            base_port: 0,
            has_discovered_base_port: false,
            unique_id: String::new(),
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
/// Intentionally ignores OSPF routes alone so stale routes never produce false-green states.
pub fn has_active_connection(node: &NodeSnapshot, peer_snaps: &[PeerSnapshot]) -> bool {
    peer_snaps
        .iter()
        .filter(|snap| snap.peer_id != node.peer_id)
        .any(|snap| snap.conns.iter().any(|conn| !conn.is_closed))
}

struct MobileStateInputs<'a> {
    node: &'a NodeSnapshot,
    peers: Vec<MobilePeer>,
    fallback_hostname: &'a str,
    has_active_conn: bool,
    was_connected: bool,
    unreachable_msg: Option<&'a str>,
    active_target: Option<(Ipv4Addr, u16)>,
}

fn build_mobile_state(inputs: MobileStateInputs<'_>) -> MobileState {
    let MobileStateInputs {
        node,
        peers,
        fallback_hostname,
        has_active_conn,
        was_connected,
        unreachable_msg,
        active_target,
    } = inputs;

    let hostname = if node.hostname.trim().is_empty() {
        fallback_hostname.to_string()
    } else {
        node.hostname.trim().to_string()
    };

    let ip = node
        .ipv4_addr
        .map(|v| v.address().to_string())
        .unwrap_or_default();
    let cidr = node
        .ipv4_addr
        .map(|v| v.network().to_string())
        .unwrap_or_default();

    // Real BYO Node signaling gating: phase="running" ONLY when DHCP IPv4 is assigned AND
    // at least one open PeerConnInfo exists.
    let is_running = node.ipv4_addr.is_some() && has_active_conn;

    let (phase, error) = if is_running {
        ("running".to_string(), String::new())
    } else {
        let phase = if was_connected && !has_active_conn {
            "reconnecting".to_string()
        } else {
            "starting".to_string()
        };
        (
            phase,
            unreachable_msg.map(ToString::to_string).unwrap_or_default(),
        )
    };

    let (connection_mode, direct_ip_family, relay) = if is_running {
        let mut has_direct = false;
        let mut has_v6 = false;
        let mut has_v4 = false;
        let mut first_relay = String::new();

        for p in &peers {
            if p.connection_mode == "direct" {
                has_direct = true;
                if p.direct_ip_family == "ipv6" {
                    has_v6 = true;
                } else if p.direct_ip_family == "ipv4" {
                    has_v4 = true;
                }
            } else if p.connection_mode == "relay" && first_relay.is_empty() {
                first_relay = p.relay.clone();
            }
        }
        if has_direct {
            let fam = if has_v6 {
                "ipv6".to_string()
            } else if has_v4 {
                "ipv4".to_string()
            } else {
                String::new()
            };
            ("direct".to_string(), fam, String::new())
        } else if !first_relay.is_empty() {
            ("relay".to_string(), String::new(), first_relay)
        } else {
            ("idle".to_string(), String::new(), String::new())
        }
    } else {
        ("idle".to_string(), String::new(), String::new())
    };

    let (target_ip, target_base_port) = active_target
        .map(|(ip, port)| (ip.to_string(), port))
        .unwrap_or_else(|| (String::new(), 0));

    MobileState {
        phase,
        signaling_connected: has_active_conn,
        ip,
        cidr,
        hostname,
        connection_mode,
        direct_ip_family,
        relay,
        target_ip,
        target_base_port,
        error,
        peers,
    }
}

fn peer_mode_by_ip(peers: &[MobilePeer], target_ip: &str) -> String {
    peers
        .iter()
        .find(|p| p.ip == target_ip)
        .map(|p| {
            if p.connection_mode.is_empty() {
                "idle".to_string()
            } else {
                p.connection_mode.clone()
            }
        })
        .unwrap_or_else(|| "idle".to_string())
}

fn parse_base_port_arg(base_port: i32) -> Result<u16> {
    if base_port == 0 {
        return Ok(DEFAULT_BASE_PORT);
    }
    let port = u16::try_from(base_port)
        .map_err(|_| anyhow::anyhow!("basePort {base_port} out of valid u16 range"))?;
    allowed_ports(port)?;
    Ok(port)
}

fn parse_ips_json(raw: &str) -> Vec<Ipv4Addr> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let items: Vec<String> = if let Ok(list) = serde_json::from_str::<Vec<String>>(trimmed) {
        list
    } else {
        trimmed
            .split([',', '\n', '\r'])
            .map(ToString::to_string)
            .collect()
    };
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for s in items {
        if let Ok(ip) = s.trim().parse::<Ipv4Addr>()
            && !ip.is_unspecified()
            && seen.insert(ip)
        {
            out.push(ip);
        }
    }
    out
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn build_mobile_config_enforces_streaming_safe_flags_and_persists_instance_id() {
        let dir = tempfile::tempdir().unwrap();
        let peers = validate_peer_urls(&[
            "tcp://node.example.com:11010".to_string(),
            "udp://[240e:1234::1]:11010".to_string(),
        ])
        .unwrap();

        let cfg1 = build_mobile_easytier_config(
            "sl-test-net",
            "sl-test-secret",
            "iphone-sl-mobile",
            &peers,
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
        assert!(flags.disable_upnp);
        assert_eq!(flags.data_compress_algo, CompressionAlgoPb::None as i32);
        assert!(cfg1.get_dhcp());
        assert_eq!(cfg1.get_peers().len(), 2);

        let cfg2 = build_mobile_easytier_config(
            "sl-test-net",
            "sl-test-secret",
            "iphone-sl-mobile",
            &peers,
            None,
            dir.path().to_str().unwrap(),
        )
        .unwrap();
        assert_eq!(cfg1.get_id(), cfg2.get_id());
    }

    #[test]
    fn signaling_gating_never_reports_false_green_without_open_peer_conn() {
        use easytier_proto::common::{PeerFeatureFlag, StunInfo};
        use easytier_proto::core_peer::peer::PeerConnInfo;

        let node_with_ip = NodeSnapshot {
            peer_id: 1,
            ipv4_addr: Some("10.126.126.4/24".parse().unwrap()),
            ipv6_addr: None,
            proxy_networks: Vec::new(),
            hostname: "iphone-sl-mobile".to_string(),
            stun_info: StunInfo::default(),
            instance_id: Uuid::new_v4(),
            listeners: Vec::new(),
            version: "2.7.1".to_string(),
            feature_flags: PeerFeatureFlag::default(),
            ip_list: Default::default(),
            public_ipv6_addr: None,
            ipv6_public_addr_prefix: None,
        };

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

        // DHCP IP without active peer connection MUST stay "starting" (never "running").
        let starting = build_mobile_state(MobileStateInputs {
            node: &node_with_ip,
            peers: vec![],
            fallback_hostname: "iphone-sl-mobile",
            has_active_conn: false,
            was_connected: false,
            unreachable_msg: Some(DEFAULT_UNREACHABLE_MESSAGE),
            active_target: None,
        });
        assert_eq!(starting.phase, "starting");
        assert!(!starting.signaling_connected);
        assert_eq!(starting.connection_mode, "idle");
        assert_eq!(starting.error, DEFAULT_UNREACHABLE_MESSAGE);

        // Drop after prior connection -> "reconnecting".
        let reconnecting = build_mobile_state(MobileStateInputs {
            node: &node_with_ip,
            peers: vec![],
            fallback_hostname: "iphone-sl-mobile",
            has_active_conn: false,
            was_connected: true,
            unreachable_msg: None,
            active_target: None,
        });
        assert_eq!(reconnecting.phase, "reconnecting");
        assert!(!reconnecting.signaling_connected);

        // Active peer connection WITHOUT DHCP IP yet -> still "starting".
        let mut node_no_ip = node_with_ip.clone();
        node_no_ip.ipv4_addr = None;
        let pre_dhcp = build_mobile_state(MobileStateInputs {
            node: &node_no_ip,
            peers: vec![],
            fallback_hostname: "iphone-sl-mobile",
            has_active_conn: true,
            was_connected: false,
            unreachable_msg: None,
            active_target: None,
        });
        assert_eq!(pre_dhcp.phase, "starting");
        assert!(pre_dhcp.signaling_connected);

        // Both DHCP IP and open peer connection -> "running" & signalingConnected = true.
        let running = build_mobile_state(MobileStateInputs {
            node: &node_with_ip,
            peers: vec![],
            fallback_hostname: "iphone-sl-mobile",
            has_active_conn: true,
            was_connected: true,
            unreachable_msg: None,
            active_target: Some((Ipv4Addr::new(10, 126, 126, 2), 47989)),
        });
        assert_eq!(running.phase, "running");
        assert!(running.signaling_connected);
        assert_eq!(running.target_ip, "10.126.126.2");
        assert_eq!(running.target_base_port, 47989);
        assert!(running.error.is_empty());
    }

    #[test]
    fn peer_discovery_cache_preserves_unique_id_on_transient_empty_and_clears_on_refusal() {
        let mut cache: HashMap<Ipv4Addr, PeerDiscoveryResult> = HashMap::new();
        let ip = Ipv4Addr::new(10, 126, 126, 2);

        assert!(apply_peer_discovery_outcome(
            &mut cache,
            ip,
            &Ok(PeerDiscoveryResult {
                base_port: 48989,
                unique_id: Some("HOST-UID-1".to_string()),
            })
        ));
        // Transient empty unique_id with unchanged base_port preserves cached unique_id.
        assert!(!apply_peer_discovery_outcome(
            &mut cache,
            ip,
            &Ok(PeerDiscoveryResult {
                base_port: 48989,
                unique_id: None,
            })
        ));
        assert_eq!(
            cache.get(&ip).and_then(|v| v.unique_id.as_deref()),
            Some("HOST-UID-1")
        );

        // Transient error preserves cache; active refusal evicts it.
        assert!(!apply_peer_discovery_outcome(
            &mut cache,
            ip,
            &Err(DiscoveryError::Transient("timeout".to_string()))
        ));
        assert!(cache.contains_key(&ip));

        assert!(apply_peer_discovery_outcome(
            &mut cache,
            ip,
            &Err(DiscoveryError::ActiveRefusal("refused".to_string()))
        ));
        assert!(!cache.contains_key(&ip));
    }

    #[test]
    fn engine_start_enforces_byo_node_validation() {
        let dir = tempfile::tempdir().unwrap();
        let engine = MobileEngine::new(dir.path().to_string_lossy().to_string(), None).unwrap();

        // Missing networkName
        assert!(
            engine
                .start(r#"{"networkName":"","networkSecret":"sec","peers":["tcp://1.2.3.4:11010"]}"#)
                .is_err()
        );
        // Missing networkSecret
        assert!(
            engine
                .start(r#"{"networkName":"net","networkSecret":"","peers":["tcp://1.2.3.4:11010"]}"#)
                .is_err()
        );
        // Empty peers (BYO Node required!)
        assert!(
            engine
                .start(r#"{"networkName":"net","networkSecret":"sec","peers":[]}"#)
                .is_err()
        );
        // Unsupported scheme
        assert!(
            engine
                .start(r#"{"networkName":"net","networkSecret":"sec","peers":["quic://1.2.3.4:11012"]}"#)
                .is_err()
        );

        engine.destroy();
    }

    #[test]
    fn callback_slot_allows_concurrent_emissions_and_enforces_destroy_barrier() {
        use std::sync::Barrier;
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

        // 1. Two threads calling emit() concurrently MUST both enter the callback simultaneously
        //    (a Mutex would deadlock on the 2-party Barrier; RwLock::read allows concurrency).
        let barrier = Arc::new(Barrier::new(2));
        let concurrent_calls = Arc::new(AtomicUsize::new(0));
        let b_clone = barrier.clone();
        let c_clone = concurrent_calls.clone();
        let slot = Arc::new(CallbackSlot::new(Some(Box::new(move |_json: &str| {
            c_clone.fetch_add(1, Ordering::SeqCst);
            b_clone.wait();
        }))));

        let s1 = slot.clone();
        let s2 = slot.clone();
        let t1 = std::thread::spawn(move || s1.emit("{\"phase\":\"running\"}"));
        let t2 = std::thread::spawn(move || s2.emit("{\"phase\":\"running\"}"));
        t1.join().unwrap();
        t2.join().unwrap();
        assert_eq!(concurrent_calls.load(Ordering::SeqCst), 2);

        // 2. take() must wait for any in-flight emit() to finish and block all future emissions.
        let entered = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        let post_take_calls = Arc::new(AtomicUsize::new(0));
        let taken = Arc::new(AtomicBool::new(false));

        let e_cb = entered.clone();
        let r_cb = release.clone();
        let pt_cb = post_take_calls.clone();
        let tk_cb = taken.clone();
        let slot2 = Arc::new(CallbackSlot::new(Some(Box::new(move |_json: &str| {
            if tk_cb.load(Ordering::SeqCst) {
                pt_cb.fetch_add(1, Ordering::SeqCst);
                return;
            }
            e_cb.wait();
            r_cb.wait();
        }))));

        let s_emit = slot2.clone();
        let emit_thread = std::thread::spawn(move || s_emit.emit("{\"phase\":\"starting\"}"));
        entered.wait();

        let s_take = slot2.clone();
        let tk_done = taken.clone();
        let take_thread = std::thread::spawn(move || {
            let cb = s_take.take();
            assert!(cb.is_some());
            tk_done.store(true, Ordering::SeqCst);
        });

        // While emit_thread is still inside the callback, take() must not have completed yet.
        std::thread::sleep(Duration::from_millis(30));
        assert!(!taken.load(Ordering::SeqCst));

        release.wait();
        emit_thread.join().unwrap();
        take_thread.join().unwrap();
        assert!(taken.load(Ordering::SeqCst));

        // Any subsequent emit() after take() is a no-op.
        slot2.emit("{\"phase\":\"stopped\"}");
        assert_eq!(post_take_calls.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn concurrent_start_and_stop_are_serialized_without_leaking_instance() {
        let ln = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let unused_port = ln.local_addr().unwrap().port();
        drop(ln);

        let dir = tempfile::tempdir().unwrap();
        let engine = Arc::new(
            MobileEngine::new(dir.path().to_string_lossy().to_string(), None).unwrap(),
        );
        let cfg_json = serde_json::json!({
            "networkName": "sl-race-test",
            "networkSecret": "sl-race-secret-123456",
            "peers": [format!("tcp://127.0.0.1:{unused_port}")],
            "hostname": "Android-Race"
        })
        .to_string();

        let mut threads = Vec::new();
        for i in 0..4 {
            let eng = engine.clone();
            let cfg = cfg_json.clone();
            threads.push(std::thread::spawn(move || {
                for step in 0..3 {
                    if (i + step) % 2 == 0 {
                        let _ = eng.start(&cfg);
                    } else {
                        eng.stop();
                    }
                }
            }));
        }

        // Also run an in-flight wait_for_direct concurrently and ensure stop cancels it cleanly.
        let eng_wait = engine.clone();
        let wait_thread = std::thread::spawn(move || {
            let mode = eng_wait.wait_for_direct("10.126.126.2", 3000);
            assert!(mode == "idle" || mode == "direct" || mode == "relay");
        });

        for t in threads {
            t.join().unwrap();
        }
        engine.stop();
        wait_thread.join().unwrap();

        let final_state: MobileState = serde_json::from_str(&engine.state_json()).unwrap();
        assert_eq!(final_state.phase, "stopped");
        assert!(!final_state.signaling_connected);
        let has_instance = engine.rt().block_on(async {
            engine.core.inner.lock().await.instance.is_some()
        });
        assert!(!has_instance, "no NativeCoreInstance may leak after serialized stop");

        Arc::try_unwrap(engine)
            .ok()
            .expect("unique MobileEngine ownership")
            .destroy();
    }

    #[test]
    fn refresh_serialization_preserves_target_ip_under_concurrent_refreshes() {
        let ln = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let unused_port = ln.local_addr().unwrap().port();
        drop(ln);

        // Find a free base port block for loopback proxy binding.
        let mut chosen_base = None;
        for base in (56000u16..59000u16).step_by(40) {
            let tcp_ok = [base - 5, base, base + 21]
                .iter()
                .all(|&p| std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, p)).is_ok());
            let udp_ok = [base + 9, base + 10, base + 11]
                .iter()
                .all(|&p| std::net::UdpSocket::bind((Ipv4Addr::LOCALHOST, p)).is_ok());
            if tcp_ok && udp_ok {
                chosen_base = Some(base);
                break;
            }
        }
        let base_port = chosen_base.expect("free loopback base port block");

        let dir = tempfile::tempdir().unwrap();
        let emitted: Arc<std::sync::Mutex<Vec<MobileState>>> =
            Arc::new(std::sync::Mutex::new(Vec::new()));
        let emitted_cb = emitted.clone();
        let engine = Arc::new(
            MobileEngine::new(
                dir.path().to_string_lossy().to_string(),
                Some(Box::new(move |json: &str| {
                    if let Ok(st) = serde_json::from_str::<MobileState>(json) {
                        emitted_cb.lock().unwrap().push(st);
                    }
                })),
            )
            .unwrap(),
        );

        let cfg_json = serde_json::json!({
            "networkName": "sl-refresh-test",
            "networkSecret": "sl-refresh-secret-123456",
            "peers": [format!("tcp://127.0.0.1:{unused_port}")],
            "hostname": "Android-Refresh"
        })
        .to_string();
        engine.start(&cfg_json).expect("engine start");

        // Hammer refresh_peers concurrently while selecting a target so any stale pre-select
        // snapshot race would overwrite targetIp back to "".
        let stop_hammer = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let eng_hammer = engine.clone();
        let stop_flag = stop_hammer.clone();
        let hammer = std::thread::spawn(move || {
            while !stop_flag.load(std::sync::atomic::Ordering::Relaxed) {
                eng_hammer.refresh_peers();
            }
        });

        engine
            .select_target("10.126.126.2", i32::from(base_port))
            .expect("select_target should bind loopback ports");
        let after_select: MobileState = serde_json::from_str(&engine.state_json()).unwrap();
        assert_eq!(after_select.target_ip, "10.126.126.2");
        assert_eq!(after_select.target_base_port, base_port);

        // Keep refreshing after select_target and confirm targetIp NEVER regresses to "".
        std::thread::sleep(Duration::from_millis(80));
        stop_hammer.store(true, std::sync::atomic::Ordering::Relaxed);
        hammer.join().unwrap();

        let final_state: MobileState = serde_json::from_str(&engine.state_json()).unwrap();
        assert_eq!(final_state.target_ip, "10.126.126.2");
        assert_eq!(final_state.target_base_port, base_port);

        // Verify no emitted snapshot AFTER the first targetIp == "10.126.126.2" reverted to "".
        let log = emitted.lock().unwrap();
        let first_selected_idx = log
            .iter()
            .position(|s| s.target_ip == "10.126.126.2")
            .expect("should have emitted selected targetIp");
        for later in &log[first_selected_idx..] {
            assert_eq!(
                later.target_ip, "10.126.126.2",
                "stale poll snapshot must never overwrite targetIp after select_target"
            );
        }
        drop(log);

        engine.clear_target();
        Arc::try_unwrap(engine)
            .ok()
            .expect("unique MobileEngine ownership")
            .destroy();
    }
}
