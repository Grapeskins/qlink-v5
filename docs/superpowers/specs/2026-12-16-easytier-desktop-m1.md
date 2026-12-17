# SideLantern EasyTier Desktop M1 Design Spec

- **Date**: 2026-12-16
- **Status**: M1 Implementation (Pure-Userspace Rust Helper + Desktop Dual-Role Foundation)
- **Scope**: Native helper (`desktop/native/easytier/`), Desktop `EasyTierProvider` & Electron UI (`desktop/`), macOS + Windows
- **Related Specs**:
  - `docs/superpowers/specs/2026-12-15-pluggable-networking-architecture.md`
  - `docs/superpowers/specs/2026-12-14-custom-host-port.md`

---

## 1. Motivation & M1 Scope

SideLantern's pluggable networking architecture decouples remote streaming from any single overlay backend. **EasyTier Desktop M1** adds EasyTier as a first-class, zero-account, ¥0-server-cost `MeshProvider` (`id: "easytier"`) on macOS and Windows desktop apps, supporting both Host and Client roles:

- **Zero TUN / Zero VPN / Zero Admin Privileges**: Runs entirely in userspace via a dedicated Rust helper binary (`side-lantern-easytier`) using EasyTier's embedded `smoltcp` DataPlane (`no_tun = true`). No kernel TUN driver, no macOS NetworkExtension, no Windows Wintun/admin prompt, and no OS routing table mutations.
- **BYO Node (自带节点) & ¥0 Server Cost**: Ships with **no hardcoded third-party public servers** and requires no SideLantern-hosted cloud relay (¥0 infrastructure cost & Mainland China compliance). Users supply their own signaling/relay node URLs (lightweight VPS, public IPv4, or direct IPv6 literal such as `tcp://[240e:...]:11010` / `udp://[240e:...]:11010`) for peer discovery, NAT hole punching, and fallback relay.
- **Dual-Role Desktop Support (macOS + Windows)**:
  - **Host role**: Exposes ONLY SideLantern's strict 6-port GameStream whitelist + read-only `47980` discovery port on the node's virtual IP, forwarding to `127.0.0.1:<port>`.
  - **Client role**: Binds 6 ephemeral `127.0.0.1` loopback listeners/sockets targeting a remote EasyTier peer, with plaintext and AES-128-GCM (`rtspenc://`) RTSP `server_port=` rewriting so a dual-role machine hosting locally on `47989` can simultaneously stream from a remote host.
- **Cross-Network Invite Token (`sl-et://v1/...`)**: Encodes network credentials together with the configured node address list (`p`), allowing a remote device (e.g., office macOS) to join a home PC's EasyTier virtual network out-of-the-box without manual node re-entry or a third-party OAuth account.
- **Real Signaling / Peer Connectivity Gating**: The helper NEVER reports `phase: "running"` merely because local DHCP assigned a virtual IP. When signaling peers are configured, `phase: "running"` (`signalingConnected: true`) is emitted ONLY once both a virtual IPv4 and at least one non-closed remote peer/signaling connection or remote route exist; unreachable nodes remain in `starting` / `reconnecting` (`signalingConnected: false`) and surface a diagnostic message after a ~6s threshold.
- **Coexistence with Tailscale**: `EasyTierProvider` plugs into `NetworkRouter` alongside `TailscaleProvider`. `LAN > MESH_DIRECT (lowest RTT) > MESH_RELAY (highest relayPreferenceRank) > WAN`. EasyTier `MESH_DIRECT` always beats Tailscale `MESH_RELAY`, while Tailscale's managed DERP (`relayPreferenceRank: 100`) takes precedence over EasyTier's relay (`relayPreferenceRank: 50`) when both are relayed.

### Out of Scope for M1

- Mobile (`iOS` / `Android`) EasyTier providers (deferred to M2).
- Custom self-hosted relay deployment UI or credential/RBAC management UI.
- OS-level TUN / subnet routing / MagicDNS / exit-node features.

