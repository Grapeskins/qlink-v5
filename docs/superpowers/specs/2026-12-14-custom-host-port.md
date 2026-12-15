# Custom Host Base Port Design Spec

Date: 2026-12-14
Branch: `Xu-Perry/feat-custom-host-port`

## 1. Goals & Product Decisions

Enable SideLantern Host to coexist cleanly on the same machine with upstream Sunshine or other Sunshine forks (e.g., Apollo, Foundation Sunshine):

- **Default base port remains `47989`** for zero-config compatibility with upstream Moonlight and existing SideLantern installations.
- **Users can customize the host base port in Desktop Settings** (e.g., `48989`, or any valid port in `1029–65514`) and apply/restart without leaving the app.
- **Startup port-conflict recovery**: If `47989` (or the configured port) is already occupied at launch, SideLantern remains fully interactive, clearly identifies the occupied port, and lets the user switch to a coexistence port (e.g., one-click `48989` or custom port in Host Settings) and immediately start the host.
- **Seamless LAN & Tailscale discovery**: Both LAN mDNS (`_nvstream._tcp`) and built-in Tailscale (`tsnet` / `tsnet-mobile`) discover and route to custom-port SideLantern hosts automatically while staying 100% backward compatible with `47989` hosts and older clients.

## 2. Valid Port Range & Derived Ports

Aligned consistently across Sunshine (`src/config.cpp`), Desktop (`preferences.cjs`, `profile.cjs`, `engine.cjs`, `windows-service.cjs`, `index.html`), Windows Service (`HostProtocol.cs`, `SelfTest.cs`), `tsnet` (`protocol.go`), and `tsnet-mobile` (`types.go`):

- **Valid base port range**: **`1029..65514`** (inclusive), guaranteeing `port - 5 >= 1024` and `port + 21 <= 65535`.
- **Reserved discovery-colliding base ports**: **`{47959, 47980, 47985}`** are disallowed in Desktop validation because their derived TCP ports (`port + 21`, `port`, `port - 5`) collide with the Tailscale `DiscoveryPort = 47980`.
- **Default port**: `47989` (derived range `47984–48010`).
- **Suggested coexistence preset**: `48989` (derived range `48984–49010`).
- **Derived ports for base port `P`**:
  - TCP `P - 5`: HTTPS (mutual TLS pairing, `/launch`, `/resume`)
  - TCP `P`: HTTP (`/serverinfo`, pairing init)
  - TCP `P + 1`: Local management HTTPS (`127.0.0.1` only; **never** exposed via Tailscale or Windows Firewall)
  - TCP `P + 21`: RTSP
  - UDP `P + 9`, `P + 10`, `P + 11`: Video, Control, Audio
  - UDP `P + 13`: Mic / auxiliary (local preflight & Windows Firewall)
- **Dev/test mode (`!app.isPackaged`)**: Continues to default to `SIDELANTERN_TEST_PORT ?? 48989` and retains `|port - 47989| >= 32` isolation in `prepareProfile` so dev instances never collide with an installed Sunshine on `47989`.

## 3. Persistence, Restart Flow & Active-Stream Guard

- **Single source of truth**: `preferences.hostPort` in `userData/preferences.json` (optional integer in `1029..65514`; omitted/default means `47989` in installed mode or `SIDELANTERN_TEST_PORT ?? 48989` in dev mode).
  - Storing `hostPort` in `preferences.json` ensures the setting is readable and editable even when the Sunshine engine is stopped or failed to start due to a port conflict.
