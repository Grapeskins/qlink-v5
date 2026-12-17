package com.limelight.network;

import org.json.JSONException;
import org.json.JSONObject;

import java.util.Objects;

/**
 * Provider-agnostic routing and mesh data models shared across NetworkRouter and MeshProviders.
 * Pure Java for JVM unit testing.
 */
public enum MeshRoute {
    NONE,
    LAN,
    MESH_DIRECT,
    MESH_RELAY,
    WAN;

    public static final String MODE_DIRECT = "direct";
    public static final String MODE_RELAY = "relay";
    public static final String MODE_IDLE = "idle";
    public static final int DEFAULT_BASE_PORT = 47989;
    public static final int DEFAULT_MTU_PACKET_CAP = 1024;

    public boolean isMesh() {
        return this == MESH_DIRECT || this == MESH_RELAY;
    }

    public enum AuthType {
        NONE,
        OAUTH,
        LAN_ENROLL,
        SHARED_SECRET
    }

    public enum Phase {
        STOPPED,
        STARTING,
        RECOVERING,
        NEEDS_AUTH,
        RUNNING,
        ERROR
    }

    public static final class Peer {
        public final String providerId;
        public final String peerId;
        public final String hostname;
        public final String dnsName;
        public final String ip;
        public final String os;
        public final boolean online;
        public final boolean isSideLantern;
        public final int basePort;
        public final boolean hasDiscoveredBasePort;
        public final String connectionMode;
        public final String relay;
        public final int rttMs;
        public final String uniqueId;

        public Peer(String providerId,
                    String peerId,
                    String hostname,
                    String dnsName,
                    String ip,
                    String os,
                    boolean online,
                    boolean isSideLantern,
                    int basePort,
                    boolean hasDiscoveredBasePort,
                    String connectionMode,
                    String relay,
                    int rttMs) {
            this(providerId, peerId, hostname, dnsName, ip, os, online, isSideLantern,
                    basePort, hasDiscoveredBasePort, connectionMode, relay, rttMs, "");
        }

        public Peer(String providerId,
                    String peerId,
                    String hostname,
                    String dnsName,
                    String ip,
                    String os,
                    boolean online,
                    boolean isSideLantern,
                    int basePort,
                    boolean hasDiscoveredBasePort,
                    String connectionMode,
                    String relay,
                    int rttMs,
                    String uniqueId) {
            this.providerId = providerId != null ? providerId : "";
            this.peerId = peerId != null ? peerId : "";
            this.hostname = hostname != null ? hostname : "";
            this.dnsName = dnsName != null ? dnsName : "";
            this.ip = ip != null ? ip : "";
            this.os = os != null ? os : "";
            this.online = online;
            this.isSideLantern = isSideLantern;
            boolean validPort = basePort >= 1029 && basePort <= 65514;
            this.basePort = validPort ? basePort : DEFAULT_BASE_PORT;
            this.hasDiscoveredBasePort = hasDiscoveredBasePort && validPort;
            this.connectionMode = connectionMode != null ? connectionMode : "";
            this.relay = relay != null ? relay : "";
            this.rttMs = rttMs;
            this.uniqueId = uniqueId != null ? uniqueId.trim() : "";
        }
    }

    public static final class HostBinding {
        public final String providerId;
        public final String peerIp;
        public final String peerId;
        public final String hostname;
        public final int basePort;

        public HostBinding(String providerId, String peerIp, String peerId, String hostname, int basePort) {
            this.providerId = providerId != null ? providerId.trim() : "";
            this.peerIp = peerIp != null ? peerIp.trim() : "";
            this.peerId = peerId != null ? peerId.trim() : "";
            this.hostname = hostname != null ? hostname.trim() : "";
            this.basePort = (basePort >= 1029 && basePort <= 65514) ? basePort : DEFAULT_BASE_PORT;
        }

        public boolean isValid() {
            return !providerId.isEmpty() && !peerIp.isEmpty();
        }

        public JSONObject toJson() throws JSONException {
            JSONObject obj = new JSONObject();
            obj.put("providerId", providerId);
            obj.put("ip", peerIp);
            obj.put("peerId", peerId);
            obj.put("hostname", hostname);
            obj.put("basePort", basePort);
            return obj;
        }

        public static HostBinding fromJson(JSONObject obj, String providerId) {
            if (obj == null || providerId == null || providerId.trim().isEmpty()) {
                return null;
            }
            HostBinding binding = new HostBinding(
                    providerId,
                    obj.optString("ip", ""),
                    obj.optString("peerId", ""),
                    obj.optString("hostname", ""),
                    obj.optInt("basePort", DEFAULT_BASE_PORT));
            return binding.isValid() ? binding : null;
        }

        @Override
        public boolean equals(Object o) {
            if (this == o) return true;
            if (!(o instanceof HostBinding)) return false;
            HostBinding that = (HostBinding) o;
            return basePort == that.basePort
                    && providerId.equals(that.providerId)
                    && peerIp.equals(that.peerIp)
                    && peerId.equals(that.peerId)
                    && hostname.equals(that.hostname);
        }

        @Override
        public int hashCode() {
            return Objects.hash(providerId, peerIp, peerId, hostname, basePort);
        }
    }

    public static final class Candidate {
        public final String providerId;
        public final Peer peer;
        public final boolean online;
        public final String connectionMode;
        public final String relay;
        public final int rttMs;
        public final int relayPreferenceRank;

        public Candidate(String providerId,
                         Peer peer,
                         boolean online,
                         String connectionMode,
                         String relay,
                         int rttMs,
                         int relayPreferenceRank) {
            this.providerId = providerId != null ? providerId : "";
            this.peer = peer;
            this.online = online;
            this.connectionMode = connectionMode != null ? connectionMode.trim().toLowerCase() : "";
            this.relay = relay != null ? relay : "";
            this.rttMs = rttMs;
            this.relayPreferenceRank = relayPreferenceRank;
        }
    }

    public static final class Decision {
        public final MeshRoute route;
        public final String providerId;
        public final String connectionMode;
        public final String relay;
        public final Peer peer;

        public Decision(MeshRoute route, String providerId, String connectionMode, String relay, Peer peer) {
            this.route = route != null ? route : MeshRoute.NONE;
            this.providerId = providerId != null ? providerId : "";
            this.connectionMode = connectionMode != null ? connectionMode : "";
            this.relay = relay != null ? relay : "";
            this.peer = peer;
        }
    }
}