---

## 2. Architecture & Process Boundary

```text
┌─────────────────────────────────────────────────────────────────────────┐
│ Electron Main Process (desktop/lib/providers/easytier-provider.cjs)     │
│ - Manages invite token / credentials in userData                        │
│ - Spawns side-lantern-easytier child process                            │
│ - Speaks NDJSON over stdin/stdout (logs on stderr)                      │
│ - Registers EasyTier overlay IP/CIDR via POST /api/remote-access        │
└───────────────────────────────┬─────────────────────────────────────────┘
                                │ NDJSON (stdin commands / stdout events)
┌───────────────────────────────▼─────────────────────────────────────────┐
│ side-lantern-easytier (desktop/native/easytier/, pure userspace Rust)   │
│                                                                         │
│  ┌──────────────────────┐        ┌────────────────────────────────────┐ │
│  │ EasyTier CoreInstance│        │ Inbound Host Forwarder (6+1 ports) │ │
│  │ - no_tun = true      │◄──────►│ - DataPlaneTcpListener:            │ │
│  │ - DHCP IPv4          │        │   P-5, P, P+21, 47980 (discovery)  │ │
│  │ - AES-GCM            │        │ - DataPlaneUdpSocket:              │ │
│  │ - UDP+TCP hole punch │        │   P+9, P+10, P+11 -> 127.0.0.1     │ │
│  │ - UPnP + IPv6 punch  │        └────────────────────────────────────┘ │
│  │ - NO KCP/QUIC proxy  │                                               │
│  │ - NO TUN/WG/SOCKS5   │        ┌────────────────────────────────────┐ │
│  └──────────┬───────────┘        │ Outbound Client Forwarder (6 ports)│ │
│             │                    │ - Ephemeral 127.0.0.1 TCP/UDP      │ │
│             └───────────────────►│ - RTSP server_port= rewriter       │ │
│               smoltcp DataPlane  │   (plaintext + AES-128-GCM)        │ │
│                                  │ - Non-disruptive probe_host        │ │
│                                  │ - 47980 peer basePort discovery    │ │
│                                  └────────────────────────────────────┘ │
└─────────────────────────────────────────────────────────────────────────┘
```

---

## 3. NDJSON Stdin/Stdout Protocol

The helper reads one JSON object per line from `stdin` and writes one JSON object per line to `stdout`. Diagnostic logs go strictly to `stderr`. All field names use `camelCase` to stay 1:1 aligned with `side-lantern-tsnet` and `desktop/lib/`.

### 3.1 Commands (`stdin` -> helper)

Each command identifies its action via `"type"` (or fallback `"cmd"`):

