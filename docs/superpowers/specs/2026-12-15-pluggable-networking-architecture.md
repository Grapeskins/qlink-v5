# SideLantern Pluggable Multi-Backend Networking Architecture

- **Date**: 2026-12-15
- **Status**: Phase 1 Architecture Refactoring (Tailscale Decoupling — Zero Feature Regression)
- **Scope**: Host Engine (`src/`), Desktop & Native Player (`desktop/`, `player/`), iOS (`clients/ios/`), Android (`clients/android/`)
- **Related Specs**:
  - `docs/superpowers/specs/2026-12-09-client-lifecycle-and-routing-state-machine.md`
  - `docs/superpowers/specs/2026-12-12-streaming-performance-and-fast-p2p-design.md`
  - `docs/superpowers/specs/2026-12-14-custom-host-port.md`

---

## 1. Motivation & Design Goals

SideLantern's remote streaming experience relies on encrypted mesh overlays for NAT traversal, P2P hole-punching, and relay fallback without requiring users to configure router port forwarding. Prior to Phase 1, every layer across Host, Desktop, Player, iOS, and Android hardcoded the assumption that `remote networking == Tailscale`.

This architecture decouples SideLantern's networking stack into a pluggable multi-backend design so that:

1. **Tailscale** becomes the first concrete `MeshProvider` (`id: "tailscale"`) with **zero feature, UX, or performance regression**.
2. **Future providers** (EasyTier, Headscale, ZeroTier, Direct IPv6) can plug into the exact same `MeshProvider` contract and coexist concurrently without streaming/transport changes; Phase 1.5 still requires migrating Tailscale-specific host discovery/polling (`DiscoveryWorker`, `ComputerManagerService`) and provider-specific UI entry points, whose router writes/clears are already provider-guarded.
3. **Existing user state** (paired hosts, persisted Tailscale peer bindings, Desktop `route: "tailscale"` store entries, legacy `/api/remote-access` payloads) migrates transparently with 100% backward compatibility.
4. **CoreData schema stability**: iOS `Limelight.xcdatamodeld` is NOT altered; provider bindings remain in a dedicated versioned sidecar store keyed by `hostUUID`.

---

## 2. Three-Layer Cross-Platform Architecture

All client platforms (Desktop, iOS, Android) adopt the same three-layer separation:

```text
┌─────────────────────────────────────────────────────────────────────────┐
│  Layer 1: UI / Discovery / Stream Launch (Provider-Agnostic)            │
│  - Knows only normalized HostRoute (LAN | MeshDirect | MeshRelay | WAN) │
│  - Displays plain user copy: "Online · LAN / Direct / Optimizing / Relay"│
│  - Applies overlay packet sizing (1024B) & 6 Mbps relay protection      │
└───────────────────────────────┬─────────────────────────────────────────┘
                                │
┌───────────────────────────────▼─────────────────────────────────────────┐
│  Layer 2: NetworkRouter (Coordinator + Persistent Host-Binding Store)   │
│  - Owns hostUUID -> Map<providerId, ProviderHostBinding>                │
│  - Deduplicates hosts across LAN + multiple providers by hostUUID       │
│  - Arbitrates routes: LAN > Mesh Direct > Mesh Relay > WAN > Offline    │
│  - Coordinates single loopback slot (mobile) or ephemeral ports (desk)  │
│  - Owns 2s direct grace window, warmup fan-out, and provider switching  │
└───────────────┬───────────────────────────────────┬─────────────────────┘
                │                                   │
┌───────────────▼────────────────┐   ┌──────────────▼─────────────────────┐
│  Layer 3: TailscaleProvider    │   │  Layer 3: Future Providers         │
│  - tsnet / tsnet-mobile        │   │  - EasyTierProvider (Phase 2)      │
│  - authType: "oauth"           │   │  - Headscale / ZeroTier / IPv6     │
│  - PingTSMP / DERP             │   │  - authType: lan_enroll / secret   │
└────────────────────────────────┘   └────────────────────────────────────┘
```

