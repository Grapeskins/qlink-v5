const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');

const {
  ROUTE_LAN,
  ROUTE_MESH_DIRECT,
  ROUTE_MESH_RELAY,
  ROUTE_NONE,
  ROUTE_WAN,
  arbitrateRoute,
  createNetworkRouter
} = require('../lib/network-router.cjs');
const { createTailscaleProvider } = require('../lib/providers/tailscale-provider.cjs');
const { mergeRemoteDevices } = require('../lib/remote-devices.cjs');
const { createClientStore, normalizeHostEntry, resolveStreamBitrateKbps } = require('../lib/client-store.cjs');
const {
  LAN_PACKET_SIZE,
  OVERLAY_PACKET_SIZE,
  RELAY_SAFE_BITRATE_KBPS,
  REMOTE_PACKET_SIZE,
  WAN_PACKET_SIZE,
  resolveLaunchNetworkPlan,
  resolvePacketSize
} = require('../lib/player-controller.cjs');

test('arbitrateRoute enforces LAN > Mesh Direct > Mesh Relay > WAN > Offline priority', () => {
  const lanWin = arbitrateRoute({
    lanReachable: true,
    candidates: [{ providerId: 'tailscale', online: true, connectionMode: 'direct', rttMs: 5 }],
    wanReachable: true
  });
  assert.equal(lanWin.route, ROUTE_LAN);

  // Direct from Provider B beats Relay from Provider A
  const directBeatsRelay = arbitrateRoute({
    lanReachable: false,
    candidates: [
      { providerId: 'tailscale', online: true, connectionMode: 'relay', relayPreferenceRank: 100 },
      { providerId: 'easytier', online: true, connectionMode: 'direct', relayPreferenceRank: 10 }
    ]
  });
  assert.equal(directBeatsRelay.route, ROUTE_MESH_DIRECT);
  assert.equal(directBeatsRelay.providerId, 'easytier');

  // Among multiple Direct candidates, lowest positive RTT wins
  const rttWin = arbitrateRoute({
    lanReachable: false,
    candidates: [
      { providerId: 'tailscale', online: true, connectionMode: 'direct', rttMs: 42 },
      { providerId: 'easytier', online: true, connectionMode: 'direct', rttMs: 18 }
    ]
  });
  assert.equal(rttWin.route, ROUTE_MESH_DIRECT);
  assert.equal(rttWin.providerId, 'easytier');

  // Among Direct candidates with equal/unknown RTT, sticky lastProviderId wins
  const stickyDirect = arbitrateRoute({
    lanReachable: false,
    lastProviderId: 'easytier',
    candidates: [
      { providerId: 'tailscale', online: true, connectionMode: 'direct', rttMs: 0 },
      { providerId: 'easytier', online: true, connectionMode: 'direct', rttMs: 0 }
    ]
  });
  assert.equal(stickyDirect.providerId, 'easytier');

  // Among multiple Relay candidates, higher relayPreferenceRank wins
  const relayWin = arbitrateRoute({
    lanReachable: false,
    candidates: [
      { providerId: 'easytier', online: true, connectionMode: 'relay', relayPreferenceRank: 10 },
      { providerId: 'tailscale', online: true, connectionMode: 'relay', relayPreferenceRank: 100 }
    ]
  });
  assert.equal(relayWin.route, ROUTE_MESH_RELAY);
  assert.equal(relayWin.providerId, 'tailscale');

  // WAN fallback when all mesh candidates are offline
  const wanWin = arbitrateRoute({
    lanReachable: false,
    candidates: [{ providerId: 'tailscale', online: false, connectionMode: 'direct' }],
    wanReachable: true
  });
  assert.equal(wanWin.route, ROUTE_WAN);

  const offline = arbitrateRoute({ lanReachable: false, candidates: [], wanReachable: false });
  assert.equal(offline.route, ROUTE_NONE);
});

