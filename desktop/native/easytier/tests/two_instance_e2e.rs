use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicU16, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes128Gcm, Nonce};
use side_lantern_easytier::engine::EasyTierHelper;
use side_lantern_easytier::forward::{query_peer_base_port, query_peer_discovery};
use side_lantern_easytier::protocol::{Command, DISCOVERY_PORT, Event, LocalPorts};
use side_lantern_easytier::rtsp::{build_encrypted_rtsp_iv, parse_rtsp_key_hex};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream, UdpSocket};

struct EventRecorder {
    events: Arc<Mutex<Vec<Event>>>,
}

impl EventRecorder {
    fn new() -> (Self, Arc<dyn Fn(Event) + Send + Sync>) {
        let events = Arc::new(Mutex::new(Vec::new()));
        let clone = events.clone();
        let sink = Arc::new(move |ev: Event| {
            clone.lock().unwrap().push(ev);
        });
        (Self { events }, sink)
    }

    async fn wait_for<F>(&self, timeout: Duration, mut pred: F) -> Event
    where
        F: FnMut(&Event) -> bool,
    {
        let deadline = Instant::now() + timeout;
        loop {
            {
                let guard = self.events.lock().unwrap();
                if let Some(ev) = guard.iter().rev().find(|e| pred(e)) {
                    return ev.clone();
                }
            }
            assert!(
                Instant::now() < deadline,
                "timed out waiting for event; recorded events: {:#?}",
                self.events.lock().unwrap()
            );
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }
}

fn find_free_base_port() -> u16 {
    static NEXT_CANDIDATE: AtomicU16 = AtomicU16::new(52100);
    for _ in 0..170 {
        let candidate = NEXT_CANDIDATE.fetch_add(40, Ordering::Relaxed);
        if candidate >= 59000 {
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

fn seal_rtsp_frame(key: &[u8; 16], seq: u32, plaintext: &str) -> Vec<u8> {
    let cipher = Aes128Gcm::new_from_slice(key).unwrap();
    let iv = build_encrypted_rtsp_iv(seq, b'H');
    let sealed = cipher
        .encrypt(Nonce::from_slice(&iv), plaintext.as_bytes())
        .unwrap();
    let ct = &sealed[..plaintext.len()];
    let tag = &sealed[plaintext.len()..];
    let mut frame = Vec::with_capacity(24 + ct.len());
    frame.extend_from_slice(&(0x8000_0000u32 | (ct.len() as u32)).to_be_bytes());
    frame.extend_from_slice(&seq.to_be_bytes());
    frame.extend_from_slice(tag);
    frame.extend_from_slice(ct);
    frame
}

fn unseal_rtsp_frame(key: &[u8; 16], raw: &[u8]) -> String {
    assert!(raw.len() >= 24);
    let type_and_len = u32::from_be_bytes(raw[0..4].try_into().unwrap());
    assert_ne!(type_and_len & 0x8000_0000, 0);
    let len = (type_and_len & !0x8000_0000) as usize;
    let seq = u32::from_be_bytes(raw[4..8].try_into().unwrap());
    let tag = &raw[8..24];
    let ct = &raw[24..24 + len];
    let mut combined = Vec::with_capacity(len + 16);
    combined.extend_from_slice(ct);
    combined.extend_from_slice(tag);
    let cipher = Aes128Gcm::new_from_slice(key).unwrap();
    let iv = build_encrypted_rtsp_iv(seq, b'H');
    let pt = cipher
        .decrypt(Nonce::from_slice(&iv), combined.as_ref())
        .expect("decrypt rewritten encrypted RTSP frame");
    String::from_utf8(pt).unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn two_instance_no_tun_end_to_end_forwarding_discovery_and_security() {
    let base_port = find_free_base_port();
    let host_listen_port = reserve_free_tcp_port();

    // Local mock GameStream services on 127.0.0.1
    // 1) Whitelisted HTTP TCP server on base_port (answers /serverinfo XML for 47980 discovery, echoes otherwise)
    let expected_unique_id = "E2E-HOST-UID-9876";
    let http_ln = TcpListener::bind((Ipv4Addr::LOCALHOST, base_port))
        .await
        .unwrap();
    let http_srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = http_ln.accept().await else {
                break;
            };
            tokio::spawn(async move {
                let mut buf = [0u8; 512];
                if let Ok(n) = s.read(&mut buf).await
                    && n > 0
                {
                    if buf[..n].starts_with(b"GET /serverinfo") {
                        let resp = format!(
                            "HTTP/1.0 200 OK\r\nContent-Type: application/xml\r\n\r\n<root status_code=\"200\"><hostname>HomePC</hostname><uniqueid>{expected_unique_id}</uniqueid></root>"
                        );
                        let _ = s.write_all(resp.as_bytes()).await;
                    } else {
                        let mut reply = b"echo:".to_vec();
                        reply.extend_from_slice(&buf[..n]);
                        let _ = s.write_all(&reply).await;
                    }
                    let _ = s.shutdown().await;
                }
            });
        }
    });

    // 2) Management TCP server on base_port + 1 (MUST NEVER be reachable over overlay!)
    let mgmt_ln = TcpListener::bind((Ipv4Addr::LOCALHOST, base_port + 1))
        .await
        .unwrap();
    let mgmt_srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = mgmt_ln.accept().await else {
                break;
            };
            let _ = s.write_all(b"SECRET-ADMIN").await;
        }
    });

    // 3) Whitelisted Video UDP echo server on base_port + 9
    let udp_sock = UdpSocket::bind((Ipv4Addr::LOCALHOST, base_port + 9))
        .await
        .unwrap();
    let udp_srv = tokio::spawn(async move {
        let mut buf = [0u8; 2048];
        loop {
            let Ok((n, src)) = udp_sock.recv_from(&mut buf).await else {
                break;
            };
            let mut reply = b"udp-ack:".to_vec();
            reply.extend_from_slice(&buf[..n]);
            let _ = udp_sock.send_to(&reply, src).await;
        }
    });

    // 4) Whitelisted RTSP TCP server on base_port + 21 (plaintext when req starts with 'P', encrypted when 'E')
    let rtsp_key_hex = "00112233445566778899AABBCCDDEEFF";
    let rtsp_key = parse_rtsp_key_hex(rtsp_key_hex).unwrap().unwrap();
    let rtsp_ln = TcpListener::bind((Ipv4Addr::LOCALHOST, base_port + 21))
        .await
        .unwrap();
    let video_remote_port = base_port + 9;
    let rtsp_srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = rtsp_ln.accept().await else {
                break;
            };
            tokio::spawn(async move {
                let mut req = [0u8; 64];
                if let Ok(n) = s.read(&mut req).await
                    && n > 0
                {
                    let msg = format!(
                        "RTSP/1.0 200 OK\r\nCSeq: 1\r\nTransport: unicast;server_port={video_remote_port}\r\n\r\n"
                    );
                    if req[0] == b'E' {
                        let frame = seal_rtsp_frame(&rtsp_key, 1, &msg);
                        let _ = s.write_all(&frame).await;
                    } else {
                        let _ = s.write_all(msg.as_bytes()).await;
                    }
                    let _ = s.shutdown().await;
                }
            });
        }
    });

    let host_dir = tempfile::tempdir().unwrap();
    let client_dir = tempfile::tempdir().unwrap();

    let (host_rec, host_sink) = EventRecorder::new();
    let (client_rec, client_sink) = EventRecorder::new();

    let host = EasyTierHelper::new(host_sink);
    let client = EasyTierHelper::new(client_sink);

    let net_name = format!("sl-e2e-{}", uuid::Uuid::new_v4().simple());
    let net_secret = "sl-e2e-super-secret-key-123456".to_string();

    // Start Host (DHCP enabled, listening on local TCP+UDP, no upstream peers).
    host.handle_command(Command {
        kind: "start".to_string(),
        network_name: net_name.clone(),
        network_secret: net_secret.clone(),
        peers: Some(vec![]),
        listeners: Some(vec![
            format!("tcp://127.0.0.1:{host_listen_port}"),
            format!("udp://127.0.0.1:{host_listen_port}"),
        ]),
        state_dir: host_dir.path().to_string_lossy().to_string(),
        hostname: "HomePC-sl-server".to_string(),
        base_port,
        hosting_enabled: Some(true),
        ..Default::default()
    })
    .await;

    // Wait for Host to obtain DHCP virtual IP and enter running phase.
    let host_state = host_rec
        .wait_for(Duration::from_secs(15), |ev| {
            ev.kind == "state"
                && ev.phase.as_deref() == Some("running")
                && ev.ip.as_deref().is_some_and(|ip| !ip.is_empty())
        })
        .await;
    let host_ip: Ipv4Addr = host_state.ip.as_deref().unwrap().parse().unwrap();

    // Start Client (DHCP enabled, connecting to Host's local listener).
    client
        .handle_command(Command {
            kind: "start".to_string(),
            network_name: net_name,
            network_secret: net_secret,
            peers: Some(vec![format!("tcp://127.0.0.1:{host_listen_port}")]),
            listeners: Some(vec![]),
            state_dir: client_dir.path().to_string_lossy().to_string(),
            hostname: "OfficeMac".to_string(),
            hosting_enabled: Some(false),
            ..Default::default()
        })
        .await;

    // Wait for Client to obtain a distinct DHCP virtual IP and establish real signaling connectivity.
    let client_state = client_rec
        .wait_for(Duration::from_secs(15), |ev| {
            ev.kind == "state"
                && ev.phase.as_deref() == Some("running")
                && ev.signaling_connected == Some(true)
                && ev.ip.as_deref().is_some_and(|ip| !ip.is_empty())
        })
        .await;
    assert_eq!(client_state.signaling_connected, Some(true));
    let client_ip: Ipv4Addr = client_state.ip.as_deref().unwrap().parse().unwrap();
    assert_ne!(
        host_ip, client_ip,
        "Host ({host_ip}) and Client ({client_ip}) must get distinct virtual IPs"
    );

    // Wait for Client's peer list to report Host as direct, SideLantern host, with discovered basePort!
    let host_ip_str = host_ip.to_string();
    let peers_ev = client_rec
        .wait_for(Duration::from_secs(20), |ev| {
            ev.kind == "peers"
                && ev.peers.as_ref().is_some_and(|list| {
                    list.iter().any(|p| {
                        p.ip == host_ip_str
                            && p.online
                            && p.side_lantern_host
                            && p.connection_mode == "direct"
                            && p.base_port == base_port
                    })
                })
        })
        .await;

    let discovered_peer = peers_ev
        .peers
        .as_ref()
        .unwrap()
        .iter()
        .find(|p| p.ip == host_ip_str)
        .unwrap();
    assert_eq!(discovered_peer.connection_mode, "direct");
    assert_eq!(discovered_peer.base_port, base_port);
    assert_eq!(discovered_peer.unique_id.as_deref(), Some(expected_unique_id));
    assert_eq!(discovered_peer.direct_ip_family, "ipv4");

    // Verify RTT is populated once peer heartbeat completes (poll briefly if initial 0us).
    let client_inst = client.instance().await.unwrap();
    let rtt_deadline = Instant::now() + Duration::from_secs(10);
    let mut got_rtt = discovered_peer.rtt_ms;
    while got_rtt.is_none() && Instant::now() < rtt_deadline {
        client
            .handle_command(Command {
                kind: "refresh_peers".to_string(),
                ..Default::default()
            })
            .await;
        tokio::time::sleep(Duration::from_millis(250)).await;
        let guard = client_rec.events.lock().unwrap();
        got_rtt = guard
            .iter()
            .rev()
            .filter(|e| e.kind == "peers")
            .find_map(|e| {
                e.peers
                    .as_ref()?
                    .iter()
                    .find(|p| p.ip == host_ip_str)?
                    .rtt_ms
            });
    }
    assert!(
        got_rtt.is_some_and(|ms| ms > 0),
        "expected positive rttMs for direct peer, got {got_rtt:?}"
    );

    // Direct 47980 discovery check (basePort + uniqueId)
    let queried_port = query_peer_base_port(&client_inst, host_ip, Duration::from_secs(3))
        .await
        .expect("47980 discovery query should succeed");
    assert_eq!(queried_port, base_port);
    let queried_info = query_peer_discovery(&client_inst, host_ip, Duration::from_secs(3))
        .await
        .expect("47980 discovery query_peer_discovery should succeed");
    assert_eq!(queried_info.base_port, base_port);
    assert_eq!(queried_info.unique_id.as_deref(), Some(expected_unique_id));

    // Verify wait_for_direct reports direct immediately.
    client
        .handle_command(Command {
            kind: "wait_for_direct".to_string(),
            request_id: "wd-1".to_string(),
            target_ip: host_ip_str.clone(),
            timeout_ms: 1500,
            ..Default::default()
        })
        .await;
    let wd_ev = client_rec
        .wait_for(Duration::from_secs(5), |ev| {
            ev.kind == "wait_direct_result" && ev.request_id.as_deref() == Some("wd-1")
        })
        .await;
    assert_eq!(wd_ev.connection_mode.as_deref(), Some("direct"));
    assert_eq!(wd_ev.direct_ip_family.as_deref(), Some("ipv4"));

    // Verify management port (base_port + 1) is REFUSED over the overlay!
    let mgmt_attempt = client_inst
        .data_plane_tcp_connect(
            SocketAddr::new(IpAddr::V4(host_ip), base_port + 1),
            Duration::from_secs(3),
        )
        .await;
    assert!(
        mgmt_attempt.is_err(),
        "management port {} MUST NEVER be exposed over EasyTier overlay",
        base_port + 1
    );

    // Client select_target -> returns 6 ephemeral loopback ports.
    client
        .handle_command(Command {
            kind: "select_target".to_string(),
            request_id: "sel-1".to_string(),
            target_ip: host_ip_str.clone(),
            base_port,
            ..Default::default()
        })
        .await;
    let sel_ev = client_rec
        .wait_for(Duration::from_secs(5), |ev| {
            ev.kind == "target_selected" && ev.request_id.as_deref() == Some("sel-1")
        })
        .await;
    let local_ports: LocalPorts = sel_ev.local_ports.expect("localPorts present");
    assert!(local_ports.http > 0 && local_ports.https > 0 && local_ports.rtsp > 0);
    assert!(local_ports.video > 0 && local_ports.control > 0 && local_ports.audio > 0);

    // 1) End-to-end TCP forwarding through select_target -> DataPlane -> Host -> mock HTTP server.
    {
        let mut tcp = TcpStream::connect((Ipv4Addr::LOCALHOST, local_ports.http))
            .await
            .unwrap();
        tcp.write_all(b"hello-easytier-tcp").await.unwrap();
        let mut resp = Vec::new();
        tcp.read_to_end(&mut resp).await.unwrap();
        assert_eq!(resp, b"echo:hello-easytier-tcp");
    }

    // 2) End-to-end bidirectional UDP forwarding through select_target -> DataPlane -> Host -> mock UDP server.
    {
        let c_udp = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        c_udp
            .send_to(b"video-frame-001", (Ipv4Addr::LOCALHOST, local_ports.video))
            .await
            .unwrap();
        let mut rbuf = [0u8; 256];
        let (rn, _) = tokio::time::timeout(Duration::from_secs(5), c_udp.recv_from(&mut rbuf))
            .await
            .expect("UDP reply timeout")
            .unwrap();
        assert_eq!(&rbuf[..rn], b"udp-ack:video-frame-001");
    }

    // 3) End-to-end Plaintext RTSP server_port= rewriting.
    {
        let mut rtsp = TcpStream::connect((Ipv4Addr::LOCALHOST, local_ports.rtsp))
            .await
            .unwrap();
        rtsp.write_all(b"PLAIN").await.unwrap();
        let mut resp = String::new();
        rtsp.read_to_string(&mut resp).await.unwrap();
        assert!(
            resp.contains(&format!("server_port={}", local_ports.video)),
            "expected rewritten server_port={} in {resp:?}",
            local_ports.video
        );
        assert!(
            !resp.contains(&format!("server_port={video_remote_port}")),
            "remote server_port leaked in {resp:?}"
        );
    }

    // 4) End-to-end AES-128-GCM Encrypted RTSP server_port= rewriting.
    client
        .handle_command(Command {
            kind: "set_target_rtsp_key".to_string(),
            request_id: "key-1".to_string(),
            ri_key_hex: rtsp_key_hex.to_string(),
            ..Default::default()
        })
        .await;
    let _ = client_rec
        .wait_for(Duration::from_secs(5), |ev| {
            ev.kind == "target_key_ready" && ev.request_id.as_deref() == Some("key-1")
        })
        .await;
    {
        let mut rtsp = TcpStream::connect((Ipv4Addr::LOCALHOST, local_ports.rtsp))
            .await
            .unwrap();
        rtsp.write_all(b"ENC").await.unwrap();
        let mut raw = Vec::new();
        rtsp.read_to_end(&mut raw).await.unwrap();
        let decrypted = unseal_rtsp_frame(&rtsp_key, &raw);
        assert!(
            decrypted.contains(&format!("server_port={}", local_ports.video)),
            "expected encrypted rewritten server_port={} in {decrypted:?}",
            local_ports.video
        );
    }

    // 5) Non-disruptive probe_host while select_target is active!
    client
        .handle_command(Command {
            kind: "probe_host".to_string(),
            request_id: "probe-1".to_string(),
            target_ip: host_ip_str.clone(),
            base_port,
            timeout_ms: 3000,
            ..Default::default()
        })
        .await;
    let probe_ev = client_rec
        .wait_for(Duration::from_secs(5), |ev| {
            ev.kind == "probe_result" && ev.request_id.as_deref() == Some("probe-1")
        })
        .await;
    assert_eq!(probe_ev.ok, Some(true), "probe_host failed: {probe_ev:?}");

    // Confirm select_target STILL works uninterrupted after probe_host!
    {
        let mut tcp = TcpStream::connect((Ipv4Addr::LOCALHOST, local_ports.http))
            .await
            .unwrap();
        tcp.write_all(b"still-alive-after-probe").await.unwrap();
        let mut resp = Vec::new();
        tcp.read_to_end(&mut resp).await.unwrap();
        assert_eq!(resp, b"echo:still-alive-after-probe");
    }

    // 6) Dynamic set_hosting(enabled: false) closes Host inbound listeners.
    host.handle_command(Command {
        kind: "set_hosting".to_string(),
        enabled: Some(false),
        ..Default::default()
    })
    .await;
    let _ = host_rec
        .wait_for(Duration::from_secs(5), |ev| {
            ev.kind == "state" && ev.hosting_enabled == Some(false)
        })
        .await;

    client
        .handle_command(Command {
            kind: "probe_host".to_string(),
            request_id: "probe-disabled".to_string(),
            target_ip: host_ip_str.clone(),
            base_port,
            timeout_ms: 1500,
            ..Default::default()
        })
        .await;
    let probe_off = client_rec
        .wait_for(Duration::from_secs(5), |ev| {
            ev.kind == "probe_result" && ev.request_id.as_deref() == Some("probe-disabled")
        })
        .await;
    assert_eq!(
        probe_off.ok,
        Some(false),
        "probe_host should fail when hosting is disabled"
    );

    // 7) Discovery collision basePort (47985 -> HTTPS 47980 == DISCOVERY_PORT) starts cleanly without binding discovery responder.
    host.handle_command(Command {
        kind: "set_hosting".to_string(),
        enabled: Some(true),
        base_port: 47985,
        ..Default::default()
    })
    .await;
    let collision_state = host_rec
        .wait_for(Duration::from_secs(5), |ev| {
            ev.kind == "state" && ev.hosting_enabled == Some(true) && ev.base_port == Some(47985)
        })
        .await;
    assert_eq!(collision_state.phase.as_deref(), Some("running"));
    assert_eq!(DISCOVERY_PORT, 47980);

    // Clean shutdown
    client
        .handle_command(Command {
            kind: "clear_target".to_string(),
            ..Default::default()
        })
        .await;
    assert!(
        client
            .handle_command(Command {
                kind: "stop".to_string(),
                ..Default::default()
            })
            .await
    );
    assert!(
        host.handle_command(Command {
            kind: "stop".to_string(),
            ..Default::default()
        })
        .await
    );

    http_srv.abort();
    mgmt_srv.abort();
    udp_srv.abort();
    rtsp_srv.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn inbound_udp_concurrent_reply_sessions_do_not_deadlock() {
    let base_port = find_free_base_port();
    let host_listen_port = reserve_free_tcp_port();

    // Local UDP burst responder on base_port + 9: each received packet triggers 4 reply datagrams
    // to exercise concurrent send_to pressure across multiple inbound UDP reply sessions sharing
    // one DataPlaneUdpSocket on the Host.
    let udp_sock = UdpSocket::bind((Ipv4Addr::LOCALHOST, base_port + 9))
        .await
        .unwrap();
    let udp_srv = tokio::spawn(async move {
        let mut buf = [0u8; 2048];
        let mut reply = vec![0u8; 1024];
        loop {
            let Ok((n, src)) = udp_sock.recv_from(&mut buf).await else {
                break;
            };
            if n < 2 {
                continue;
            }
            for burst_idx in 0u8..4 {
                reply[0] = buf[0];
                reply[1] = buf[1];
                reply[2] = burst_idx;
                let _ = udp_sock.send_to(&reply, src).await;
            }
        }
    });

    let host_dir = tempfile::tempdir().unwrap();
    let client_dir = tempfile::tempdir().unwrap();
    let (host_rec, host_sink) = EventRecorder::new();
    let (client_rec, client_sink) = EventRecorder::new();

    let host = EasyTierHelper::new(host_sink);
    let client = EasyTierHelper::new(client_sink);

    let net_name = format!("sl-udp-conc-{}", uuid::Uuid::new_v4().simple());
    let net_secret = "sl-udp-conc-secret-0123456789ab".to_string();

    host.handle_command(Command {
        kind: "start".to_string(),
        network_name: net_name.clone(),
        network_secret: net_secret.clone(),
        peers: Some(vec![]),
        listeners: Some(vec![
            format!("tcp://127.0.0.1:{host_listen_port}"),
            format!("udp://127.0.0.1:{host_listen_port}"),
        ]),
        state_dir: host_dir.path().to_string_lossy().to_string(),
        hostname: "UdpHost-sl-server".to_string(),
        base_port,
        hosting_enabled: Some(true),
        ..Default::default()
    })
    .await;

    let host_state = host_rec
        .wait_for(Duration::from_secs(15), |ev| {
            ev.kind == "state"
                && ev.phase.as_deref() == Some("running")
                && ev.ip.as_deref().is_some_and(|ip| !ip.is_empty())
        })
        .await;
    let host_ip = host_state.ip.unwrap();

    client
        .handle_command(Command {
            kind: "start".to_string(),
            network_name: net_name,
            network_secret: net_secret,
            peers: Some(vec![format!("tcp://127.0.0.1:{host_listen_port}")]),
            listeners: Some(vec![]),
            state_dir: client_dir.path().to_string_lossy().to_string(),
            hostname: "UdpClient".to_string(),
            hosting_enabled: Some(false),
            ..Default::default()
        })
        .await;

    let _ = client_rec
        .wait_for(Duration::from_secs(15), |ev| {
            ev.kind == "peers"
                && ev.peers.as_ref().is_some_and(|list| {
                    list.iter()
                        .any(|p| p.ip == host_ip && p.online && p.connection_mode == "direct")
                })
        })
        .await;

    client
        .handle_command(Command {
            kind: "select_target".to_string(),
            request_id: "sel-udp-conc".to_string(),
            target_ip: host_ip,
            base_port,
            ..Default::default()
        })
        .await;
    let sel_ev = client_rec
        .wait_for(Duration::from_secs(5), |ev| {
            ev.kind == "target_selected" && ev.request_id.as_deref() == Some("sel-udp-conc")
        })
        .await;
    let video_port = sel_ev.local_ports.expect("localPorts present").video;

    // Launch 6 concurrent client UDP sockets simultaneously hitting the Host's single shared
    // DataPlaneUdpSocket for base_port + 9. Every session must receive >= 16 replies without any
    // task hanging on a lost smoltcp send waker.
    const SESSION_COUNT: u8 = 6;
    const TARGET_REPLIES_PER_SESSION: usize = 16;

    let mut handles = Vec::with_capacity(SESSION_COUNT as usize);
    for sess_id in 0..SESSION_COUNT {
        handles.push(tokio::spawn(async move {
            let sock = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let mut rbuf = [0u8; 2048];
            let mut received = 0usize;
            let mut seq = 0u8;
            let deadline = Instant::now() + Duration::from_secs(10);

            while received < TARGET_REPLIES_PER_SESSION && Instant::now() < deadline {
                let mut pkt = [0u8; 64];
                pkt[0] = sess_id;
                pkt[1] = seq;
                seq = seq.wrapping_add(1);
                sock.send_to(&pkt, (Ipv4Addr::LOCALHOST, video_port))
                    .await
                    .unwrap();

                // Drain available replies briefly before sending the next burst.
                let drain_until = Instant::now() + Duration::from_millis(60);
                while received < TARGET_REPLIES_PER_SESSION {
                    let rem = drain_until.saturating_duration_since(Instant::now());
                    if rem.is_zero() {
                        break;
                    }
                    match tokio::time::timeout(rem, sock.recv_from(&mut rbuf)).await {
                        Ok(Ok((rn, _))) if rn >= 3 && rbuf[0] == sess_id => {
                            received += 1;
                        }
                        _ => break,
                    }
                }
            }
            (sess_id, received)
        }));
    }

    for handle in handles {
        let (sess_id, received) = tokio::time::timeout(Duration::from_secs(12), handle)
            .await
            .expect("concurrent UDP session task timed out (possible smoltcp send_to deadlock)")
            .unwrap();
        assert!(
            received >= TARGET_REPLIES_PER_SESSION,
            "session {sess_id} only received {received}/{TARGET_REPLIES_PER_SESSION} replies"
        );
    }

    // Shutdown must also complete promptly without stalled send_to tasks.
    tokio::time::timeout(Duration::from_secs(5), client.stop())
        .await
        .expect("client stop timed out");
    tokio::time::timeout(Duration::from_secs(5), host.stop())
        .await
        .expect("host stop timed out");
    udp_srv.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn unreachable_peer_never_reports_running_and_real_listener_transitions_to_running() {
    let unused_port = reserve_free_tcp_port();
    let host_listen_port = reserve_free_tcp_port();
    let client_dir = tempfile::tempdir().unwrap();
    let host_dir = tempfile::tempdir().unwrap();

    let (client_rec, client_sink) = EventRecorder::new();
    let (host_rec, host_sink) = EventRecorder::new();

    // Use a 2-second unreachable diagnostic threshold so this E2E test stays fast while still
    // exercising the real EasyTier NativeCoreInstance DHCP + PeerConnector retry loop.
    let client = EasyTierHelper::with_unreachable_threshold(client_sink, Duration::from_secs(2));
    let host = EasyTierHelper::new(host_sink);

    let net_name = format!("sl-unreach-{}", uuid::Uuid::new_v4().simple());
    let net_secret = "sl-unreach-secret-0123456789abcdef".to_string();

    // 1) Start client pointing at an unreachable localhost port.
    client
        .handle_command(Command {
            kind: "start".to_string(),
            network_name: net_name.clone(),
            network_secret: net_secret.clone(),
            peers: Some(vec![format!("tcp://127.0.0.1:{unused_port}")]),
            listeners: Some(vec![]),
            state_dir: client_dir.path().to_string_lossy().to_string(),
            hostname: "IsolatedClient".to_string(),
            hosting_enabled: Some(false),
            ..Default::default()
        })
        .await;

    // Wait for DHCP to assign a local virtual IP AND the unreachable diagnostic message to appear.
    let unreach_ev = client_rec
        .wait_for(Duration::from_secs(10), |ev| {
            ev.kind == "state"
                && ev.phase.as_deref() == Some("starting")
                && ev.signaling_connected == Some(false)
                && ev.ip.as_deref().is_some_and(|ip| !ip.is_empty())
                && ev
                    .message
                    .as_deref()
                    .is_some_and(|m| m.contains("Unable to reach configured EasyTier node"))
        })
        .await;
    assert_eq!(unreach_ev.phase.as_deref(), Some("starting"));
    assert_eq!(unreach_ev.signaling_connected, Some(false));
    assert_eq!(unreach_ev.connection_mode.as_deref(), Some("idle"));

    // Confirm phase NEVER became "running" at any point while pointing at the unreachable peer.
    {
        let recorded = client_rec.events.lock().unwrap();
        assert!(
            !recorded
                .iter()
                .any(|ev| ev.kind == "state" && ev.phase.as_deref() == Some("running")),
            "client against unreachable peer MUST NEVER emit phase=running; events: {recorded:#?}"
        );
    }

    // 2) Start a real EasyTier listener Host, then connect the client to it.
    host.handle_command(Command {
        kind: "start".to_string(),
        network_name: net_name.clone(),
        network_secret: net_secret.clone(),
        peers: Some(vec![]),
        listeners: Some(vec![format!("tcp://127.0.0.1:{host_listen_port}")]),
        state_dir: host_dir.path().to_string_lossy().to_string(),
        hostname: "RealHub-sl-server".to_string(),
        hosting_enabled: Some(false),
        ..Default::default()
    })
    .await;
    let _ = host_rec
        .wait_for(Duration::from_secs(15), |ev| {
            ev.kind == "state"
                && ev.phase.as_deref() == Some("running")
                && ev.ip.as_deref().is_some_and(|ip| !ip.is_empty())
        })
        .await;

    client
        .handle_command(Command {
            kind: "start".to_string(),
            network_name: net_name.clone(),
            network_secret: net_secret.clone(),
            peers: Some(vec![format!("tcp://127.0.0.1:{host_listen_port}")]),
            listeners: Some(vec![]),
            state_dir: client_dir.path().to_string_lossy().to_string(),
            hostname: "IsolatedClient".to_string(),
            hosting_enabled: Some(false),
            ..Default::default()
        })
        .await;

    // Client MUST transition cleanly to phase="running" with signalingConnected=true and no error message.
    let running_ev = client_rec
        .wait_for(Duration::from_secs(15), |ev| {
            ev.kind == "state"
                && ev.phase.as_deref() == Some("running")
                && ev.signaling_connected == Some(true)
                && ev.message.is_none()
        })
        .await;
    assert_eq!(running_ev.phase.as_deref(), Some("running"));
    assert_eq!(running_ev.signaling_connected, Some(true));
    assert_eq!(running_ev.message, None);

    // 3) Stop the signaling Host -> Client MUST drop out of "running" into "reconnecting"
    //    with signalingConnected=false (stale OSPF routes must NOT keep phase="running").
    tokio::time::timeout(Duration::from_secs(5), host.stop())
        .await
        .expect("host stop timed out");

    let reconnecting_ev = client_rec
        .wait_for(Duration::from_secs(15), |ev| {
            ev.kind == "state"
                && ev.phase.as_deref() == Some("reconnecting")
                && ev.signaling_connected == Some(false)
        })
        .await;
    assert_eq!(reconnecting_ev.phase.as_deref(), Some("reconnecting"));
    assert_eq!(reconnecting_ev.signaling_connected, Some(false));

    // 4) Restart the signaling Host on the same port -> Client MUST recover to phase="running".
    let before_recover_len = client_rec.events.lock().unwrap().len();
    host.handle_command(Command {
        kind: "start".to_string(),
        network_name: net_name,
        network_secret: net_secret,
        peers: Some(vec![]),
        listeners: Some(vec![format!("tcp://127.0.0.1:{host_listen_port}")]),
        state_dir: host_dir.path().to_string_lossy().to_string(),
        hostname: "RealHub-sl-server".to_string(),
        hosting_enabled: Some(false),
        ..Default::default()
    })
    .await;

    let recover_deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let recovered = {
            let guard = client_rec.events.lock().unwrap();
            guard[before_recover_len..].iter().any(|ev| {
                ev.kind == "state"
                    && ev.phase.as_deref() == Some("running")
                    && ev.signaling_connected == Some(true)
                    && ev.message.is_none()
            })
        };
        if recovered {
            break;
        }
        assert!(
            Instant::now() < recover_deadline,
            "client did not recover from reconnecting -> running; events: {:#?}",
            &client_rec.events.lock().unwrap()[before_recover_len..]
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    tokio::time::timeout(Duration::from_secs(5), client.stop())
        .await
        .expect("client stop timed out");
    tokio::time::timeout(Duration::from_secs(5), host.stop())
        .await
        .expect("host stop timed out");
}