### 2.1 Layer Responsibilities

- **Layer 1 (UI / Discovery / Stream Launch)**:
  - Consumes provider-agnostic route decisions (`LAN`, `MESH_DIRECT`, `MESH_RELAY`, `WAN`, `NONE`) and optional `providerId` metadata for diagnostics.
  - Never hardcodes `"tailscale"` or `100.64.0.0/10` to decide remote MTU/packet size or relay bitrate capping; instead checks whether the active route is an overlay/mesh route (`isOverlayRoute`) and whether `connectionMode === "relay"`.
  - Mobile streaming launch (`MainFrameViewController` / `Game` / `StreamManager`) resolves remote-vs-LAN bitrate, stream target IP, and 1024B overlay packet size primarily through `SLNetworkRouter` / `NetworkRouter` route, binding, and provider metadata queries; legacy CGNAT/WAN address heuristics remain as fallbacks for early pre-sync flows, and Tailscale-specific discovery/UI route detection remains a documented Phase 1.5 boundary.
- **Layer 2 (`NetworkRouter`)**:
  - Registers one or more `MeshProvider` instances keyed by `provider.id`.
  - Maintains persistent host-to-provider bindings (`hostUUID -> Map<providerId, binding>`), transparently migrating legacy single-provider Tailscale bindings on load.
  - Merges peer lists across all enabled providers and deduplicates hosts by `uniqueId`/`uuid` (falling back to `${providerId}:${ip}:${port}` or `${ip}:${port}` when `uniqueId` is not yet known).
  - Arbitrates the winning route per host using deterministic priority rules.
  - On mobile (single `127.0.0.1` loopback slot), ensures `prevProvider.clearTarget()` is called before `nextProvider.selectTarget(...)` whenever switching winning providers.
- **Layer 3 (`MeshProvider`)**:
  - Encapsulates transport-specific lifecycle, authentication/enrollment, virtual network addressing, NAT traversal warmup, direct-link probing, and L4 port forwarding.

---

## 3. Normalized `MeshProvider` Contract

Every platform expresses the same contract idiomatically (JS object/class in `desktop/lib/providers/`, `@protocol SLMeshProvider` in iOS Objective-C, `interface MeshProvider` in Android Java):

### 3.1 Metadata & Capabilities

| Field | Type | Description |
|---|---|---|
| `id` | `string` | Unique provider identifier: `"tailscale"`, `"easytier"`, `"headscale"`, `"zerotier"`, `"direct_ipv6"` |
| `displayName` | `string` | Human-readable name (e.g., `"Tailscale"`, `"EasyTier"`) |
| `authType` | `enum` | `"oauth"` \| `"lan_enroll"` \| `"shared_secret"` \| `"none"` |
| `supportsRelay` | `bool` | Whether the provider can fall back to relayed transport |
| `supportsPeerDiscovery` | `bool` | Whether the provider enumerates online peers automatically |
| `mtuPacketCap` | `int` | Recommended client RTP packet size cap in bytes (default `1024`) |
| `relayPreferenceRank` | `int` | Tie-breaker when multiple providers are both in `relay` mode (higher is preferred; e.g., managed DERP > public community relay) |

### 3.2 Normalized State & Peer Models

- **`ProviderPhase`**: `"stopped" | "starting" | "recovering" | "needs_auth" | "running" | "error"`
- **`ConnectionMode`**: `"direct" | "relay" | "idle" | "unknown"`
- **`MeshPeer`**:
  - `providerId`: `string`
  - `peerId`: `string` (provider-local peer ID)
  - `ip`: `string` (virtual overlay IP)
  - `hostname`: `string` (raw peer hostname)
  - `displayName`: `string` (cleaned display name)
  - `dnsName`: `string` (optional overlay DNS name)
  - `basePort`: `int` (discovered host base port; `0` if unknown -> fallback `47989`)
  - `hasDiscoveredBasePort`: `bool` (distinguishes explicit `47989` from legacy omitted port)
  - `online`: `bool`
  - `isSideLanternHost`: `bool`
  - `connectionMode`: `ConnectionMode`
  - `relay`: `string` (optional relay region/node label for diagnostics)
  - `directIpFamily`: `string` (`"ipv4" | "ipv6" | ""`)
  - `rttMs`: `int` (optional measured RTT in ms; `<= 0` if unknown)
