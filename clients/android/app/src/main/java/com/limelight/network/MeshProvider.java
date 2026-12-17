package com.limelight.network;

import java.util.Collection;
import java.util.List;

/**
 * Normalized contract for pluggable encrypted mesh networking backends (Tailscale, EasyTier, etc.).
 */
public interface MeshProvider {
    String getId();
    String getDisplayName();
    MeshRoute.AuthType getAuthType();
    boolean supportsRelay();
    boolean supportsPeerDiscovery();
    int getMtuPacketCap();
    int getRelayPreferenceRank();

    boolean isEnabled();
    MeshRoute.Phase getPhase();
    String getSelfIp();
    List<MeshRoute.Peer> getPeers();

    void startIfEnabled();
    void setEnabled(boolean enabled);
    void resumeIfNeeded();
    void refreshPeers();
    void warmupPeers(Collection<String> targetIps);
    String waitForDirect(String targetIp, int timeoutMs);
    String getConnectionMode(String targetIp);
    boolean isOverlayAddress(String addressPortString);
    boolean probeHost(String targetIp, int basePort, int timeoutMs);
    boolean selectTarget(String targetIp, int basePort);
    void clearTarget();
    boolean isProxyingLoopback();

    /**
     * Returns true when this provider may currently hold or be restoring the shared 127.0.0.1
     * GameStream loopback ports (even during recovery or before NetworkRouter.activeProviderId updates).
     */
    default boolean mayHoldLoopbackPorts() {
        return isProxyingLoopback();
    }
}