| Command | Fields | Behavior |
|---|---|---|
| `start` | `networkName` (string, required), `networkSecret` (string, required), `peers?` (`string[]`, `tcp://` or `udp://` signaling URLs supporting IPv4, domain, and bracketed IPv6 e.g. `tcp://[240e:...]:11010`; **required** unless explicit non-empty `listeners` are provided for pure-listener hub mode), `hostname?` (string), `basePort?` (int, default `47989`, range `1029..=65514`), `hostingEnabled?` (bool, default `true`), `stateDir?` (string), `ipv4?` (string, optional static CIDR e.g. `"10.126.126.1/24"`), `listeners?` (`string[]`, optional explicit underlay listener URLs; defaults to ephemeral `udp://0.0.0.0:0`, `tcp://0.0.0.0:0`) | Stops any running instance, validates inputs (rejecting empty `peers` when no explicit `listeners` are supplied), persists/loads stable instance UUID in `stateDir` (if provided), starts EasyTier `CoreInstance`, emits `state` (`starting` -> `running` once virtual IPv4 + real signaling connectivity are established, or `reconnecting` if connectivity drops), binds inbound host forwarders when `hostingEnabled` and virtual IPv4 is ready, and begins peer polling & `47980` discovery. |
| `stop` | *(none)* | Tears down outbound target, inbound host forwarders, background tasks, and EasyTier `CoreInstance`; emits `state` (`phase: "stopped"`), then exits cleanly. |
| `set_hosting` | `enabled` (bool, or fallback `hostingEnabled`), `basePort?` (int, `1029..=65514`) | Dynamically starts, rebinds, or stops inbound host forwarders on the EasyTier DataPlane without restarting the overlay node. Emits updated `state`. |
| `refresh_peers` | *(none)* | Forces immediate peer/route snapshot emission (`peers` event) and bypasses `47980` discovery cooldown for online SideLantern peers. |
| `probe_host` | `requestId` (string), `targetIp` (string), `basePort?` (int, default `47989`), `timeoutMs?` (int, default `3000`, clamped `[200, 30000]`) | Non-disruptive TCP connect over DataPlane to `targetIp:basePort` (falling back to `targetIp:(basePort-5)` only if explicitly requested via port; primary check dials `basePort`). NEVER clears or steals the active `select_target` forwarder. Emits `probe_result`. |
| `warmup_peers` *(alias: `warmup`)* | `targetIps?` (`string[]`), `targetIp?` (string) | Triggers non-blocking peer refresh, fast status polling burst, and lightweight overlay probe to nudge NAT hole punching and quickly report direct upgrades. |
| `wait_for_direct` *(alias: `wait_direct`)* | `requestId` (string), `targetIp` (string), `timeoutMs?` (int, clamped `[0, 3000]`) | Bounded pre-launch wait polling route/peer state until `connectionMode == "direct"` or deadline expires. Emits `wait_direct_result`. |
| `select_target` | `targetIp` (string), `basePort?` (int, default `47989`), `riKeyHex?` (string, optional 32-hex-char AES-128 key), `requestId?` (string) | Binds 6 ephemeral `127.0.0.1` loopback listeners/sockets forwarding the 6 whitelisted GameStream ports to `targetIp` over DataPlane, with RTSP `server_port=` rewriting on `basePort+21`. Idempotent if `(targetIp, basePort)` is unchanged and healthy. Emits `target_selected`. |
| `set_target_rtsp_key` | `riKeyHex` (string; empty clears key, otherwise 32 hex chars = 16 bytes), `requestId?` (string) | Updates the AES-128-GCM key used by the active outbound RTSP forwarder to decrypt, rewrite `server_port=`, and re-encrypt `rtspenc://` host->client frames. Emits `target_key_ready`. |
| `clear_target` | *(none)* | Closes all active outbound loopback TCP/UDP forwarders and zeros the RTSP key. Emits `target_cleared`. |

### 3.2 Events (helper -> `stdout`)

All events identify their kind via `"type"`:

