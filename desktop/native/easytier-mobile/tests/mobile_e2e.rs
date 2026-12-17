use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use easytier::instance::factory::{NativeCoreInstance, create_native_instance};
use easytier_core::config::toml::{ConfigLoader, NetworkIdentity, TomlConfig};
use easytier_mobile::engine::MobileEngine;
use easytier_mobile::protocol::{DISCOVERY_PORT, MobileState, allowed_ports};
use easytier_proto::common::CompressionAlgoPb;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpStream, UdpSocket};
use tokio::task::JoinSet;
use tokio_util::sync::CancellationToken;
use url::Url;
use uuid::Uuid;

fn find_free_base_port() -> u16 {
    static NEXT_CANDIDATE: AtomicU16 = AtomicU16::new(54100);
    for _ in 0..170 {
        let candidate = NEXT_CANDIDATE.fetch_add(40, Ordering::Relaxed);
        if candidate >= 61000 {
            break;
        }
        let tcp_ports = [candidate - 5, candidate, candidate + 1, candidate + 21];
        let udp_ports = [candidate + 9, candidate + 10, candidate + 11];
        let mut ok = true;
        for p in tcp_ports {
            if std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, p)).is_err() {
                ok = false;
                break;
            }
        }
        if !ok {
            continue;
        }
        for p in udp_ports {
            if std::net::UdpSocket::bind((Ipv4Addr::LOCALHOST, p)).is_err() {
                ok = false;
                break;
            }
        }
        if ok {
            return candidate;
        }
    }
    panic!("could not find free GameStream test port block");
}

fn reserve_free_tcp_port() -> u16 {
    let ln = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    ln.local_addr().unwrap().port()
}

async fn start_test_host_hub(
    net_name: &str,
    net_secret: &str,
    hub_tcp_port: u16,
    base_port: u16,
    unique_id: &str,
) -> (Arc<NativeCoreInstance>, CancellationToken, JoinSet<()>) {
    let cfg = TomlConfig::default();
    cfg.set_hostname(Some("HomePC-sl-server".to_string()));
    cfg.set_network_identity(NetworkIdentity::new(
        net_name.to_string(),
        net_secret.to_string(),
    ));
    cfg.set_ipv4(Some("10.126.126.2/24".parse().unwrap()));
    cfg.set_dhcp(false);
    cfg.set_peers(Vec::new());
    cfg.set_listeners(vec![
        Url::parse(&format!("tcp://127.0.0.1:{hub_tcp_port}")).unwrap(),
    ]);
    let mut flags = cfg.get_flags();
    flags.no_tun = true;
    flags.bind_device = false;
    flags.enable_encryption = true;
    flags.encryption_algorithm = "aes-gcm".to_string();
    flags.enable_ipv6 = false;
    flags.enable_kcp_proxy = false;
    flags.disable_kcp_input = true;
    flags.enable_quic_proxy = false;
    flags.disable_quic_input = true;
    flags.enable_udp_fec = false;
    flags.disable_upnp = true;
    flags.data_compress_algo = CompressionAlgoPb::None as i32;
    cfg.set_flags(flags);

    let instance = create_native_instance(cfg).expect("create host hub instance");
    instance.start().await.expect("start host hub instance");

    let spec = allowed_ports(base_port).unwrap();
    let cancel = CancellationToken::new();
    let mut tasks = JoinSet::new();

    // Bind 3 TCP GameStream echo listeners on the host's EasyTier DataPlane
    for port in spec.tcp {
        let mut ln = instance
            .data_plane_tcp_bind(port, Duration::from_secs(5))
            .await
            .expect("host bind dp tcp");
        let task_cancel = cancel.child_token();
        tasks.spawn(async move {
            loop {
                let accepted = tokio::select! {
                    biased;
                    _ = task_cancel.cancelled() => break,
                    res = ln.accept() => res,
                };
                let Ok((mut s, _)) = accepted else {
                    break;
                };
                tokio::spawn(async move {
                    let mut buf = [0u8; 256];
                    if let Ok(n) = s.read(&mut buf).await
                        && n > 0
                    {
                        let reply = format!(
                            "tcp:{port}:{}",
                            String::from_utf8_lossy(&buf[..n])
                        );
                        let _ = s.write_all(reply.as_bytes()).await;
                        let _ = s.flush().await;
                        let _ = s.shutdown().await;
                    }
                });
            }
        });
    }

    // Bind 3 UDP GameStream echo sockets on the host's EasyTier DataPlane
    for port in spec.udp {
        let sock = instance
            .data_plane_udp_bind(port, Duration::from_secs(5))
            .await
            .expect("host bind dp udp");
        let task_cancel = cancel.child_token();
        tasks.spawn(async move {
            let mut buf = [0u8; 2048];
            loop {
                let recv = tokio::select! {
                    biased;
                    _ = task_cancel.cancelled() => break,
                    res = sock.recv_from(&mut buf) => res,
                };
                let Ok((n, from)) = recv else {
                    break;
                };
                if n > 0 {
                    let reply = format!(
                        "udp:{port}:{}",
                        String::from_utf8_lossy(&buf[..n])
                    );
                    let _ = sock.send_to(reply.as_bytes(), from).await;
                }
            }
        });
    }

    // Bind 47980 /info discovery listener advertising basePort + uniqueId
    let mut disc_ln = instance
        .data_plane_tcp_bind(DISCOVERY_PORT, Duration::from_secs(5))
        .await
        .expect("host bind dp discovery 47980");
    let uid = unique_id.to_string();
    let disc_cancel = cancel.child_token();
    tasks.spawn(async move {
        loop {
            let accepted = tokio::select! {
                biased;
                _ = disc_cancel.cancelled() => break,
                res = disc_ln.accept() => res,
            };
            let Ok((mut s, _)) = accepted else {
                break;
            };
            let uid = uid.clone();
            tokio::spawn(async move {
                let mut req = [0u8; 512];
                let _ = s.read(&mut req).await;
                let body = format!(
                    "{{\"basePort\":{base_port},\"version\":1,\"uniqueId\":\"{uid}\"}}\n"
                );
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = s.write_all(resp.as_bytes()).await;
                let _ = s.flush().await;
                let _ = s.shutdown().await;
            });
        }
    });

    (instance, cancel, tasks)
}

