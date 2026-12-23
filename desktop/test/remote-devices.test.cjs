const assert = require('node:assert/strict');
const { test } = require('node:test');
const { mergeRemoteDevices } = require('../lib/remote-devices.cjs');

test('mergeRemoteDevices merges saved, LAN, and Tailscale hosts while skipping self', () => {
  const devices = mergeRemoteDevices({
    localAddresses: ['192.168.1.36', '100.64.0.10'],
    localPort: 47989,
    tailscaleEnabled: true,
    savedHosts: [
      { id: 'host:1', name: 'STUDIO-PC', address: '192.168.1.28', port: 47989, route: 'lan', paired: true, platform: 'windows', lastConnectedAt: 200 },
      { id: 'host:2', name: 'Office Custom', address: '10.0.0.5', port: 48989, route: 'manual', paired: false, manual: true }
    ],
    lanHosts: [
      { id: 'lan:192.168.1.36:47989', name: 'Self', address: '192.168.1.36', port: 47989 },
      { id: 'lan:192.168.1.28:47989', name: 'STUDIO-PC', address: '192.168.1.28', port: 47989 }
    ],
    tailscalePeers: [
      { id: 'self', hostname: 'my-mac-sl-server', ip: '100.64.0.10', os: 'macos', online: true, sideLanternHost: true },
      { id: 'p1', hostname: 'mac-mini-sl-server', ip: '100.64.0.27', os: 'macOS', online: true, sideLanternHost: true, connectionMode: 'direct' },
      { id: 'p2', hostname: 'iphone-16', ip: '100.64.0.99', os: 'iOS', online: true, sideLanternHost: false }
    ]
  });

  // Self LAN & self Tailscale & non-desktop iPhone should be excluded
  assert.equal(devices.length, 3);
  const studio = devices.find(d => d.address === '192.168.1.28');
  assert.equal(studio.id, 'host:1');
  assert.equal(studio.paired, true);
  assert.equal(studio.online, true);
  assert.equal(studio.route, 'lan');

  const mini = devices.find(d => d.address === '100.64.0.27');
  assert.equal(mini.name, 'mac-mini');
  assert.equal(mini.route, 'tailscale');
  assert.equal(mini.connectionMode, 'direct');
  assert.equal(mini.platform, 'macos');

  const custom = devices.find(d => d.address === '10.0.0.5');
  assert.equal(custom.port, 48989);
  assert.equal(custom.manual, true);
});

test('mergeRemoteDevices propagates directIpFamily for Tailscale peers including merged saved hosts', () => {
  const devices = mergeRemoteDevices({
    localAddresses: ['100.64.0.10'],
    localPort: 47989,
    tailscaleEnabled: true,
    savedHosts: [
      { id: 'host:v6', name: 'Home PC', address: '100.64.0.21', port: 47989, route: 'tailscale', paired: true, platform: 'windows' }
    ],
    tailscalePeers: [
      { id: 'p1', hostname: 'home-pc-sl-server', ip: '100.64.0.21', os: 'windows', online: true, sideLanternHost: true, connectionMode: 'direct', directIpFamily: 'ipv6' },
      { id: 'p2', hostname: 'studio-v4-sl-server', ip: '100.64.0.22', os: 'macOS', online: true, sideLanternHost: true, connectionMode: 'direct', directIpFamily: 'ipv4' },
      { id: 'p3', hostname: 'legacy-sl-server', ip: '100.64.0.23', os: 'windows', online: true, sideLanternHost: true, connectionMode: 'direct' },
      { id: 'p4', hostname: 'relay-sl-server', ip: '100.64.0.24', os: 'windows', online: true, sideLanternHost: true, connectionMode: 'relay', directIpFamily: 'ipv6' }
    ]
  });

  const byAddr = Object.fromEntries(devices.map((d) => [d.address, d]));
  assert.equal(byAddr['100.64.0.21'].id, 'host:v6');
  assert.equal(byAddr['100.64.0.21'].connectionMode, 'direct');
  assert.equal(byAddr['100.64.0.21'].directIpFamily, 'ipv6');

  assert.equal(byAddr['100.64.0.22'].connectionMode, 'direct');
  assert.equal(byAddr['100.64.0.22'].directIpFamily, 'ipv4');

  assert.equal(byAddr['100.64.0.23'].connectionMode, 'direct');
  assert.equal(byAddr['100.64.0.23'].directIpFamily, '');

  assert.equal(byAddr['100.64.0.24'].connectionMode, 'relay');
  assert.equal(byAddr['100.64.0.24'].directIpFamily, '');

  // Reachable LAN host must never inherit Tailscale connectionMode/directIpFamily
  const lanMerged = mergeRemoteDevices({
    localAddresses: ['192.168.1.36'],
    localPort: 47989,
    tailscaleEnabled: true,
    savedHosts: [
      { id: 'host:lan', name: 'LAN Box', address: '192.168.1.50', port: 47989, route: 'lan', paired: true }
    ],
    lanHosts: [
      { id: 'lan:192.168.1.50:47989', name: 'LAN Box', address: '192.168.1.50', port: 47989 }
    ],
    tailscalePeers: [
      { id: 'p-lan', hostname: 'lan-box-sl-server', ip: '192.168.1.50', os: 'windows', online: true, sideLanternHost: true, connectionMode: 'direct', directIpFamily: 'ipv6' }
    ]
  });
  assert.equal(lanMerged[0].route, 'lan');
  assert.equal(lanMerged[0].connectionMode, '');
  assert.equal(lanMerged[0].directIpFamily, '');
});

