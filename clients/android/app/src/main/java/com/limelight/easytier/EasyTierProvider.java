package com.limelight.easytier;

import com.limelight.network.MeshProvider;
import com.limelight.network.MeshRoute;

import java.util.ArrayList;
import java.util.Collection;
import java.util.Collections;
import java.util.List;

/**
 * {@link MeshProvider} implementation backed by SideLantern's embedded pure-userspace
 * EasyTier mobile engine ({@link EasyTierManager}).
 *
 * Relay preference rank is 50 (secondary to Tailscale's 100), while direct P2P paths
 * compete purely on RTT across providers in {@link com.limelight.network.RouteArbitrator}.
 */
public final class EasyTierProvider implements MeshProvider {
    public static final String PROVIDER_ID = "easytier";
    public static final int RELAY_PREFERENCE_RANK = 50;

    private final EasyTierManager manager;

    public EasyTierProvider(EasyTierManager manager) {
        this.manager = manager;
    }

    public EasyTierManager getManager() {
        return manager;
    }

    @Override
    public String getId() {
        return PROVIDER_ID;
    }

    @Override
    public String getDisplayName() {
        return "EasyTier";
    }

    @Override
    public MeshRoute.AuthType getAuthType() {
        return MeshRoute.AuthType.SHARED_SECRET;
    }

    @Override
    public boolean supportsRelay() {
        return true;
    }

    @Override
    public boolean supportsPeerDiscovery() {
        return true;
    }

    @Override
    public int getMtuPacketCap() {
        return MeshRoute.DEFAULT_MTU_PACKET_CAP;
    }

    @Override
    public int getRelayPreferenceRank() {
        return RELAY_PREFERENCE_RANK;
    }

    @Override
    public boolean isEnabled() {
        return manager.isEnabled();
    }

    @Override
    public MeshRoute.Phase getPhase() {
        return mapPhase(manager.getState());
    }

    @Override
    public String getSelfIp() {
        return manager.getState().ip;
    }

    @Override
    public List<MeshRoute.Peer> getPeers() {
        List<EasyTierState.Peer> rawPeers = manager.getState().peers;
        if (rawPeers == null || rawPeers.isEmpty()) {
            return Collections.emptyList();
        }
        List<MeshRoute.Peer> result = new ArrayList<>(rawPeers.size());
        for (EasyTierState.Peer p : rawPeers) {
            result.add(new MeshRoute.Peer(
                    PROVIDER_ID,
                    p.id,
                    p.hostname,
                    "",
                    p.ip,
                    p.os,
                    p.online,
                    p.isSideLantern,
                    p.basePort,
                    p.hasDiscoveredBasePort,
                    p.connectionMode,
                    p.relay,
                    p.rttMs,
                    p.uniqueId));
        }
        return Collections.unmodifiableList(result);
    }

    @Override
    public void startIfEnabled() {
        manager.startIfEnabled();
    }

    @Override
    public void setEnabled(boolean enabled) {
        manager.setEnabled(enabled);
    }

    @Override
    public void resumeIfNeeded() {
        manager.recoverIfNeeded();
    }

    @Override
    public void refreshPeers() {
        manager.refreshPeers();
    }

    @Override
    public void warmupPeers(Collection<String> targetIps) {
        manager.warmupPeers(targetIps);
    }

    @Override
    public String waitForDirect(String targetIp, int timeoutMs) {
        return manager.waitForDirect(targetIp, timeoutMs);
    }

    @Override
    public String getConnectionMode(String targetIp) {
        return manager.getPeerConnectionMode(targetIp);
    }

    @Override
    public boolean isOverlayAddress(String addressPortString) {
        return manager.getState().isOverlayAddress(addressPortString);
    }

    @Override
    public boolean probeHost(String targetIp, int basePort, int timeoutMs) {
        return manager.probeHost(targetIp, basePort, timeoutMs);
    }

    @Override
    public boolean selectTarget(String targetIp, int basePort) {
        return manager.selectTarget(targetIp, basePort);
    }

    @Override
    public void clearTarget() {
        manager.clearTarget();
    }

    @Override
    public boolean isProxyingLoopback() {
        EasyTierState st = manager.getState();
        String activeIp = manager.getActiveTargetIp();
        return st.isConnected() && (!st.targetIp.isEmpty() || (activeIp != null && !activeIp.isEmpty()));
    }

    @Override
    public boolean mayHoldLoopbackPorts() {
        EasyTierState st = manager.getState();
        String activeIp = manager.getActiveTargetIp();
        return (activeIp != null && !activeIp.isEmpty())
                || !st.targetIp.isEmpty()
                || st.phase == EasyTierState.Phase.RECONNECTING;
    }

    /**
     * Maps {@link EasyTierState} into {@link MeshRoute.Phase}, enforcing the real signaling
     * connectivity gate: {@link MeshRoute.Phase#RUNNING} is ONLY reported when
     * {@link EasyTierState#isConnected()} is true.
     */
    public static MeshRoute.Phase mapPhase(EasyTierState state) {
        if (state == null) {
            return MeshRoute.Phase.STOPPED;
        }
        switch (state.phase) {
            case RUNNING:
                return state.isConnected() ? MeshRoute.Phase.RUNNING : MeshRoute.Phase.STARTING;
            case STARTING:
                return MeshRoute.Phase.STARTING;
            case RECONNECTING:
                return MeshRoute.Phase.RECOVERING;
            case ERROR:
                return MeshRoute.Phase.ERROR;
            case STOPPED:
            default:
                return MeshRoute.Phase.STOPPED;
        }
    }
}