fn wait_for_state<F>(
    engine: &MobileEngine,
    timeout: Duration,
    mut pred: F,
) -> MobileState
where
    F: FnMut(&MobileState) -> bool,
{
    let deadline = Instant::now() + timeout;
    loop {
        let json = engine.state_json();
        let state: MobileState = serde_json::from_str(&json).expect("valid MobileState JSON");
        if pred(&state) {
            return state;
        }
        assert!(
            Instant::now() < deadline,
            "timed out waiting for MobileState predicate; last state: {state:#?}"
        );
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn two_instance_mobile_e2e_discovery_and_fixed_port_loopback_forwarding() {
    let hub_rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap();

    let net_name = format!("sl-mob-e2e-{}", Uuid::new_v4().simple());
    let net_secret = "sl-mob-e2e-secret-9876543210";
    let hub_tcp_port = reserve_free_tcp_port();
    let base_port = find_free_base_port();
    let spec = allowed_ports(base_port).unwrap();

    let (hub_inst, hub_cancel, mut hub_tasks) = hub_rt.block_on(start_test_host_hub(
        &net_name,
        net_secret,
        hub_tcp_port,
        base_port,
        "MOBILE-E2E-UID-42",
    ));

    let state_dir = tempfile::tempdir().unwrap();
    let emitted_states: Arc<Mutex<Vec<MobileState>>> = Arc::new(Mutex::new(Vec::new()));
    let emitted_clone = emitted_states.clone();

    let engine = MobileEngine::new(
        state_dir.path().to_string_lossy().to_string(),
        Some(Box::new(move |json: &str| {
            if let Ok(st) = serde_json::from_str::<MobileState>(json) {
                emitted_clone.lock().unwrap().push(st);
            }
        })),
    )
    .expect("create MobileEngine");

    let cfg_json = serde_json::json!({
        "networkName": net_name,
        "networkSecret": net_secret,
        "peers": [format!("tcp://127.0.0.1:{hub_tcp_port}")],
        "hostname": "iPhone-sl-mobile"
    })
    .to_string();

    engine.start(&cfg_json).expect("start MobileEngine");

    // 1. Wait for signalingConnected == true, phase == "running", DHCP IP assigned, and
    //    HomePC-sl-server discovered via 47980 /info with basePort + uniqueId.
    let state = wait_for_state(&engine, Duration::from_secs(20), |s| {
        s.phase == "running"
            && s.signaling_connected
            && !s.ip.is_empty()
            && s.peers.iter().any(|p| {
                p.ip == "10.126.126.2"
                    && p.is_side_lantern
                    && p.has_discovered_base_port
                    && p.base_port == base_port
                    && p.unique_id == "MOBILE-E2E-UID-42"
            })
    });
    assert_eq!(state.hostname, "iphone-sl-mobile");
    assert_eq!(state.cidr, "10.126.126.0/24");

    // 2. Non-disruptive probe_host & wait_for_direct
    assert!(engine.probe_host("10.126.126.2", i32::from(base_port), 3000));
    assert_eq!(engine.wait_for_direct("10.126.126.2", 2000), "direct");

    // 3. select_target binds exact 6 fixed loopback ports (and NEVER basePort + 1)
    engine
        .select_target("10.126.126.2", i32::from(base_port))
        .expect("select_target should bind 6 fixed loopback ports");
    assert!(engine.is_proxying_loopback());

    let after_select: MobileState = serde_json::from_str(&engine.state_json()).unwrap();
    assert_eq!(after_select.target_ip, "10.126.126.2");
    assert_eq!(after_select.target_base_port, base_port);

    // Verify management port (base_port + 1) is NOT bound on loopback!
    assert!(
        std::net::TcpStream::connect((Ipv4Addr::LOCALHOST, base_port + 1)).is_err(),
        "management port base_port+1 must never be forwarded"
    );

    // 4. Exercise all 3 fixed TCP ports + all 3 fixed UDP ports over 127.0.0.1 -> EasyTier -> Host!
    hub_rt.block_on(async {
        for port in spec.tcp {
            let mut s = TcpStream::connect((Ipv4Addr::LOCALHOST, port))
                .await
                .unwrap_or_else(|e| panic!("connect loopback tcp:{port}: {e}"));
            s.write_all(b"hello-mobile").await.unwrap();
            s.flush().await.unwrap();
            let mut resp = Vec::new();
            tokio::time::timeout(Duration::from_secs(5), s.read_to_end(&mut resp))
                .await
                .expect("tcp reply timeout")
                .expect("tcp read");
            assert_eq!(
                String::from_utf8_lossy(&resp),
                format!("tcp:{port}:hello-mobile")
            );
        }

        for port in spec.udp {
            let client = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let target = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port);
            let mut reply = [0u8; 256];
            let mut got = None;
            for _ in 0..5 {
                client.send_to(b"ping-udp", target).await.unwrap();
                if let Ok(Ok((n, _))) =
                    tokio::time::timeout(Duration::from_millis(800), client.recv_from(&mut reply))
                        .await
                {
                    got = Some(String::from_utf8_lossy(&reply[..n]).to_string());
                    break;
                }
            }
            assert_eq!(
                got.as_deref(),
                Some(format!("udp:{port}:ping-udp").as_str()),
                "UDP echo failed on fixed loopback port {port}"
            );
        }
    });

    // 5. clear_target tears down all 6 loopback listeners and updates state
    engine.clear_target();
    assert!(!engine.is_proxying_loopback());
    let after_clear: MobileState = serde_json::from_str(&engine.state_json()).unwrap();
    assert_eq!(after_clear.target_ip, "");
    assert_eq!(after_clear.target_base_port, 0);
    assert!(
        std::net::TcpStream::connect((Ipv4Addr::LOCALHOST, base_port)).is_err(),
        "loopback port must be closed after clear_target"
    );

    // 6. Emitted callbacks observed running state
    assert!(
        emitted_states
            .lock()
            .unwrap()
            .iter()
            .any(|s| s.phase == "running" && s.signaling_connected)
    );

    engine.destroy();
    hub_cancel.cancel();
    hub_rt.block_on(async {
        while hub_tasks.join_next().await.is_some() {}
        hub_inst.stop().await;
    });
}

#[test]
fn byo_node_unreachable_peer_never_reports_false_green_running() {
    let closed_port = reserve_free_tcp_port();
    let state_dir = tempfile::tempdir().unwrap();
    let engine = MobileEngine::with_unreachable_threshold(
        state_dir.path().to_string_lossy().to_string(),
        None,
        Duration::from_millis(800),
    )
    .expect("create MobileEngine");

    let cfg_json = serde_json::json!({
        "networkName": "sl-unreach-test",
        "networkSecret": "sl-unreach-secret-123456",
        "peers": [format!("tcp://127.0.0.1:{closed_port}")],
        "hostname": "Android-Test"
    })
    .to_string();

    engine.start(&cfg_json).expect("start returns Ok");

    // Wait past unreachable threshold and confirm it surfaces error while NEVER entering "running".
    let st = wait_for_state(&engine, Duration::from_secs(6), |s| !s.error.is_empty());
    assert_ne!(st.phase, "running", "must never report false-green running");
    assert!(!st.signaling_connected);
    assert_eq!(st.connection_mode, "idle");
    assert!(st.error.contains("Unable to reach configured EasyTier node(s)"));

    engine.destroy();
}
