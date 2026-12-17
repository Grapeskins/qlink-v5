package com.limelight.tailscale;

import com.limelight.network.MeshProvider;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;

import java.util.ArrayList;
import java.util.Collection;
import java.util.Collections;
import java.util.List;

/**
 * MeshProvider implementation backed by SideLantern's embedded tsnet-mobile TailscaleManager.
 */
public final class TailscaleProvider implements MeshProvider {
    public static final String PROVIDER_ID = "tailscale";
    private static final int RELAY_PREFERENCE_RANK = 100;

    private final TailscaleManager manager;

    public TailscaleProvider(TailscaleManager manager) {
        this.manager = manager;
    }

    public TailscaleManager getManager() {
        return manager;
    }

    @Override
    public String getId() {
        return PROVIDER_ID;
    }

    @Override
    public String getDisplayName() {
        return "Tailscale";
    }

    @Override
    public MeshRoute.AuthType getAuthType() {
        return MeshRoute.AuthType.OAUTH;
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
        return mapPhase(manager.getState().phase);
    }

    @Override
    public String getSelfIp() {
        return manager.getState().ip;
    }

    @Override
    public List<MeshRoute.Peer> getPeers() {
        List<TailscaleState.Peer> rawPeers = manager.getState().peers;
        if (rawPeers == null || rawPeers.isEmpty()) {
            return Collections.emptyList();
        }
        List<MeshRoute.Peer> result = new ArrayList<>(rawPeers.size());
        for (TailscaleState.Peer p : rawPeers) {
            result.add(new MeshRoute.Peer(
                    PROVIDER_ID,
                    p.id,
                    p.hostname,
                    p.dnsName,
                    p.ip,
                    p.os,
                    p.online,
                    p.isSideLantern,
                    p.basePort,
                    p.hasDiscoveredBasePort,
                    p.connectionMode,
                    p.relay,
                    0,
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
        String host = NetworkRouter.hostOnly(addressPortString);
        return TailscaleState.isTailscaleIp(host);
    }

    @Override
    public boolean probeHost(String targetIp, int basePort, int timeoutMs) {
        return manager.probeHostBlocking(targetIp, basePort, timeoutMs);
    }

    @Override
    public boolean selectTarget(String targetIp, int basePort) {
        try {
            manager.setTargetBlocking(targetIp, basePort);
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    @Override
    public void clearTarget() {
        manager.clearTarget();
    }

    @Override
    public boolean isProxyingLoopback() {
        TailscaleState st = manager.getState();
        return TailscaleState.PHASE_RUNNING.equals(st.phase)
                && manager.getActiveTargetIp() != null
                && !manager.getActiveTargetIp().isEmpty();
    }

    @Override
    public boolean mayHoldLoopbackPorts() {
        TailscaleState st = manager.getState();
        String activeIp = manager.getActiveTargetIp();
        return (activeIp != null && !activeIp.isEmpty())
                || (st.targetIp != null && !st.targetIp.isEmpty())
                || TailscaleState.PHASE_RECOVERING.equals(st.phase);
    }

    public static MeshRoute.Phase mapPhase(String phase) {
        if (TailscaleState.PHASE_STARTING.equals(phase)) return MeshRoute.Phase.STARTING;
        if (TailscaleState.PHASE_RECOVERING.equals(phase)) return MeshRoute.Phase.RECOVERING;
        if (TailscaleState.PHASE_NEEDS_LOGIN.equals(phase) || TailscaleState.PHASE_NEEDS_MACHINE_AUTH.equals(phase)) {
            return MeshRoute.Phase.NEEDS_AUTH;
        }
        if (TailscaleState.PHASE_RUNNING.equals(phase)) return MeshRoute.Phase.RUNNING;
        if (TailscaleState.PHASE_ERROR.equals(phase)) return MeshRoute.Phase.ERROR;
        return MeshRoute.Phase.STOPPED;
    }
}