test('mergeRemoteDevices uses advertised custom basePort for Tailscale peers and falls back to 47989', () => {
  const merged = mergeRemoteDevices({
    localAddresses: ['192.168.1.36', '100.64.0.10'],
    localPort: 48989,
    tailscaleEnabled: true,
    tailscalePeers: [
      { id: 'p-custom', hostname: 'studio-pc-sl-server', ip: '100.64.0.21', os: 'windows', online: true, sideLanternHost: true, basePort: 48989, connectionMode: 'direct' },
      { id: 'p-legacy', hostname: 'mac-mini-sl-server', ip: '100.64.0.22', os: 'macos', online: true, sideLanternHost: true, connectionMode: 'relay' }
    ]
  });

  const custom = merged.find(d => d.address === '100.64.0.21');
  assert.equal(custom.id, 'ts:100.64.0.21:48989');
  assert.equal(custom.port, 48989);
  assert.equal(custom.httpsPort, 48984);

  const legacy = merged.find(d => d.address === '100.64.0.22');
  assert.equal(legacy.id, 'ts:100.64.0.22:47989');
  assert.equal(legacy.port, 47989);
  assert.equal(legacy.httpsPort, 47984);
});

test('mergeRemoteDevices merges Tailscale paired host with EasyTier peer sharing uniqueId (Tailscale off, EasyTier on)', () => {
  const devices = mergeRemoteDevices({
    localAddresses: ['192.168.1.36', '10.126.126.2'],
    localPort: 47989,
    savedHosts: [
      {
        id: 'ts:100.64.0.21:47989',
        name: 'StudioPC',
        address: '100.64.0.21',
        port: 47989,
        httpsPort: 47984,
        route: 'tailscale',
        providerId: 'tailscale',
        uniqueId: 'ABC-123-HOST',
        platform: 'windows',
        paired: true,
        lastConnectedAt: 500
      }
    ],
    providerPeers: [
      {
        providerId: 'tailscale',
        enabled: false,
        relayPreferenceRank: 100,
        peers: []
      },
      {
        providerId: 'easytier',
        enabled: true,
        relayPreferenceRank: 50,
        peers: [
          {
            id: '42',
            hostname: 'StudioPC-sl-server',
            ip: '10.126.126.1',
            online: true,
            sideLanternHost: true,
            basePort: 47989,
            uniqueId: 'abc-123-host',
            connectionMode: 'direct',
            directIpFamily: 'ipv4',
            rttMs: 14
          }
        ]
      }
    ]
  });

  assert.equal(devices.length, 1);
  assert.equal(devices[0].id, 'ts:100.64.0.21:47989');
  assert.equal(devices[0].paired, true);
  assert.equal(devices[0].online, true);
  assert.equal(devices[0].providerId, 'easytier');
  assert.equal(devices[0].route, 'remote');
  assert.equal(devices[0].address, '10.126.126.1');
  assert.equal(devices[0].port, 47989);
  assert.equal(devices[0].connectionMode, 'direct');
  assert.equal(devices[0].rttMs, 14);
});

