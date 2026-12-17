use std::collections::HashSet;
use std::net::{IpAddr, SocketAddr};

use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use url::Url;

/// Default GameStream HTTP base port.
pub const DEFAULT_BASE_PORT: u16 = 47989;
/// Minimum allowed GameStream base port (`base - 5 >= 1024`).
pub const MIN_BASE_PORT: u16 = 1029;
/// Maximum allowed GameStream base port (`base + 21 <= 65535`).
pub const MAX_BASE_PORT: u16 = 65514;
/// Overlay-only read-only TCP port advertising the host's configured `basePort` & `uniqueId`.
pub const DISCOVERY_PORT: u16 = 47980;
/// Maximum allowed `wait_for_direct` timeout in milliseconds.
pub const MAX_WAIT_DIRECT_TIMEOUT_MS: u64 = 3000;
/// Maximum allowed `networkName` length (aligned with desktop `sl-et://v1/...` token spec).
pub const MAX_NETWORK_NAME_LEN: usize = 64;
/// Maximum allowed `networkSecret` length (aligned with desktop `sl-et://v1/...` token spec).
pub const MAX_NETWORK_SECRET_LEN: usize = 128;

const ALLOWED_PEER_SCHEMES: &[&str] = &["tcp", "udp"];

/// Strict 6-port GameStream whitelist derived from a `basePort`.
/// Management port (`basePort + 1`) is intentionally never included.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PortSpec {
    /// `[https (base-5), http (base), rtsp (base+21)]`
    pub tcp: [u16; 3],
    /// `[video (base+9), control (base+10), audio (base+11)]`
    pub udp: [u16; 3],
}

impl PortSpec {
    pub fn contains_tcp(&self, port: u16) -> bool {
        self.tcp.contains(&port)
    }

    pub fn contains_udp(&self, port: u16) -> bool {
        self.udp.contains(&port)
    }

    pub fn contains_any(&self, port: u16) -> bool {
        self.contains_tcp(port) || self.contains_udp(port)
    }
}

/// Computes the strict 6-port GameStream whitelist for `base_port`.
/// Management port (`base_port + 1`) is never exposed.
pub fn allowed_ports(base_port: u16) -> Result<PortSpec> {
    if !(MIN_BASE_PORT..=MAX_BASE_PORT).contains(&base_port) {
        bail!(
            "basePort {} out of valid range [{}, {}]",
            base_port,
            MIN_BASE_PORT,
            MAX_BASE_PORT
        );
    }
    Ok(PortSpec {
        tcp: [base_port - 5, base_port, base_port + 21],
        udp: [base_port + 9, base_port + 10, base_port + 11],
    })
}

/// Reports whether a peer hostname matches SideLantern host/desktop naming conventions.
pub fn is_sidelantern_hostname(hostname: &str) -> bool {
    let lower = hostname.trim().to_ascii_lowercase();
    lower.ends_with("-sl-server") || lower.ends_with("-sl-desktop")
}

/// Normalizes a mobile device name into a clean RFC-1123 machine label (max 63 chars).
pub fn sanitize_hostname(raw: &str) -> String {
    let lower = raw.trim().to_ascii_lowercase();
    let mut out = String::with_capacity(lower.len().min(63));
    let mut last_hyphen = false;
    for ch in lower.chars() {
        let is_alnum = ch.is_ascii_lowercase() || ch.is_ascii_digit();
        if is_alnum {
            out.push(ch);
            last_hyphen = false;
        } else if !last_hyphen && !out.is_empty() {
            out.push('-');
            last_hyphen = true;
        }
        if out.len() >= 63 {
            break;
        }
    }
    let cleaned = out.trim_matches('-');
    if cleaned.is_empty() {
        "sidelantern-mobile".to_string()
    } else {
        cleaned.to_string()
    }
}

/// Extracts `"ipv4"` or `"ipv6"` from a raw socket address (`ip:port`), plain IP, or URL (`udp://ip:port`).
/// Unmaps IPv4-mapped IPv6 addresses to `"ipv4"`. Returns `""` if unparseable.
pub fn direct_addr_ip_family(raw: &str) -> &'static str {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return "";
    }
    if let Ok(sock) = trimmed.parse::<SocketAddr>() {
        return ip_family(sock.ip());
    }
    if let Ok(ip) = trimmed.parse::<IpAddr>() {
        return ip_family(ip);
    }
    if let Ok(url) = Url::parse(trimmed)
        && let Some(host) = url.host_str()
    {
        let unwrapped = host.trim_start_matches('[').trim_end_matches(']');
        if let Ok(ip) = unwrapped.parse::<IpAddr>() {
            return ip_family(ip);
        }
    }
    ""
}

fn ip_family(ip: IpAddr) -> &'static str {
    match ip {
        IpAddr::V4(_) => "ipv4",
        IpAddr::V6(v6) => {
            if v6.to_ipv4_mapped().is_some() {
                "ipv4"
            } else {
                "ipv6"
            }
        }
    }
}

