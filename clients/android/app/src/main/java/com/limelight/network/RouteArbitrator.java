package com.limelight.network;

import java.util.ArrayList;
import java.util.List;

/**
 * Pure deterministic route arbitrator across LAN, multiple mesh providers, and WAN.
 * Priority: LAN > Mesh Direct (lowest positive RTT -> sticky -> order) >
 *           Mesh Relay (highest relayPreferenceRank -> sticky -> order) > WAN > None.
 */
public final class RouteArbitrator {
    private RouteArbitrator() {}

    public static MeshRoute.Decision arbitrate(boolean lanReachable,
                                               List<MeshRoute.Candidate> candidates,
                                               boolean wanReachable,
                                               String lastProviderId) {
        if (lanReachable) {
            return new MeshRoute.Decision(MeshRoute.LAN, "", "", "", null);
        }

        List<MeshRoute.Candidate> onlineCandidates = new ArrayList<>();
        List<MeshRoute.Candidate> directCandidates = new ArrayList<>();
        if (candidates != null) {
            for (MeshRoute.Candidate c : candidates) {
                if (c == null || !c.online || c.providerId.isEmpty()) {
                    continue;
                }
                onlineCandidates.add(c);
                if ("direct".equals(c.connectionMode)) {
                    directCandidates.add(c);
                }
            }
        }

        String sticky = lastProviderId != null ? lastProviderId : "";

        if (!directCandidates.isEmpty()) {
            MeshRoute.Candidate best = directCandidates.get(0);
            for (int i = 1; i < directCandidates.size(); i++) {
                MeshRoute.Candidate cur = directCandidates.get(i);
                int bestRtt = best.rttMs > 0 ? best.rttMs : Integer.MAX_VALUE;
                int curRtt = cur.rttMs > 0 ? cur.rttMs : Integer.MAX_VALUE;
                if (curRtt < bestRtt) {
                    best = cur;
                } else if (curRtt == bestRtt
                        && !sticky.isEmpty()
                        && sticky.equals(cur.providerId)
                        && !sticky.equals(best.providerId)) {
                    best = cur;
                }
            }
            return new MeshRoute.Decision(MeshRoute.MESH_DIRECT, best.providerId, "direct", "", best.peer);
        }

        if (!onlineCandidates.isEmpty()) {
            MeshRoute.Candidate best = onlineCandidates.get(0);
            for (int i = 1; i < onlineCandidates.size(); i++) {
                MeshRoute.Candidate cur = onlineCandidates.get(i);
                if (cur.relayPreferenceRank > best.relayPreferenceRank) {
                    best = cur;
                } else if (cur.relayPreferenceRank == best.relayPreferenceRank
                        && !sticky.isEmpty()
                        && sticky.equals(cur.providerId)
                        && !sticky.equals(best.providerId)) {
                    best = cur;
                }
            }
            String mode = best.connectionMode.isEmpty() ? "relay" : best.connectionMode;
            return new MeshRoute.Decision(MeshRoute.MESH_RELAY, best.providerId, mode, best.relay, best.peer);
        }

        if (wanReachable) {
            return new MeshRoute.Decision(MeshRoute.WAN, "", "", "", null);
        }

        return new MeshRoute.Decision(MeshRoute.NONE, "", "", "", null);
    }
}
