const { createTailscaleController, formatTailscaleHostname } = require('../tailscale.cjs');

const PROVIDER_ID = 'tailscale';
const DEFAULT_OVERLAY_MAX_PACKETSIZE = 1168;
const CLIENT_MTU_PACKET_CAP = 1024;
const RELAY_PREFERENCE_RANK = 100;

function isTailscaleCgnatIpv4(address) {
  const match = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(String(address || '').trim());
  if (!match) return false;
  const octets = match.slice(1).map(Number);
  if (octets.some((octet) => octet < 0 || octet > 255)) return false;
  return octets[0] === 100 && octets[1] >= 64 && octets[1] <= 127;
}

function isTailscaleUlaIpv6(address) {
  const trimmed = String(address || '').trim().toLowerCase();
  const unwrapped = trimmed.startsWith('[') && trimmed.endsWith(']') ? trimmed.slice(1, -1) : trimmed;
  return unwrapped.startsWith('fd7a:115c:a1e0:');
}

function isTailscaleAddress(address) {
  return isTailscaleCgnatIpv4(address) || isTailscaleUlaIpv6(address);
}

const TAILSCALE_CAPABILITIES = Object.freeze({
  id: PROVIDER_ID,
  displayName: 'Tailscale',
  authType: 'oauth',
  supportsRelay: true,
  supportsPeerDiscovery: true,
  mtuPacketCap: CLIENT_MTU_PACKET_CAP,
  relayPreferenceRank: RELAY_PREFERENCE_RANK
});

function createUnavailableController() {
  return {
    getState: () => ({
      available: false,
      enabled: false,
      hostingEnabled: false,
      phase: 'stopped',
      ip: '',
      dnsName: '',
      hostname: 'SideLantern',
      connectionMode: '',
      directIpFamily: '',
      wgPort: 0,
      authUrl: '',
      peers: [],
      activeTarget: null,
      error: null
    }),
    load: async () => {},
    setEnabled: async () => { throw new Error('当前环境不支持内置 Tailscale 远程访问。'); },
    setHosting: async () => {},
    refreshPeers: async () => [],
    probeHost: async () => ({ ok: false, error: '当前环境不支持内置 Tailscale。' }),
    warmupPeers: () => false,
    waitForDirect: async (targetIp = '') => ({ targetIp, connectionMode: '', relay: '', directIpFamily: '' }),
    selectTarget: async () => { throw new Error('当前环境不支持内置 Tailscale。'); },
    setTargetRtspKey: async () => { throw new Error('当前环境不支持内置 Tailscale。'); },
    clearTarget: async () => {},
    login: async () => { throw new Error('当前环境不支持内置 Tailscale 远程访问。'); },
    logout: async () => { throw new Error('当前环境不支持内置 Tailscale 远程访问。'); },
    teardown: async () => {}
  };
}

/**
 * Wraps desktop/lib/tailscale.cjs behind the normalized MeshProvider contract.
 */
function createTailscaleProvider(options = {}) {
  const {
    controller: injectedController,
    available = true,
    onChange = () => {},
    ...controllerOptions
  } = options;

  let providerRef = null;
  const controller = injectedController || (
    available && typeof controllerOptions.binaryPath === 'string' && controllerOptions.binaryPath.length > 0
      ? createTailscaleController({
          ...controllerOptions,
          onChange: () => {
            if (providerRef) onChange(providerRef.getState(), providerRef);
          }
        })
      : createUnavailableController()
  );

  function getState() {
    const raw = controller.getState();
    const peers = Array.isArray(raw.peers)
      ? raw.peers.map((peer) => ({
          ...peer,
          providerId: PROVIDER_ID
        }))
      : [];
    return {
      ...raw,
      providerId: PROVIDER_ID,
      displayName: TAILSCALE_CAPABILITIES.displayName,
      authType: TAILSCALE_CAPABILITIES.authType,
      selfIp: raw.ip || '',
      selfDnsName: raw.dnsName || '',
      peers
    };
  }

  function getOverlayEndpoint() {
    const raw = controller.getState();
    if (raw.phase !== 'running' || !raw.ip) {
      return null;
    }
    return {
      provider: PROVIDER_ID,
      ip: raw.ip,
      dnsName: raw.dnsName || '',
      cidr: '',
      maxPacketSize: DEFAULT_OVERLAY_MAX_PACKETSIZE
    };
  }

  providerRef = {
    ...TAILSCALE_CAPABILITIES,
    getCapabilities: () => ({ ...TAILSCALE_CAPABILITIES }),
    getState,
    getOverlayEndpoint,
    matchesAddress: isTailscaleAddress,
    load: () => controller.load(),
    setEnabled: (enabled) => controller.setEnabled(enabled),
    setHosting: (enabled, basePort) => controller.setHosting(enabled, basePort),
    refreshPeers: () => controller.refreshPeers(),
    probeHost: (params) => controller.probeHost(params),
    warmupPeers: (targetIps) => controller.warmupPeers(targetIps),
    waitForDirect: (targetIp, timeoutMs) => controller.waitForDirect(targetIp, timeoutMs),
    selectTarget: (params) => controller.selectTarget(params),
    setTargetRtspKey: (riKeyHex) => controller.setTargetRtspKey(riKeyHex),
    clearTarget: () => controller.clearTarget(),
    beginAuth: () => controller.login(),
    login: () => controller.login(),
    logout: () => controller.logout(),
    teardown: () => controller.teardown()
  };

  return providerRef;
}

module.exports = {
  PROVIDER_ID,
  TAILSCALE_CAPABILITIES,
  createTailscaleProvider,
  formatTailscaleHostname,
  isTailscaleAddress,
  isTailscaleCgnatIpv4,
  isTailscaleUlaIpv6
};