- **`state`**:
  ```json
  {
    "type": "state",
    "phase": "stopped | starting | reconnecting | running | error",
    "signalingConnected": true,
    "ip": "10.126.126.1",
    "cidr": "10.126.126.0/24",
    "hostname": "MyPC-sl-server",
    "connectionMode": "direct | relay | idle",
    "directIpFamily": "ipv4 | ipv6",
    "relay": "",
    "hostingEnabled": true,
    "basePort": 47989,
    "message": ""
  }
  ```
  Signaling connectivity gating:
  - When `peers` is non-empty (`requires_signaling == true`), `phase: "running"` (`signalingConnected: true`) is emitted ONLY when both `node.ipv4_addr.is_some()` AND at least one non-closed remote peer/signaling connection (`!conn.is_closed`) or remote route exists.
  - While waiting for signaling connectivity (even if DHCP already allocated a local IPv4), `phase` remains `"starting"` (or `"reconnecting"` after a previously established connection drops) with `signalingConnected: false` and `connectionMode: "idle"`. If unreachable for >= 6 seconds, `message` carries a diagnostic explanation (including EasyTier's underlying `ConnectError` when available).
  - In pure-listener hub mode (`peers: []` with explicit non-empty `listeners`), `phase: "running"` is emitted once `node.ipv4_addr.is_some()`, with `signalingConnected` reflecting whether any remote peer is currently connected.
  - Desktop `EasyTierProvider.getOverlayEndpoint()` returns `null` unless `phase === "running" && ip`.
- **`peers`**:
  ```json
  {
    "type": "peers",
    "peers": [
      {
        "id": "348192014",
        "hostname": "HomePC-sl-server",
        "dnsName": "",
        "ip": "10.126.126.2",
        "os": "",
        "online": true,
        "sideLanternHost": true,
        "basePort": 47989,
        "connectionMode": "direct",
        "directIpFamily": "ipv4",
        "relay": "",
        "rttMs": 12
      }
    ]
  }
  ```
  Peer connection mode mapping from EasyTier's route & peer tables:
  - `cost == 1` -> `connectionMode = "direct"` (extract `directIpFamily` `"ipv4"` / `"ipv6"` from direct tunnel remote address; extract `rttMs` from minimum non-zero connection `stats.latency_us` or `route.path_latency`).
  - `cost > 1` -> `connectionMode = "relay"` (`relay` set to next-hop peer hostname when known, else `"public-relay"`; `rttMs` from `route.path_latency` when positive).
  - No route -> `connectionMode = "idle"`.
  - Public relay nodes (`feature_flag.is_public_server == true`) or peers without a virtual IPv4 address are excluded from the user-facing peer list (while their hostnames are still used to label relayed next-hops).
- **`probe_result`**:
  ```json
  { "type": "probe_result", "requestId": "req-1", "ok": true, "targetIp": "10.126.126.2", "basePort": 47989 }
  ```
  (On failure: `"ok": false, "error": "..."`.)
- **`wait_direct_result`**:
  ```json
  { "type": "wait_direct_result", "requestId": "req-2", "targetIp": "10.126.126.2", "connectionMode": "direct", "relay": "", "directIpFamily": "ipv4", "rttMs": 11 }
  ```
- **`target_selected`**:
  ```json
  {
    "type": "target_selected",
    "requestId": "req-3",
    "targetIp": "10.126.126.2",
    "basePort": 47989,
    "localPorts": { "https": 52001, "http": 52002, "rtsp": 52003, "video": 52004, "control": 52005, "audio": 52006 }
  }
  ```
- **`target_key_ready`**:
  ```json
  { "type": "target_key_ready", "requestId": "req-4", "ok": true }
  ```
- **`target_cleared`**:
  ```json
  { "type": "target_cleared" }
  ```
- **`error`**:
  ```json
  { "type": "error", "message": "...", "requestId": "optional" }
  ```

---

## 4. Streaming-Safe EasyTier Configuration

GameStream/Sunshine uses latency-sensitive RTP/UDP video with its own adaptive bitrate (ABR) and Reed-Solomon FEC. Tunnel-layer retransmissions or extra compression introduce head-of-line blocking and jitter spikes. The helper enforces the following EasyTier settings:

| Setting | Value | Rationale |
|---|---|---|
| `no_tun` | `true` | Zero OS TUN interface, zero VPN privileges, pure userspace `smoltcp` DataPlane. |
| `dhcp` | `true` (default `10.126.126.0/24`) unless explicit `ipv4` CIDR given | Automatic virtual IPv4 allocation with zero manual IP coordination. |
| `enable_encryption` | `true` | End-to-end encrypted overlay transport. |
| `encryption_algorithm` | `"aes-gcm"` | Hardware-accelerated AEAD on x86_64 (AES-NI) and Apple Silicon (ARMv8 Crypto). |
| `enable_kcp_proxy` / `disable_kcp_input` | `false` / `true` | **Disabled** (and `kcp` Cargo feature excluded) to prevent KCP retransmission head-of-line blocking with Sunshine FEC. |
| `enable_quic_proxy` / `disable_quic_input` | `false` / `true` | **Disabled** (and `quic` Cargo feature excluded) for the same reason + smaller binary. |
| `enable_udp_fec` | `false` | Avoids double-FEC overhead with Sunshine's own video FEC. |
| `data_compress_algo` | `None` | Video/audio streams are already entropy-coded; compression only adds latency and CPU load. |
| `enable_ipv6` | `true` | Enables dual-stack IPv6 underlay hole punching while the overlay itself remains IPv4. |
| `disable_p2p` / `disable_udp_hole_punching` / `disable_tcp_hole_punching` | `false` | Full UDP + TCP hole punching and UPnP/NAT-PMP enabled for fastest P2P direct convergence. |
| `mtu` | `1380` (default) | Matches SideLantern overlay framing (`maxPacketSize: 1168` on Host, `mtuPacketCap: 1024` on Client). |
| Local UDP socket buffers | `4 MiB` (`SO_RCVBUF` / `SO_SNDBUF`) | Best-effort `socket2` tuning on local loopback forwarding sockets with graceful fallback on macOS/Windows kernel limits. |

### Minimal Cargo Feature Set

`side-lantern-easytier` depends on EasyTier pinned at revision `f7d6fc8787a89407ea69a82c8570928bce96fc5f` with `default-features = false` and ONLY:

- `smoltcp` (`easytier-core/proxy-smoltcp-stack` — enables `DataPlaneTcpListener`, `DataPlaneTcpStream`, `DataPlaneUdpSocket`)
- `aes-gcm`
- `dhcp-ipv4`
- `tcp-hole-punch`
- `upnp`
- `endpoint-discovery`

Excluded to keep the binary compact and portable across macOS & Windows: `tun`, `kcp`, `quic`, `socks5`, `web-client`, `wireguard`, `cli`, `magic-dns`, `faketcp`, `websocket`, `zstd`, `lzo`.

---

## 5. Security & Port Invariants

1. **Strict 6-Port GameStream Whitelist**:
   - Valid `basePort` range: `1029..=65514` (inclusive), guaranteeing `basePort - 5 >= 1024` and `basePort + 21 <= 65535`.
   - Whitelisted TCP ports: `basePort - 5` (HTTPS), `basePort` (HTTP), `basePort + 21` (RTSP).
   - Whitelisted UDP ports: `basePort + 9` (Video), `basePort + 10` (Control), `basePort + 11` (Audio).
   - **Management port `basePort + 1` is NEVER bound or forwarded** on either inbound or outbound proxies.
2. **Virtual Discovery Port `47980`**:
   - Bound ONLY on the EasyTier virtual IP (never on OS interfaces) when hosting is enabled.
   - Responds to HTTP `GET` / `HEAD` with `200 OK`, `Content-Type: application/json`, `Cache-Control: no-store`, body `{"basePort":<N>,"version":1}\n`.
   - Automatically skipped when `basePort ∈ {47959, 47980, 47985}` (where `47980` collides with `basePort + 21`, `basePort`, or `basePort - 5`).
3. **SideLantern Host Identification**:
   - Matches `tsnet` convention: case-insensitive hostname ending with `-sl-server` or `-sl-desktop`.
4. **RTSP `server_port=` Rewriting**:
   - Outbound proxy on `basePort + 21` rewrites remote UDP `server_port=<remotePort>` tokens to the bound ephemeral loopback UDP ports across arbitrary TCP chunk boundaries.
   - Supports both plaintext `rtsp://` (first byte MSB `0`) and AES-128-GCM encrypted `rtspenc://` (first byte MSB `1`, 24-byte header `[0x80000000 | len, seq, 16-byte tag]`, 12-byte IV `[seq_le32, 0..0, 'H', 'R']`).
   - Active key buffer is zeroized on key replacement and `clear_target` / `stop`.
5. **Non-Disruptive Probing & DHCP Rebind**:
   - `probe_host` dials directly via `CoreInstance::data_plane_tcp_connect` without modifying or closing the active `OutboundProxy`.
   - If DHCP assigns or changes the node's virtual IPv4 address (which resets EasyTier's `SmoltcpPlane` with `DataPlaneErrorKind::NetworkChanged`), the helper automatically rebinds inbound host forwarders onto the new virtual IP.