test('mergeRemoteDevices arbitrates best route when both Tailscale and EasyTier peers share uniqueId', () => {
  const devices = mergeRemoteDevices({
    localAddresses: ['100.64.0.10', '10.126.126.2'],
    localPort: 47989,
    savedHosts: [
      {
        id: 'ts:100.64.0.21:47989',
        name: 'StudioPC',
        address: '100.64.0.21',
        port: 47989,
        route: 'tailscale',
        providerId: 'tailscale',
        uniqueId: 'HOST-UUID-77',
        paired: true
      }
    ],
    providerPeers: [
      {
        providerId: 'tailscale',
        enabled: true,
        relayPreferenceRank: 100,
        peers: [
          {
            id: 'ts-1',
            hostname: 'StudioPC-sl-server',
            ip: '100.64.0.21',
            os: 'windows',
            online: true,
            sideLanternHost: true,
            basePort: 47989,
            uniqueId: 'HOST-UUID-77',
            connectionMode: 'relay',
            rttMs: 65
          }
        ]
      },
      {
        providerId: 'easytier',
        enabled: true,
        relayPreferenceRank: 50,
        peers: [
          {
            id: 'et-1',
            hostname: 'StudioPC-sl-server',
            ip: '10.126.126.1',
            online: true,
            sideLanternHost: true,
            basePort: 47989,
            uniqueId: 'host-uuid-77',
            connectionMode: 'direct',
            directIpFamily: 'ipv6',
            rttMs: 16
          }
        ]
      }
    ]
  });

  assert.equal(devices.length, 1);
  assert.equal(devices[0].id, 'ts:100.64.0.21:47989');
  assert.equal(devices[0].paired, true);
  assert.equal(devices[0].online, true);
  assert.equal(devices[0].providerId, 'easytier');
  assert.equal(devices[0].address, '10.126.126.1');
  assert.equal(devices[0].connectionMode, 'direct');
  assert.equal(devices[0].directIpFamily, 'ipv6');
  assert.equal(devices[0].rttMs, 16);
});

test('mergeRemoteDevices deduplicates legacy savedHosts entries sharing uniqueId and preserves paired id', () => {
  const devices = mergeRemoteDevices({
    savedHosts: [
      {
        id: 'mesh:easytier:10.126.126.1:47989',
        name: '10.126.126.1',
        address: '10.126.126.1',
        port: 47989,
        route: 'remote',
        providerId: 'easytier',
        uniqueId: 'LEGACY-UID-1',
        paired: false,
        lastConnectedAt: 100
      },
      {
        id: 'ts:100.64.0.21:47989',
        name: 'StudioPC',
        address: '100.64.0.21',
        port: 47989,
        route: 'tailscale',
        providerId: 'tailscale',
        uniqueId: 'legacy-uid-1',
        paired: true,
        lastConnectedAt: 300
      }
    ],
    providerPeers: [
      {
        providerId: 'easytier',
        enabled: true,
        relayPreferenceRank: 50,
        peers: [
          {
            id: 'et-1',
            hostname: 'StudioPC-sl-server',
            ip: '10.126.126.1',
            online: true,
            sideLanternHost: true,
            basePort: 47989,
            uniqueId: 'LEGACY-UID-1',
            connectionMode: 'direct',
            rttMs: 12
          }
        ]
      }
    ]
  });

  assert.equal(devices.length, 1);
  assert.equal(devices[0].id, 'ts:100.64.0.21:47989');
  assert.equal(devices[0].name, 'StudioPC');
  assert.equal(devices[0].paired, true);
  assert.equal(devices[0].online, true);
  assert.equal(devices[0].providerId, 'easytier');
  assert.equal(devices[0].address, '10.126.126.1');
  assert.equal(devices[0].lastConnectedAt, 300);
});