/// Validates a credential field (`networkName` or `networkSecret`).
pub fn validate_credential_field(raw: &str, label: &str, max_len: usize) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("{label} is required");
    }
    if trimmed.len() > max_len {
        bail!("{label} exceeds maximum length of {max_len} characters");
    }
    if trimmed.bytes().any(|b| b < 0x20 || b == 0x7f) {
        bail!("{label} contains invalid control characters");
    }
    Ok(trimmed.to_string())
}

/// Validates BYO Node signaling peer URLs (`tcp://` or `udp://` with valid host and port `1..=65535`;
/// bracketed IPv6 literals are supported). Rejects empty lists.
pub fn validate_peer_urls(raw_peers: &[String]) -> Result<Vec<Url>> {
    let mut seen = HashSet::new();
    let mut parsed = Vec::new();
    for raw in raw_peers {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let uri =
            Url::parse(trimmed).with_context(|| format!("invalid peer URL {trimmed:?}"))?;
        if !ALLOWED_PEER_SCHEMES.contains(&uri.scheme()) {
            bail!(
                "unsupported peer URL protocol {:?} in {trimmed:?} (only tcp:// and udp:// are supported)",
                uri.scheme()
            );
        }
        let Some(host) = uri.host_str() else {
            bail!("peer URL {trimmed:?} is missing a host");
        };
        if host.is_empty() {
            bail!("peer URL {trimmed:?} is missing a host");
        }
        if uri.port().is_none_or(|p| p == 0) {
            bail!("peer URL {trimmed:?} is missing a valid port (1..65535)");
        }
        let key = uri.as_str().to_string();
        if seen.insert(key) {
            parsed.push(uri);
        }
    }
    if parsed.is_empty() {
        bail!(
            "at least one signaling peer URL is required (e.g., tcp://host:11010 or udp://host:11010)"
        );
    }
    Ok(parsed)
}

/// JSON configuration accepted by `MobileEngine::start` / `sl_et_start` / `nativeStart`.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StartConfig {
    #[serde(default)]
    pub network_name: String,
    #[serde(default)]
    pub network_secret: String,
    #[serde(default)]
    pub peers: Vec<String>,
    #[serde(default)]
    pub hostname: String,
    /// Optional static overlay IPv4 CIDR (e.g., `"10.126.126.4/24"`). If omitted/empty, EasyTier DHCP is used.
    #[serde(default)]
    pub ipv4: Option<String>,
}

/// Peer descriptor embedded in `MobileState.peers`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobilePeer {
    pub id: String,
    pub hostname: String,
    pub ip: String,
    pub os: String,
    pub online: bool,
    pub is_side_lantern: bool,
    pub base_port: u16,
    pub has_discovered_base_port: bool,
    pub unique_id: String,
    pub connection_mode: String,
    pub direct_ip_family: String,
    pub relay: String,
    pub rtt_ms: u32,
}

/// Orders SideLantern hosts first, then online peers, then lexicographically by hostname and id.
pub fn sort_peers(peers: &mut [MobilePeer]) {
    peers.sort_by(|a, b| {
        b.is_side_lantern
            .cmp(&a.is_side_lantern)
            .then_with(|| b.online.cmp(&a.online))
            .then_with(|| {
                a.hostname
                    .to_ascii_lowercase()
                    .cmp(&b.hostname.to_ascii_lowercase())
            })
            .then_with(|| a.id.cmp(&b.id))
    });
}

/// Normalized JSON state snapshot emitted to iOS & Android callers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileState {
    pub phase: String,
    pub signaling_connected: bool,
    pub ip: String,
    pub cidr: String,
    pub hostname: String,
    pub connection_mode: String,
    pub direct_ip_family: String,
    pub relay: String,
    pub target_ip: String,
    pub target_base_port: u16,
    pub error: String,
    pub peers: Vec<MobilePeer>,
}

impl MobileState {
    pub fn stopped(hostname: impl Into<String>) -> Self {
        Self {
            phase: "stopped".to_string(),
            signaling_connected: false,
            ip: String::new(),
            cidr: String::new(),
            hostname: hostname.into(),
            connection_mode: "idle".to_string(),
            direct_ip_family: String::new(),
            relay: String::new(),
            target_ip: String::new(),
            target_base_port: 0,
            error: String::new(),
            peers: Vec::new(),
        }
    }

    pub fn starting(hostname: impl Into<String>) -> Self {
        Self {
            phase: "starting".to_string(),
            ..Self::stopped(hostname)
        }
    }

