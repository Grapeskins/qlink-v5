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