test('createNetworkRouter switches active providers cleanly and aggregates overlay endpoints', async () => {
  const calls = [];
  const makeMockProvider = (id, ip, cidr = '') => ({
    id,
    displayName: id,
    relayPreferenceRank: id === 'tailscale' ? 100 : 20,
    getState: () => ({ providerId: id, enabled: true, phase: 'running', ip, selfIp: ip, peers: [] }),
    getOverlayEndpoint: () => ({ provider: id, ip, dnsName: '', cidr, maxPacketSize: 1168 }),
    matchesAddress: (addr) => addr === ip,
    setHosting: async (enabled, port) => { calls.push(`${id}:setHosting:${enabled}:${port}`); },
    selectTarget: async (params) => {
      calls.push(`${id}:selectTarget:${params.targetIp}`);
      return { localPorts: { http: 50001, https: 50002, rtsp: 50003 } };
    },
    clearTarget: async () => { calls.push(`${id}:clearTarget`); },
    setTargetRtspKey: async (key) => { calls.push(`${id}:setKey:${key}`); }
  });

  const ts = makeMockProvider('tailscale', '100.64.0.10');
  const et = makeMockProvider('easytier', '10.126.126.1', '10.126.126.0/24');
  const router = createNetworkRouter({ providers: [ts, et] });

  const payload = router.getRemoteAccessPayload();
  assert.equal(payload.tailscaleIp, '100.64.0.10');
  assert.equal(payload.overlays.length, 2);
  assert.equal(payload.overlays[1].provider, 'easytier');
  assert.equal(payload.overlays[1].cidr, '10.126.126.0/24');

  await router.setHosting(true, 48989);
  assert.deepEqual(calls.slice(0, 2), ['tailscale:setHosting:true:48989', 'easytier:setHosting:true:48989']);

  await router.selectTarget('tailscale', { targetIp: '100.64.0.20', basePort: 47989 });
  await router.setTargetRtspKey('abcd');
  await router.selectTarget('easytier', { targetIp: '10.126.126.2', basePort: 47989 });

  assert.deepEqual(calls.slice(2), [
    'tailscale:selectTarget:100.64.0.20',
    'tailscale:setKey:abcd',
    'tailscale:clearTarget',
    'easytier:selectTarget:10.126.126.2'
  ]);
  assert.equal(router.resolveProviderForAddress('10.126.126.1')?.id, 'easytier');
});

test('createTailscaleProvider exposes normalized capabilities and overlay endpoint', () => {
  const unavailable = createTailscaleProvider({ available: false });
  assert.equal(unavailable.id, 'tailscale');
  assert.equal(unavailable.authType, 'oauth');
  assert.equal(unavailable.getState().available, false);
  assert.equal(unavailable.getOverlayEndpoint(), null);
  assert.equal(unavailable.matchesAddress('100.64.1.2'), true);
  assert.equal(unavailable.matchesAddress('192.168.1.2'), false);
});

test('mergeRemoteDevices deduplicates by uniqueId and ranks LAN > Mesh Direct > Mesh Relay', () => {
  const mergedLanWin = mergeRemoteDevices({
    savedHosts: [
      { id: 'saved-1', name: 'Studio', address: '100.64.0.10', port: 47989, route: 'tailscale', uniqueId: 'HOST-UUID-1', paired: true }
    ],
    lanHosts: [
      { address: '192.168.1.50', port: 47989, name: 'Studio', txt: { uniqueid: 'HOST-UUID-1', platform: 'windows' } }
    ],
    providerPeers: [
      {
        providerId: 'tailscale',
        enabled: true,
        relayPreferenceRank: 100,
        peers: [{ ip: '100.64.0.10', hostname: 'Studio-sl-server', uniqueId: 'HOST-UUID-1', online: true, sideLanternHost: true, connectionMode: 'direct' }]
      }
    ]
  });

  assert.equal(mergedLanWin.length, 1);
  assert.equal(mergedLanWin[0].route, 'lan');
  assert.equal(mergedLanWin[0].address, '192.168.1.50');
  assert.equal(mergedLanWin[0].paired, true);

  // Without LAN, Direct from EasyTier beats Relay from Tailscale for the same uniqueId
  const mergedMeshArbitration = mergeRemoteDevices({
    savedHosts: [
      { id: 'saved-1', name: 'Studio', address: '100.64.0.10', port: 47989, route: 'tailscale', uniqueId: 'HOST-UUID-1', paired: true }
    ],
    providerPeers: [
      {
        providerId: 'tailscale',
        enabled: true,
        relayPreferenceRank: 100,
        peers: [{ ip: '100.64.0.10', hostname: 'Studio-sl-server', uniqueId: 'HOST-UUID-1', online: true, sideLanternHost: true, connectionMode: 'relay' }]
      },
      {
        providerId: 'easytier',
        enabled: true,
        relayPreferenceRank: 10,
        peers: [{ ip: '10.126.126.1', hostname: 'Studio', uniqueId: 'HOST-UUID-1', online: true, sideLanternHost: true, connectionMode: 'direct' }]
      }
    ]
  });

  assert.equal(mergedMeshArbitration.length, 1);
  assert.equal(mergedMeshArbitration[0].route, 'remote');
  assert.equal(mergedMeshArbitration[0].providerId, 'easytier');
  assert.equal(mergedMeshArbitration[0].address, '10.126.126.1');
  assert.equal(mergedMeshArbitration[0].connectionMode, 'direct');
  assert.equal(mergedMeshArbitration[0].paired, true);

  // Regression (P0): LAN-paired saved host must fail over to Mesh when away from LAN
  const lanFailover = mergeRemoteDevices({
    savedHosts: [
      { id: 'lan-paired-1', name: 'Studio', address: '192.168.1.50', port: 47989, route: 'lan', uniqueId: 'HOST-UUID-1', paired: true }
    ],
    lanHosts: [],
    providerPeers: [
      {
        providerId: 'tailscale',
        enabled: true,
        relayPreferenceRank: 100,
        peers: [{ ip: '100.64.0.10', hostname: 'Studio-sl-server', uniqueId: 'HOST-UUID-1', online: true, sideLanternHost: true, connectionMode: 'direct', directIpFamily: 'ipv4' }]
      }
    ]
  });

  assert.equal(lanFailover.length, 1);
  assert.equal(lanFailover[0].route, 'tailscale');
  assert.equal(lanFailover[0].providerId, 'tailscale');
  assert.equal(lanFailover[0].address, '100.64.0.10');
  assert.equal(lanFailover[0].online, true);
  assert.equal(lanFailover[0].paired, true);
});