    pub fn error(hostname: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            phase: "error".to_string(),
            error: message.into(),
            ..Self::stopped(hostname)
        }
    }

    pub fn to_json_string(&self) -> String {
        serde_json::to_string(self).unwrap_or_else(|_| {
            r#"{"phase":"error","signalingConnected":false,"ip":"","cidr":"","hostname":"","connectionMode":"idle","directIpFamily":"","relay":"","targetIp":"","targetBasePort":0,"error":"marshal state failed","peers":[]}"#.to_string()
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allowed_ports_enforces_strict_6_port_whitelist_and_excludes_management_port() {
        let spec = allowed_ports(DEFAULT_BASE_PORT).expect("default base port valid");
        assert_eq!(spec.tcp, [47984, 47989, 48010]);
        assert_eq!(spec.udp, [47998, 47999, 48000]);
        assert!(!spec.contains_any(DEFAULT_BASE_PORT + 1));

        assert!(allowed_ports(MIN_BASE_PORT - 1).is_err());
        assert!(allowed_ports(MAX_BASE_PORT + 1).is_err());
        let min_spec = allowed_ports(MIN_BASE_PORT).unwrap();
        assert_eq!(min_spec.tcp[0], 1024);
        assert!(!min_spec.contains_any(MIN_BASE_PORT + 1));
        let max_spec = allowed_ports(MAX_BASE_PORT).unwrap();
        assert_eq!(max_spec.tcp[2], 65535);
        assert!(!max_spec.contains_any(MAX_BASE_PORT + 1));
    }

    #[test]
    fn validate_peer_urls_supports_tcp_udp_ipv6_and_rejects_invalid() {
        let ok = validate_peer_urls(&[
            "tcp://node.example.com:11010".to_string(),
            "udp://[240e:1234::1]:11010".to_string(),
            "tcp://node.example.com:11010".to_string(), // duplicate deduplicated
        ])
        .unwrap();
        assert_eq!(ok.len(), 2);
        assert_eq!(ok[0].as_str(), "tcp://node.example.com:11010");
        assert_eq!(ok[1].as_str(), "udp://[240e:1234::1]:11010");

        assert!(validate_peer_urls(&[]).is_err());
        assert!(validate_peer_urls(&["   ".to_string()]).is_err());
        for bad in [
            "quic://relay.example.com:11012",
            "ws://relay.example.com:11011",
            "wss://relay.example.com:11011",
            "http://relay.example.com:11010",
            "https://relay.example.com:11010",
            "tcp://:11010",
            "tcp://relay.example.com",
            "tcp://relay.example.com:0",
            "tcp://[bad-ipv6]:11010",
        ] {
            assert!(
                validate_peer_urls(&[bad.to_string()]).is_err(),
                "expected error for {bad}"
            );
        }
    }

    #[test]
    fn mobile_state_json_matches_expected_schema_keys() {
        let state = MobileState {
            phase: "running".to_string(),
            signaling_connected: true,
            ip: "10.126.126.4".to_string(),
            cidr: "10.126.126.0/24".to_string(),
            hostname: "iphone-sl-mobile".to_string(),
            connection_mode: "direct".to_string(),
            direct_ip_family: "ipv6".to_string(),
            relay: String::new(),
            target_ip: "10.126.126.2".to_string(),
            target_base_port: 47989,
            error: String::new(),
            peers: vec![MobilePeer {
                id: "12345".to_string(),
                hostname: "HomePC-sl-server".to_string(),
                ip: "10.126.126.2".to_string(),
                os: String::new(),
                online: true,
                is_side_lantern: true,
                base_port: 47989,
                has_discovered_base_port: true,
                unique_id: "HOST-UID-1".to_string(),
                connection_mode: "direct".to_string(),
                direct_ip_family: "ipv6".to_string(),
                relay: String::new(),
                rtt_ms: 8,
            }],
        };

        let val: serde_json::Value = serde_json::from_str(&state.to_json_string()).unwrap();
        assert_eq!(val["phase"], "running");
        assert_eq!(val["signalingConnected"], true);
        assert_eq!(val["ip"], "10.126.126.4");
        assert_eq!(val["cidr"], "10.126.126.0/24");
        assert_eq!(val["hostname"], "iphone-sl-mobile");
        assert_eq!(val["connectionMode"], "direct");
        assert_eq!(val["directIpFamily"], "ipv6");
        assert_eq!(val["relay"], "");
        assert_eq!(val["targetIp"], "10.126.126.2");
        assert_eq!(val["targetBasePort"], 47989);
        assert_eq!(val["error"], "");
        assert_eq!(val["peers"][0]["isSideLantern"], true);
        assert_eq!(val["peers"][0]["hasDiscoveredBasePort"], true);
        assert_eq!(val["peers"][0]["uniqueId"], "HOST-UID-1");
        assert_eq!(val["peers"][0]["rttMs"], 8);
    }

    #[test]
    fn sanitize_hostname_and_direct_family_work() {
        assert_eq!(sanitize_hostname("iPhone 16 Pro!"), "iphone-16-pro");
        assert_eq!(sanitize_hostname("---"), "sidelantern-mobile");
        assert_eq!(direct_addr_ip_family("udp://1.2.3.4:11010"), "ipv4");
        assert_eq!(direct_addr_ip_family("tcp://[2001:db8::1]:11010"), "ipv6");
        assert_eq!(direct_addr_ip_family("[::ffff:10.0.0.1]:11010"), "ipv4");
        assert!(is_sidelantern_hostname("HomePC-sl-server"));
        assert!(is_sidelantern_hostname("MacBook-sl-desktop"));
        assert!(!is_sidelantern_hostname("iPhone-sl-mobile"));
    }
}