- **`ProviderState`**:
  - `providerId`, `phase`, `enabled`, `selfIp`, `selfDnsName`, `hostname`, `authUrl`, `error`, `peers: MeshPeer[]`

### 3.3 Lifecycle, Auth/Enrollment, Host Exposure & Client Transport

1. **Lifecycle**:
   - `start(config)` / `stop()` / `resume()` (foreground/network-change self-heal) / `getState()` / `refreshPeers()`
2. **Auth / Enrollment** (capability-driven):
   - OAuth providers (`authType: "oauth"`): `beginAuth()` / `login()`, `logout()`
   - Enrollment / secret providers (`authType: "lan_enroll" | "shared_secret"`): `enrollHost(credentials)`, `revokeHost(hostUUID)`
3. **Host Exposure (Desktop Host only)**:
   - `setHosting(enabled, basePort)`:
     - MUST enforce SideLantern's strict **6-port GameStream whitelist**: TCP `basePort - 5`, `basePort`, `basePort + 21`; UDP `basePort + 9`, `basePort + 10`, `basePort + 11`.
     - MUST NEVER expose the local management port `basePort + 1`.
     - MUST expose the read-only discovery endpoint on virtual TCP port `47980` (`{"basePort":<N>,"version":1}`) unless `basePort ∈ {47959, 47980, 47985}` (where `47980` collides with a GameStream port).
4. **Client Transport**:
   - `probeHost(targetIp, basePort, timeoutMs) -> bool`: non-disruptive TCP probe over the overlay; MUST NOT steal the active loopback slot.
   - `warmupPeers(targetIps[])`: non-blocking P2P hole-punching + fast status refresh burst.
   - `waitForDirect(targetIp, timeoutMs) -> { connectionMode, relay, directIpFamily }`: bounded pre-launch direct wait (clamped to `[0, 3000]` ms, typically `1500` ms).
   - `connectionModeForTargetIP(targetIp)` / `getConnectionMode(targetIp)`: normalized `"direct" | "relay" | "idle"` for the active target, queried by `NetworkRouter` so mid-stream upgrades never read provider-specific managers directly.
   - `isOverlayAddress(addressPortString)`: provider-owned overlay address recognition (for example Tailscale CGNAT/ULA or future EasyTier `10.x` ranges), used by the router for remote classification and target resolution.
   - `selectTarget(targetIp, basePort) -> LocalPorts` & `clearTarget()`: binds loopback forwarding for the active target host.
   - Desktop dual-role: `setTargetRtspKey(riKeyHex)` for plaintext/AES-128-GCM RTSP `server_port=` rewriting when local Host occupies `47989`.

---

## 4. `NetworkRouter` Host-Binding Model & Route Arbitration

### 4.1 Host-Binding Data Model