---

## 6. Cross-Network Invite Token (`sl-et://v1/...`)

To allow cross-network pairing (e.g., office Mac connecting to home Windows PC without LAN enrollment or a central account server), SideLantern defines a compact invite token format:

```text
sl-et://v1/<base64url-no-padding(UTF-8 JSON)>
```

### Payload Schema

```json
{
  "n": "sl-a8f39c12e4b0",
  "s": "k9P2mX7vQ4rL8wN1zT6yB3cF5hJ0dE2g",
  "p": ["tcp://my-relay.example.com:11010"]
}
```

| Key | Required | Description |
|---|---|---|
| `n` | Yes | EasyTier `networkName` (1..64 printable ASCII chars; SideLantern auto-generates `sl-<random-hex>` with >= 96 bits of entropy). |
| `s` | Yes | EasyTier `networkSecret` (1..128 chars; SideLantern auto-generates >= 192 bits of entropy). |
| `p` | Required when generating; optional when decoding legacy tokens | Non-empty list of signaling/relay peer URLs restricted strictly to compiled transports (`tcp://`, `udp://`) with valid host (IPv4, domain, or bracketed IPv6 e.g. `tcp://[240e:...]:11010`) and port (`1..=65535`). Unsupported schemes (`quic://`, `ws://`, `wss://`, `http://`, `https://`) are rejected by both Desktop JS and `side-lantern-easytier`. `encodeInviteToken` / `getInviteToken` always embed `p` so pasted tokens work out-of-the-box; `importInviteToken` saves `customPeers = decoded.peers` and starts immediately, or rejects tokens omitting `p` if the local device also has no configured node addresses. |