test('client-store migrates legacy tailscale entries and supports generic remote/mesh routes', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'sl-store-mesh-'));
  try {
    await fs.writeFile(path.join(dir, 'client-state.json'), JSON.stringify({
      hosts: [
        { id: 'legacy-ts', name: 'Legacy', address: '100.64.0.10', port: 47989, route: 'tailscale', paired: true }
      ]
    }));

    const store = createClientStore({ dataDirectory: dir });
    const loaded = await store.load();
    assert.equal(loaded.hosts.length, 1);
    assert.equal(loaded.hosts[0].route, 'tailscale');
    assert.equal(loaded.hosts[0].providerId, 'tailscale');

    const normalizedMesh = normalizeHostEntry({
      name: 'EasyTier PC',
      address: '10.126.126.2',
      port: 47989,
      route: 'mesh:easytier'
    });
    assert.equal(normalizedMesh.route, 'remote');
    assert.equal(normalizedMesh.providerId, 'easytier');

    // Regression (P1): Persisting a non-Tailscale overlay host preserves providerId & uniqueId across upsert and reload
    const upserted = await store.upsertHost({
      id: 'mesh:easytier:10.126.126.2:47989',
      name: 'EasyTier PC',
      address: '10.126.126.2',
      port: 47989,
      httpsPort: 47984,
      route: 'remote',
      providerId: 'easytier',
      uniqueId: 'HOST-UUID-ET',
      platform: 'windows',
      manual: false
    });
    assert.equal(upserted.providerId, 'easytier');
    assert.equal(upserted.uniqueId, 'HOST-UUID-ET');

    // Partial upsert without providerId on an overlay route must not wipe out providerId
    const updatedWithoutProvider = await store.upsertHost({
      id: upserted.id,
      name: 'EasyTier PC',
      address: '10.126.126.2',
      port: 47989,
      route: 'remote'
    });
    assert.equal(updatedWithoutProvider.providerId, 'easytier');

    const reloadedStore = createClientStore({ dataDirectory: dir });
    const reloaded = await reloadedStore.load();
    const persistedEt = reloaded.hosts.find((h) => h.id === upserted.id);
    assert.ok(persistedEt);
    assert.equal(persistedEt.route, 'remote');
    assert.equal(persistedEt.providerId, 'easytier');
    assert.equal(persistedEt.uniqueId, 'HOST-UUID-ET');

    const settings = { bitrateKbps: 50000, remoteBitrateKbps: 18000 };
    assert.equal(resolveStreamBitrateKbps(settings, 'tailscale'), 18000);
    assert.equal(resolveStreamBitrateKbps(settings, 'remote'), 18000);
    assert.equal(resolveStreamBitrateKbps(settings, 'mesh:easytier'), 18000);
    assert.equal(resolveStreamBitrateKbps(settings, 'lan'), 50000);
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test('player-controller applies overlay packet sizing and 6 Mbps relay cap for any overlay route', async () => {
  assert.equal(resolvePacketSize({ route: 'remote', hostAddress: '10.126.126.1' }), OVERLAY_PACKET_SIZE);
  assert.equal(resolvePacketSize({ route: 'overlay', hostAddress: '10.126.126.1' }), OVERLAY_PACKET_SIZE);
  assert.equal(resolvePacketSize({ route: 'mesh:easytier', hostAddress: '10.126.126.1' }), OVERLAY_PACKET_SIZE);
  assert.equal(resolvePacketSize({ route: 'tailscale', hostAddress: '100.64.0.21' }), REMOTE_PACKET_SIZE);
  assert.equal(resolvePacketSize({ route: 'wan', hostAddress: '101.67.158.80' }), WAN_PACKET_SIZE);
  assert.equal(resolvePacketSize({ route: 'lan', hostAddress: '192.168.1.50' }), LAN_PACKET_SIZE);

  const relayPlan = await resolveLaunchNetworkPlan({
    route: 'remote',
    targetIp: '10.126.126.1',
    initialConnectionMode: 'relay',
    configuredBitrateKbps: 30000,
    waitForDirect: async () => ({ connectionMode: 'relay' })
  });
  assert.equal(relayPlan.relayMode, true);
  assert.equal(relayPlan.relayBitrateCapped, true);
  assert.equal(relayPlan.effectiveBitrateKbps, RELAY_SAFE_BITRATE_KBPS);
  assert.equal(relayPlan.packetSize, OVERLAY_PACKET_SIZE);
});