- **`sunshine.conf` synchronization**: `syncProfilePort(configPath, port)` atomically replaces the first `port =` directive and strips any duplicate subsequent `port =` lines in `host/config/sunshine.conf` (preserving all other directives and comments) both inside `prepareProfile` and during runtime port changes. Engine launch also continues passing `port=<N>` on the command line (macOS/dev) and via `OPEN <N>` (Windows Service).
- **Runtime change flow (`setHostPort` IPC, serialized)**:
  1. Serialize concurrent `setHostPort` calls through a promise queue so overlapping requests cannot interleave.
  2. Validate `port` in `1029..65514` excluding `{47959, 47980, 47985}` (plus dev isolation when `!installed`).
  3. **Active-stream guard**: If host is `running`, refresh live sessions; if `!Array.isArray(sessions) || sessions.length > 0`, reject the change without interrupting the stream. If host is `starting` or `stopping`, reject as busy.
  4. If `nextPort` does not overlap the currently running port (`|nextPort - currentPort| >= 32`) and host is `running`, run `ensurePortsAvailable(nextPort)` *before* stopping the running engine so an occupied target port fails fast without tearing down a healthy host.
  5. Persist `hostPort` to `preferences.json` (serialized via `preferencesWrite`) and sync `sunshine.conf`.
  6. Update `tailscale.setHosting(allowRemoteControl, nextPort)` so `tsnet` rebinds its inbound listeners and stores `nextPort` as the current port across future restarts.
  7. Restart/start host:
     - If previously `running`: `host.stop()` -> `host.start()` -> `syncRemoteAccessToEngine()` -> `refreshDisplay(true)`. If `host.start()` fails on an overlapping port (`|nextPort - currentPort| < 32`), roll back `hostPort`, `preferences.json`, `sunshine.conf`, and `tailscale` hosting port to `currentPort` and attempt to restart the engine on `currentPort`.
     - If previously `error` and `allowRemoteControl` is `true` (startup conflict recovery): `host.start()` -> `syncRemoteAccessToEngine()` -> `refreshDisplay(true)`.
     - If `stopped`: persist only; next `start()` uses the new port.

## 4. Startup Port-Conflict Recovery UX

- `ensurePortsAvailable(base)` attaches structured metadata on failure: `error.code = 'PORT_CONFLICT'`, `conflictPort`, `conflictProtocol` (`TCP`/`UDP`), `conflictBasePort`, `systemCode` (`EADDRINUSE`/`EACCES`).
- `host-controller.cjs` preserves `portConflict` in host state while in `phase: 'error'` and clears it on `start()` / `stop()` / recovery.
- **Desktop UI**:
  - **Host Status Card** & **Remote Devices Host Summary**: When `portConflict` is present, display an actionable conflict banner naming the occupied port/protocol, with:
    1. A one-click **"Switch to 48989 & Retry"** button (or `49989` if `48989` itself conflicted) that invokes `setHostPort(suggestedPort)`.
    2. A **"Change Port in Settings"** button that opens `Host -> Settings` and focuses `#host-port`.
  - **Non-default port display**: Whenever `hostPort !== 47989`, both LAN `address` and Tailscale `remoteAccess.displayAddress` show `IP:<port>` (e.g., `192.168.1.42:48989`) so upstream Moonlight users know the exact address to enter.
  - **Host Settings (`Host -> Settings`)**: Host Port sits in its own card (`#host-port-card`) *outside* `#stream-fields` so it remains editable when the engine is stopped or in conflict error state. Includes live derived range (`P-5–P+21`), coexistence tip, one-click `48989` preset, reset to `47989`, validation errors, and active-stream guard notice.

## 5. Windows Service & Firewall Handling

- `HostProtocol.TryPort` already validates `OPEN <port>` in `1029..65514`.
- `SideLanternService.cs` runs as `LocalSystem` and executes `SyncFirewallRules(port)` right before launching `sunshine.exe`:
  - Formats TCP ports `"{port-5},{port},{port+21}"` and UDP ports `"{port+9}-{port+11},{port+13}"` (management port `port+1` is never opened).
  - Updates existing `SideLantern-Host-In-TCP` and `SideLantern-Host-In-UDP` rules owned by `EngineBinary` and grouped under `"SideLantern Windows Host"` via COM `HNetCfg.FwPolicy2`.
  - Failures (e.g., disabled Windows Firewall service) are logged and non-fatal so engine startup is not blocked.
- `SetupSupport.cs` continues creating default `47989` rules on fresh install and preserves owned rules on upgrade/uninstall (ownership check inspects `Name`, `ApplicationName`, and `Grouping`, not `LocalPorts`).

## 6. LAN mDNS & Upstream Moonlight Compatibility