Each known host is keyed by `hostUUID` (Sunshine's `uniqueid`), mapping directly to its per-provider bindings:

```json
{
  "<hostUUID>": {
    "tailscale": {
      "providerId": "tailscale",
      "ip": "100.64.0.10",
      "peerId": "node-abc",
      "hostname": "MyPC",
      "basePort": 47989
    }
  }
}
```

- **Backward-compatible migration & runtime sync**:
  - **iOS**: Reads existing `UserDefaults` key `SideLanternTailscaleHostBindings` (`hostUUID -> {ip, peerId, hostname, basePort}`) and imports entries into `SLNetworkRouter`'s provider-keyed store (`SideLanternNetworkHostBindingsV2`) on first load without deleting or corrupting existing user data. Runtime `TailscaleManager` bind/remove calls and all runtime `setHostRoute:relay:forUUID:` / clear paths (including `DiscoveryWorker`, `MainFrameViewController`, peer-update sync, clear-all, and stop/logout) also sync normalized routes into `SLNetworkRouter` so V1 and V2 never drift.
  - **Android**: Reads existing `SharedPreferences` `sidelantern_tailscale` (`peer_bindings_json`) and imports entries into `NetworkRouter`'s provider-keyed binding store (`sidelantern_network_router` / `host_bindings_v2_json`). Runtime `TailscaleManager` `bindHostUuid`/`removeHostBinding`, `setHostRoute`/`clearHostRoute`/`clearAllTailscaleRoutes`, peer-update sync, and active-target set/clear calls also sync into `NetworkRouter` so V1/V2 bindings, normalized routes, and loopback target metadata stay consistent.
  - **Normalized route mapping (both)**: `LAN → LAN`, `TAILSCALE_DIRECT → MESH_DIRECT`, `TAILSCALE_RELAY → MESH_RELAY`, `WAN → WAN`, `NONE → NONE`, with `providerId = "tailscale"` and relay label preserved. The router holds route/provider/relay per host and emits generic update notifications (`SLNetworkRouterDidUpdateStateNotification` / `NetworkRouter.Listener`) when normalized state changes.
  - **Ownership & provider state**: Route clears are provider-scoped (`clearHostRouteForUUID:providerId:` / `clearHostRouteForProvider`) so Tailscale cleanup cannot wipe another provider's route; Tailscale route sync also avoids overwriting a route currently owned by another provider. Provider state updates emit a generic router notification even when no host route is synced, so mid-stream upgrade observers do not depend on a cached route entry. Loopback/wait/target helpers require the resolved provider to be enabled and in the `RUNNING` phase.
  - **Desktop**: `client-store.cjs` accepts both legacy `route: "tailscale"` and generalized `route: "remote"` (with `providerId: "tailscale"`), normalizing persisted records seamlessly and preserving backward compatibility with existing renderer/IPC consumers.

### 4.2 Route Arbitration Priority

For a given host with reachability signals `(lanReachable, providerCandidates[], wanReachable)`:

1. **`LAN`** — Always wins if `lanReachable == true`.
2. **`MESH_DIRECT`** — Among online provider candidates whose `connectionMode == "direct"`:
   - Prefer lowest positive `rttMs` (if measured on both candidates);
   - Tie-break by `lastProviderId` (stickiness to avoid flapping);
   - Tie-break by provider registration order.
3. **`MESH_RELAY`** — If no provider is direct, among online provider candidates (with `connectionMode == "relay"` or `"idle"` / `"unknown"`):
   - Prefer highest `relayPreferenceRank` (e.g., managed Tailscale DERP > public community relay);
   - Tie-break by `lastProviderId`;
   - Tie-break by provider registration order.
4. **`WAN`** — Manual external IPv4 / IPv6 address if `wanReachable == true`.
5. **`NONE` (Offline)** — All paths unreachable.

> Note: A `MESH_DIRECT` candidate from Provider B **always** beats a `MESH_RELAY` candidate from Provider A.

### 4.3 Mobile Layer 1 Streaming Wiring (iOS & Android)

- **Route & target resolution**: Stream launch asks the router for normalized route, provider connection mode, relay label, and target IP. Loopback targets resolve to the active target IP or persisted provider binding; overlay IPs resolve from the requested host's bindings or `provider.isOverlayAddress(...)` (global binding/provider-peer scans are used only when no host UUID is available). Loopback target resolution, loopback proxy classification, pre-launch wait, and relay capping require the resolved provider to be enabled and `RUNNING` (recovering/disabled providers do not trigger remote/1024B classification or pre-launch stalls). Active loopback metadata takes precedence over a stale `LAN` route, while a real on-link LAN host remains LAN. Any active mesh route, overlay binding, proxied provider loopback, WAN route, off-link/WAN address, or active VPN selects the persisted remote bitrate and 1024B overlay packet size; an explicit `LAN` route selects the LAN bitrate and 1392B packets. Nil/empty addresses classify as non-remote unless an active loopback target or VPN applies.
- **Provider-agnostic remote classification**: iOS `SLNetworkRouter isRemoteRouteForAddress:hostUUID:vpnActive:onLinkLAN:` and Android `NetHelper.isRemoteRoute(..., MeshRoute, providerOverlayAddress)` replace Tailscale-only streaming checks. A future EasyTier `10.126.x` route/binding/provider overlay therefore classifies as remote even inside RFC1918 space, while true on-link LAN routes remain LAN. Manual-video / stream-modes HTTP transports (`HttpManager`, Android `NvHTTP`/`NvConnection`) consult the same router route/provider-overlay/loopback metadata: Android callers pass a `Context` so `NvHTTP` can lazily initialize `NetworkRouter` (with a safe legacy fallback when no router is available), accepts explicit provider-overlay flags via `shouldUseRemoteTimeouts`, and reinitializes its OkHttp timeouts when `setUseRemoteTimeouts` changes.
- **Pre-launch direct wait**: iOS `StreamManager` and Android `Game` call `waitForDirect` through the router/provider abstraction (bounded `1500` ms, clamped to `[0, 3000]` ms) only when the route/target resolves to an enabled, `RUNNING` overlay provider (explicit `LAN`/`WAN` routes never enter the wait/cap path) and the current mode is not already `direct`.
- **Relay bitrate plan & upgrade recovery**: `SLResolveRelayBitratePlan` / `TailscaleFastP2pHelper.RelayBitrateSession.evaluatePreLaunch(route, connectionMode, ...)` cap the session launch bitrate to `min(remoteBitrate, 6000)` kbps only when the normalized overlay route/mode is `relay` (or provider overlay transport requested pre-launch) without touching persisted preferences. Mid-stream auto-restore observes generic router/provider updates (including route-less `publishState` provider notifications), preserves the `1s` debounce, restores via `/sidelantern/v1/manual-video`, suppresses restore after any manual user bitrate interaction, and keeps existing toast/notice copy.
- **tvOS boundary**: the tvOS target ships without embedded mesh providers/router integration; `MainFrameViewController` intentionally keeps legacy Tailscale-CGNAT/VPN-only remote classification for that target.

---

## 5. Host Engine (`src/`) Generalization

### 5.1 Encrypted Overlay Address Recognition (`src/network.h`, `src/network.cpp`)

- `net::is_tailscale_address(const std::string &addr)` remains available as a Tailscale-specific helper matching RFC 6598 CGNAT (`100.64.0.0/10`) and Tailscale ULA IPv6 (`fd7a:115c:a1e0::/48`).
- `net::is_encrypted_overlay_address(const std::string &addr)` generalizes encryption-overhead avoidance (`wan_encryption_mode == ENCRYPTION_MODE_OPPORTUNISTIC`):
  - Returns `true` if `is_tailscale_address(addr)` is true, OR
  - Matches any dynamically registered overlay IP or IPv4/IPv6 CIDR registered via `net::set_overlay_networks(...)` (populated from `/api/remote-access` `overlays[]`).
  - `ENCRYPTION_MODE_MANDATORY` continues to enforce app-layer encryption unconditionally.

### 5.2 Backward-Compatible `/api/remote-access` Schema (`src/nvhttp.h`, `src/nvhttp.cpp`, `src/confighttp.cpp`)

`nvhttp::remote_access_config_t` is extended with a vector of `overlay_endpoint_t` entries:

```cpp
struct overlay_endpoint_t {
  std::string provider;       ///< Provider ID (e.g., "tailscale", "easytier").
  std::string ip;             ///< Overlay virtual IP address.
  std::string dns_name;       ///< Optional overlay DNS name (e.g., MagicDNS).
  std::string cidr;           ///< Optional overlay subnet CIDR (e.g., "10.126.126.0/24").
  int max_packetsize = 1168;  ///< Recommended max RTP packet size for this overlay.
};
```

- **`POST /api/remote-access`** accepts:
  - Legacy payload: `{"tailscaleIp": "100.64.0.10", "magicDns": "host.ts.net"}` -> automatically synthesizes/updates the `"tailscale"` entry in `overlays[]` and keeps `tailscale_ip` / `magic_dns` populated.
  - New payload: `{"overlays": [{"provider": "tailscale", "ip": "100.64.0.10", "dnsName": "host.ts.net", "cidr": "100.64.0.0/10", "maxPacketSize": 1168}, ...]}` (optionally alongside legacy `tailscaleIp` / `magicDns` for older readers).
  - Validates each overlay entry's `provider`, `ip`, optional `cidr`, and `maxPacketSize` (clamped/validated to `[512, 1500]`, default `1168`).
  - Syncs all registered overlay IPs and CIDRs into `net::set_overlay_networks(...)` so `net::is_encrypted_overlay_address()` recognizes them immediately.
- **`GET /api/remote-access`** returns both legacy top-level fields (`tailscaleIp`, `magicDns`) and `overlays[]` for 100% backward compatibility.

### 5.3 Overlay-Agnostic Streaming & Pacing (`src/rtsp.h`, `src/rtsp.cpp`, `src/stream.cpp`, `src/stream_congestion.h`)

- `DEFAULT_OVERLAY_MAX_PACKETSIZE = 1168` (with `TAILSCALE_MAX_PACKETSIZE` kept as a `constexpr` alias for source compatibility).
- `rtsp_stream::launch_session_t` generalizes `via_tailscale` -> `via_overlay` + `overlay_max_packetsize` (default `DEFAULT_OVERLAY_MAX_PACKETSIZE`).
- `nvhttp::resolve_overlay_host()` matches loopback HTTP `Host:` headers against any registered overlay endpoint's IP or `dns_name` (not just Tailscale) and sets `launch_session->via_overlay = true` and `launch_session->overlay_max_packetsize = endpoint.max_packetsize`.
- `src/stream.cpp` and `src/stream_congestion.h` generalize `is_tailscale_peer` / `via_tailscale_proxy` -> `is_overlay_peer` / `via_overlay_proxy`, preserving the exact same UDP pacing and adaptive FEC/ABR behavior for every overlay provider.

---

## 6. Extension Contract for Future Providers

Adding a new networking backend (e.g., **EasyTier** in Phase 2, **Headscale**, **ZeroTier**, or **Direct IPv6**) is designed to require **zero changes** to the streaming and transport paths below, with the Phase 1.5 discovery/UI boundary called out explicitly:
- Sunshine's streaming pipeline (`src/stream.cpp`, `src/stream_congestion.h`, `src/rtsp.cpp`)
- Desktop / Mobile route arbitration models (`NetworkRouter` / `RouteArbitrator`); Phase 1.5 boundary: iOS `DiscoveryWorker` and Android `ComputerManagerService` discovery/polling are still TailscaleManager-driven today. Their router clears/syncs are provider-guarded so they do not erase or overwrite another provider's routes, but making host discovery itself multi-provider is Phase 1.5 work.
- Mobile streaming launch, bitrate/relay/upgrade recovery, and HTTP transport classification (`MainFrameViewController`, `StreamManager`, `StreamFrameViewController`, `Game`, `NetHelper`, `NvConnection`, `NvHTTP`), which consume router route/provider metadata and provider contract methods
- Relay bitrate protection and overlay packet-size clamping (`player/src/stream_config.cpp`, `player-controller.cjs`)

A new provider only needs to:
1. Implement the `MeshProvider` contract on the target platform(s) and register itself with `NetworkRouter`.
2. Report its overlay IP/CIDR/MTU to Host via `POST /api/remote-access` `overlays[]` (when hosting).
3. Report normalized host routes (`setHostRoute`) and provider overlay/connection-mode metadata so the router's generic notifications drive streaming bitrate/upgrade decisions automatically.
4. Enforce the 6-port whitelist + `47980` discovery responder (when hosting) and reuse the RTSP `server_port=` rewriter on Desktop if using ephemeral loopback ports.