### Security & UX Rules (Part 2 Desktop Integration)

- Treat the invite token as a bearer credential: mask it in diagnostics logs and clipboard/UI displays unless the user clicks "Copy / Reveal".
- Both Host and Client joining the same `(n, s)` network discover each other automatically via EasyTier's peer list, probe `47980` for custom `basePort`, and perform standard Moonlight/Sunshine PIN pairing over the encrypted overlay.
- Users can rotate `(n, s)` at any time on the Host to immediately revoke old invite tokens.

---

## 7. Desktop Integration Notes (Part 2 Preview)

- **`EasyTierProvider` (`desktop/lib/providers/easytier-provider.cjs`)**:
  - Capabilities: `id: "easytier"`, `displayName: "EasyTier"`, `authType: "shared_secret"`, `supportsRelay: true`, `supportsPeerDiscovery: true`, `mtuPacketCap: 1024`, `relayPreferenceRank: 50`.
  - Reports overlay endpoint `{ provider: "easytier", ip, dnsName: "", cidr, maxPacketSize: 1168 }` to Sunshine via `POST /api/remote-access` `overlays[]` so Sunshine recognizes EasyTier virtual IPs as encrypted overlays (avoiding double encryption under opportunistic mode and enabling overlay UDP pacing + 1168B packet clamping).
  - Recognizes overlay addresses dynamically from the active EasyTier CIDR (`10.126.126.0/24` or configured subnet) + known EasyTier peers.
- **Packaging**:
  - Release binary output: `desktop/native/easytier/bin/side-lantern-easytier` (`.exe` on Windows), bundled alongside `side-lantern-tsnet` in Electron `extraResources`.