- Sunshine's mDNS publishers (`src/platform/macos/publish.cpp`, `src/platform/windows/publish.cpp`, `src/platform/linux/publish.cpp`) already advertise `net::map_port(nvhttp::PORT_HTTP)` (`sunshine.port`) on `_nvstream._tcp`.
- Desktop (`desktop/lib/lan-discovery.cjs`), iOS (`NSNetService`), and Android (`NsdManager`/`JmDNS`) all read the advertised SRV port directly without hardcoding `47989`.
- Upstream Moonlight clients discover custom-port hosts on LAN via mDNS automatically, or manually via `IP:<port>`.

## 7. Tailscale Cross-End Discovery & Routing

### Protocol Constraint
Sunshine's `/launch` and `/resume` run over end-to-end mutual TLS HTTPS (`port - 5`) and return `<sessionUrl0>rtsp://<ip>:<port+21></sessionUrl0>`, while `/serverinfo` returns `<HttpsPort>` (`port - 5`) and `<ExternalPort>` (`port`). A raw L4 forwarder cannot MITM HTTPS, so `PortProxy` on the host's `tsnet` node must forward the host's actual `basePort` ports (`basePort - 5, basePort, basePort + 21` TCP; `basePort + 9..11` UDP).

### Discovery Mechanism (`DiscoveryPort = 47980`)
- **Host (`desktop/native/tsnet/forward.go`)**:
  - Inside `PortProxy.Start(ctx, srv, basePort, bindIPs)` (bound only on the virtual `tsnet` Tailnet interface, never on OS sockets), bind an additional lightweight read-only TCP/HTTP endpoint on `DiscoveryPort = 47980` (skipped automatically if `47980` collides with `spec.TCP`, i.e., `basePort ∈ {47959, 47980, 47985}`).
  - Responds to `GET /` (or any HTTP GET) with `200 OK`, `Content-Type: application/json`, body `{"basePort":<N>,"version":1}`.
  - Updated automatically whenever `set_hosting` changes `basePort`; closed when hosting is disabled or `tsnet` stops.
- **Desktop Client (`desktop/native/tsnet/`, `tailscale.cjs`, `remote-devices.cjs`)**:
  - `PeerInfo` adds `basePort int` (`json:"basePort,omitempty"`).
  - Non-blocking background resolver probes `peerIP:47980` over `tsnet` (bounded concurrency, short timeout, cooldown bypassed on `refresh_peers`) for online SideLantern peers.
  - When a valid `basePort` (`1029..65514`) is returned and differs from cached state, updates the peer cache and emits an updated `peers` event.
  - `remote-devices.cjs` uses `peer.basePort || 47989` for `port`, `httpsPort`, and dedup key `${ip}:${port}`.
- **Mobile Clients (`desktop/native/tsnet-mobile/`, `clients/ios/`, `clients/android/`)**:
  - `tsnet-mobile` `Peer` adds `basePort int` (`json:"basePort,omitempty"`) and runs the same non-blocking background `DiscoveryPort = 47980` probe for online `IsSideLantern` peers, clearing cached ports on lifecycle transitions (`Start`/`Stop`/`Resume`/`Logout`) and on active refusal (`ECONNREFUSED` / invalid response), and forcing re-probe on explicit `RefreshPeers()`.
  - iOS (`TailscaleState`, `TailscaleManager`, `DiscoveryWorker`, `MainFrameViewController`) and Android (`TailscaleState`, `TailscaleManager`, `TailscaleDialog`, `PcView`, `ComputerManagerService`) track `hasDiscoveredBasePort` separately from fallback defaults so an explicit `47989` overrides a stale `48989` binding while legacy peers (omitted `basePort`) preserve persisted bindings; loopback addresses preserve `127.0.0.1:<basePort>` when `basePort != 47989`.
- **Backward Compatibility**:
  - Newer client -> older host (no port `47980`): immediate TCP refusal, falls back cleanly to `47989`.
  - Older client -> newer host on `47989`: identical behavior.
  - Older client -> newer host on custom port (e.g., `48989`): manual `100.64.x.y:48989` still works because `PortProxy` forwards `48989` directly.