test('mergeRemoteDevices keeps coherent endpoint tuple when deduplicating offline legacy savedHosts', () => {
  // Scenario 1: [unpaired manual 192.168.1.99, paired tailscale 100.64.0.21] (same uniqueId, offline)
  const scenario1 = mergeRemoteDevices({
    savedHosts: [
      {
        id: 'host:manual-99',
        name: '192.168.1.99',
        address: '192.168.1.99',
        port: 47989,
        httpsPort: 47984,
        route: 'manual',
        providerId: '',
        uniqueId: 'SHARED-UID-A',
        paired: false,
        manual: true,
        lastConnectedAt: 100
      },
      {
        id: 'ts:100.64.0.21:47989',
        name: 'StudioPC',
        address: '100.64.0.21',
        port: 48989,
        httpsPort: 48984,
        route: 'tailscale',
        providerId: 'tailscale',
        uniqueId: 'shared-uid-a',
        paired: true,
        lastConnectedAt: 200
      }
    ],
    providerPeers: [
      { providerId: 'tailscale', enabled: true, relayPreferenceRank: 100, peers: [] }
    ]
  });

  assert.equal(scenario1.length, 1);
  assert.equal(scenario1[0].id, 'ts:100.64.0.21:47989');
  assert.equal(scenario1[0].name, 'StudioPC');
  assert.equal(scenario1[0].route, 'tailscale');
  assert.equal(scenario1[0].providerId, 'tailscale');
  assert.equal(scenario1[0].address, '100.64.0.21');
  assert.equal(scenario1[0].port, 48989);
  assert.equal(scenario1[0].httpsPort, 48984);
  assert.equal(scenario1[0].online, false);
  assert.equal(scenario1[0].paired, true);
  assert.equal(scenario1[0].manual, true);

  // Scenario 2: [unpaired easytier 10.126.126.1, paired manual 192.168.1.50] (same uniqueId, no live peer)
  const scenario2 = mergeRemoteDevices({
    savedHosts: [
      {
        id: 'mesh:easytier:10.126.126.1:47989',
        name: '10.126.126.1',
        address: '10.126.126.1',
        port: 47989,
        httpsPort: 47984,
        route: 'remote',
        providerId: 'easytier',
        uniqueId: 'SHARED-UID-B',
        paired: false,
        lastConnectedAt: 50
      },
      {
        id: 'manual:192.168.1.50:47989',
        name: 'HomeBox',
        address: '192.168.1.50',
        port: 47989,
        httpsPort: 47984,
        route: 'manual',
        providerId: '',
        uniqueId: 'shared-uid-b',
        paired: true,
        manual: true,
        lastConnectedAt: 400
      }
    ],
    providerPeers: [
      { providerId: 'easytier', enabled: true, relayPreferenceRank: 50, peers: [] }
    ]
  });

  assert.equal(scenario2.length, 1);
  assert.equal(scenario2[0].id, 'manual:192.168.1.50:47989');
  assert.equal(scenario2[0].name, 'HomeBox');
  assert.equal(scenario2[0].route, 'manual');
  assert.equal(scenario2[0].providerId, '');
  assert.equal(scenario2[0].address, '192.168.1.50');
  assert.equal(scenario2[0].port, 47989);
  assert.equal(scenario2[0].httpsPort, 47984);
  assert.equal(scenario2[0].online, true);
  assert.equal(scenario2[0].paired, true);
  assert.equal(scenario2[0].manual, true);

  // Scenario 3 (reverse order): [paired tailscale 100.64.0.21, unpaired manual 192.168.1.99] must stay offline + tailscale
  const scenario3 = mergeRemoteDevices({
    savedHosts: [
      {
        id: 'ts:100.64.0.21:47989',
        name: 'StudioPC',
        address: '100.64.0.21',
        port: 47989,
        route: 'tailscale',
        providerId: 'tailscale',
        uniqueId: 'SHARED-UID-C',
        paired: true
      },
      {
        id: 'host:manual-99',
        name: '192.168.1.99',
        address: '192.168.1.99',
        port: 47989,
        route: 'manual',
        providerId: '',
        uniqueId: 'shared-uid-c',
        paired: false,
        manual: true
      }
    ]
  });

  assert.equal(scenario3.length, 1);
  assert.equal(scenario3[0].id, 'ts:100.64.0.21:47989');
  assert.equal(scenario3[0].route, 'tailscale');
  assert.equal(scenario3[0].providerId, 'tailscale');
  assert.equal(scenario3[0].address, '100.64.0.21');
  assert.equal(scenario3[0].online, false);
  assert.equal(scenario3[0].paired, true);
});

test('mergeRemoteDevices auto-prefers verified WAN over EasyTier and rejects mismatched stale WAN probes', () => {
  const saved = [{
    id: 'mesh:easytier:10.126.126.1:47989',
    name: 'jarvis',
    address: '10.126.126.1',
    port: 47989,
    httpsPort: 47984,
    route: 'remote',
    providerId: 'easytier',
    publicHost: '101.67.158.80',
    preferredRoute: 'auto',
    uniqueId: 'JARVIS-UID',
    paired: true
  }];
  const peers = [{
    providerId: 'easytier',
    enabled: true,
    selfIp: '10.126.126.2',
    peers: [{ ip: '10.126.126.1', hostname: 'jarvis-sl-server', uniqueId: 'JARVIS-UID', online: true, sideLanternHost: true, connectionMode: 'direct', rttMs: 12 }]
  }];

  const autoWan = mergeRemoteDevices({
    savedHosts: saved,
    providerPeers: peers,
    publicProbes: { 'mesh:easytier:10.126.126.1:47989': { address: '101.67.158.80', reachable: true, rttMs: 10 } }
  });
  assert.equal(autoWan.length, 1);
  assert.equal(autoWan[0].route, 'wan');
  assert.equal(autoWan[0].address, '101.67.158.80');
  assert.equal(autoWan[0].connectionMode, 'direct');

  // Stale probe for an old IP must not mark updated publicHost as reachable
  const staleProbe = mergeRemoteDevices({
    savedHosts: saved,
    providerPeers: peers,
    publicProbes: { 'mesh:easytier:10.126.126.1:47989': { address: '198.51.100.99', reachable: true, rttMs: 10 } }
  });
  assert.equal(staleProbe[0].route, 'remote');
  assert.equal(staleProbe[0].providerId, 'easytier');
  assert.equal(staleProbe[0].address, '10.126.126.1');
});
