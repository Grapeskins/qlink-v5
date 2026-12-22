const {
  createEasyTierController,
  decodeInviteToken,
  encodeInviteToken,
  formatEasyTierHostname
} = require('../easytier.cjs');

const PROVIDER_ID = 'easytier';
const DEFAULT_OVERLAY_CIDR = '10.126.126.0/24';
const DEFAULT_OVERLAY_MAX_PACKETSIZE = 1168;
const CLIENT_MTU_PACKET_CAP = 1024;
const RELAY_PREFERENCE_RANK = 50;

function parseIpv4ToUint32(address) {
  const match = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(String(address || '').trim());
  if (!match) return null;
  const octets = match.slice(1).map(Number);
  if (octets.some((octet) => octet < 0 || octet > 255)) return null;
  return (((octets[0] << 24) >>> 0) + (octets[1] << 16) + (octets[2] << 8) + octets[3]) >>> 0;
}

function parseIpv4Cidr(cidr) {
  const match = /^(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})\/(\d{1,2})$/.exec(String(cidr || '').trim());
  if (!match) return null;
  const ipInt = parseIpv4ToUint32(match[1]);
  const prefix = Number(match[2]);
  if (ipInt === null || !Number.isInteger(prefix) || prefix < 0 || prefix > 32) return null;
  const mask = prefix === 0 ? 0 : ((0xffffffff << (32 - prefix)) >>> 0);
  return { network: (ipInt & mask) >>> 0, mask };
}

function isIpv4InCidr(address, cidr) {
  const ipInt = parseIpv4ToUint32(address);
  if (ipInt === null) return false;
  const parsed = parseIpv4Cidr(cidr);
  if (!parsed) return false;
  return ((ipInt & parsed.mask) >>> 0) === parsed.network;
}

const EASYTIER_CAPABILITIES = Object.freeze({
  id: PROVIDER_ID,
  displayName: 'EasyTier',
  authType: 'shared_secret',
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
      signalingConnected: false,
      ip: '',
      cidr: '',
      hostname: 'QLink',
      connectionMode: '',
      directIpFamily: '',
      relay: '',
      networkName: '',
      hasCredentials: false,
      customPeers: [],
      effectivePeers: [],
      peers: [],
      activeTarget: null,
      error: null
    }),
    load: async () => {},
    setEnabled: async () => { throw new Error('当前环境不支持内置 EasyTier 远程访问。'); },
    setHosting: async () => {},
    refreshPeers: async () => [],
    probeHost: async () => ({ ok: false, error: '当前环境不支持内置 EasyTier。' }),
    warmupPeers: () => false,
    waitForDirect: async (targetIp = '') => ({ targetIp, connectionMode: '', relay: '', directIpFamily: '', rttMs: 0 }),
    selectTarget: async () => { throw new Error('当前环境不支持内置 EasyTier。'); },
    setTargetRtspKey: async () => { throw new Error('当前环境不支持内置 EasyTier。'); },
    clearTarget: async () => {},
    getInviteToken: async () => { throw new Error('当前环境不支持内置 EasyTier 远程访问。'); },
    importInviteToken: async () => { throw new Error('当前环境不支持内置 EasyTier 远程访问。'); },
    regenerateCredentials: async () => { throw new Error('当前环境不支持内置 EasyTier 远程访问。'); },
    setCustomPeers: async () => { throw new Error('当前环境不支持内置 EasyTier 远程访问。'); },
    teardown: async () => {}
  };
}

/**
 * Wraps desktop/lib/easytier.cjs behind the normalized MeshProvider contract.
 */
function createEasyTierProvider(options = {}) {
  const {
    controller: injectedController,
    available = true,
    onChange = () => {},
    ...controllerOptions
  } = options;

  let providerRef = null;
  const controller = injectedController || (
    available && typeof controllerOptions.binaryPath === 'string' && controllerOptions.binaryPath.length > 0
      ? createEasyTierController({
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
      displayName: EASYTIER_CAPABILITIES.displayName,
      authType: EASYTIER_CAPABILITIES.authType,
      selfIp: raw.ip || '',
      selfDnsName: '',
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
      dnsName: '',
      cidr: raw.cidr || DEFAULT_OVERLAY_CIDR,
      maxPacketSize: DEFAULT_OVERLAY_MAX_PACKETSIZE
    };
  }

  function matchesAddress(address) {
    const trimmed = String(address || '').trim();
    if (!trimmed) return false;
    const raw = controller.getState();
    const activeCidr = raw.cidr || DEFAULT_OVERLAY_CIDR;
    if (isIpv4InCidr(trimmed, activeCidr)) return true;
    if (raw.cidr && raw.cidr !== DEFAULT_OVERLAY_CIDR && isIpv4InCidr(trimmed, DEFAULT_OVERLAY_CIDR)) {
      return true;
    }
    if (raw.ip && raw.ip.trim().toLowerCase() === trimmed.toLowerCase()) return true;
    if (Array.isArray(raw.peers)) {
      return raw.peers.some((peer) => peer?.ip && peer.ip.trim().toLowerCase() === trimmed.toLowerCase());
    }
    return false;
  }

  providerRef = {
    ...EASYTIER_CAPABILITIES,
    getCapabilities: () => ({ ...EASYTIER_CAPABILITIES }),
    getState,
    getOverlayEndpoint,
    matchesAddress,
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
    getInviteToken: () => controller.getInviteToken(),
    getNetworkSecret: () => (typeof controller.getNetworkSecret === 'function' ? controller.getNetworkSecret() : ''),
    importInviteToken: (token) => controller.importInviteToken(token),
    regenerateCredentials: () => controller.regenerateCredentials(),
    setCustomPeers: (peers) => controller.setCustomPeers(peers),
    teardown: () => controller.teardown()
  };

  return providerRef;
}

module.exports = {
  DEFAULT_OVERLAY_CIDR,
  EASYTIER_CAPABILITIES,
  PROVIDER_ID,
  createEasyTierProvider,
  decodeInviteToken,
  encodeInviteToken,
  formatEasyTierHostname,
  isIpv4InCidr,
  parseIpv4Cidr,
  parseIpv4ToUint32
};
