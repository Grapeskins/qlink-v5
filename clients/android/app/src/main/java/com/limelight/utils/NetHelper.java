package com.limelight.utils;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkInfo;
import android.os.Build;

import com.limelight.tailscale.TailscaleState;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;

import java.net.InetAddress;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

public class NetHelper {
    public static final int OVERLAY_MAX_PACKET_SIZE = 1024;
    public static final int LAN_MAX_PACKET_SIZE = 1392;

    /**
     * Immutable numeric IP subnet prefix (e.g., 192.168.1.42/24) used for main-thread-safe
     * on-link LAN matching without performing DNS resolution.
     */
    public static final class SubnetPrefix {
        public final byte[] address;
        public final int prefixLength;

        public SubnetPrefix(byte[] address, int prefixLength) {
            this.address = address;
            this.prefixLength = prefixLength;
        }
    }

    public static boolean isActiveNetworkVpn(Context context) {
        if (context == null) {
            return false;
        }
        ConnectivityManager connMgr = (ConnectivityManager) context.getSystemService(Context.CONNECTIVITY_SERVICE);
        if (connMgr == null) {
            return false;
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Network activeNetwork = connMgr.getActiveNetwork();
            if (activeNetwork != null) {
                NetworkCapabilities netCaps = connMgr.getNetworkCapabilities(activeNetwork);
                if (netCaps != null) {
                    return netCaps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
                            !netCaps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN);
                }
            }
        }
        else {
            NetworkInfo activeNetworkInfo = connMgr.getActiveNetworkInfo();
            if (activeNetworkInfo != null) {
                return activeNetworkInfo.getType() == ConnectivityManager.TYPE_VPN;
            }
        }

        return false;
    }

    /**
     * Main-thread-safe check (zero DNS) for whether {@code hostAddress} is on-link on an
     * active non-VPN Wi-Fi or Ethernet interface (or is an mDNS {@code *.local} address
     * while a non-VPN Wi-Fi/Ethernet interface is active).
     */
    public static boolean isOnLinkLocalAddress(Context context, String hostAddress) {
        if (context == null || hostAddress == null || hostAddress.trim().isEmpty()) {
            return false;
        }
        ConnectivityManager connMgr = (ConnectivityManager) context.getSystemService(Context.CONNECTIVITY_SERVICE);
        if (connMgr == null) {
            return false;
        }
        List<SubnetPrefix> localSubnets = new ArrayList<>();
        boolean hasActiveLocalInterface = false;
        Network[] networks = connMgr.getAllNetworks();
        if (networks != null) {
            for (Network net : networks) {
                if (net == null) {
                    continue;
                }
                NetworkCapabilities caps = connMgr.getNetworkCapabilities(net);
                if (caps == null) {
                    continue;
                }
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                        || !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)) {
                    continue;
                }
                if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                        && !caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) {
                    continue;
                }
                LinkProperties lp = connMgr.getLinkProperties(net);
                if (lp == null) {
                    continue;
                }
                List<LinkAddress> linkAddresses = lp.getLinkAddresses();
                if (linkAddresses == null || linkAddresses.isEmpty()) {
                    continue;
                }
                hasActiveLocalInterface = true;
                for (LinkAddress linkAddress : linkAddresses) {
                    if (linkAddress == null) {
                        continue;
                    }
                    InetAddress addr = linkAddress.getAddress();
                    if (addr == null) {
                        continue;
                    }
                    byte[] raw = addr.getAddress();
                    int prefix = linkAddress.getPrefixLength();
                    if (raw != null && prefix > 0 && prefix <= raw.length * 8) {
                        localSubnets.add(new SubnetPrefix(raw, prefix));
                    }
                }
            }
        }
        return isOnLinkLocalAddress(hostAddress, localSubnets, hasActiveLocalInterface);
    }

    /**
     * Pure Java on-link local network matcher for numeric IPv4/IPv6 addresses and {@code *.local}
     * mDNS names. Safe on the main thread and directly unit-testable on the JVM.
     */
    public static boolean isOnLinkLocalAddress(String hostAddress,
                                               List<SubnetPrefix> localSubnets,
                                               boolean hasActiveLocalInterface) {
        if (hostAddress == null) {
            return false;
        }
        String trimmed = stripBracketsAndScope(hostAddress.trim()).toLowerCase(Locale.ROOT);
        if (trimmed.isEmpty()
                || TailscaleState.isTailscaleIp(trimmed)
                || TailscaleState.isLinkLocalIpv4Address(trimmed)) {
            return false;
        }
        if (trimmed.endsWith(".local")) {
            return hasActiveLocalInterface;
        }
        byte[] target = parseNumericIpAddress(trimmed);
        if (target == null) {
            return false;
        }
        if (localSubnets != null) {
            for (SubnetPrefix subnet : localSubnets) {
                if (subnet != null && prefixMatches(target, subnet.address, subnet.prefixLength)) {
                    return true;
                }
            }
        }
        // IPv6 link-local fe80::/10 is always link-local when a local LAN interface is active.
        if (hasActiveLocalInterface
                && target.length == 16
                && (target[0] & 0xFF) == 0xFE
                && (target[1] & 0xC0) == 0x80) {
            return true;
        }
        return false;
    }

    /**
     * Context-aware route classification that distinguishes split-tunnel VPNs on home Wi-Fi
     * (on-link LAN host -> LAN) from away VPN / subnet-router / cellular / Tailscale / WAN routes.
     */
    public static boolean isRemoteRoute(Context context,
                                        String hostAddress,
                                        boolean explicitRemoteFlag,
                                        boolean activeLoopbackTarget,
                                        boolean loopbackTargetForUuid) {
        return isRemoteRoute(
                context,
                hostAddress,
                null,
                explicitRemoteFlag,
                activeLoopbackTarget,
                loopbackTargetForUuid);
    }

    /**
     * Provider-agnostic route classification for the active stream/launch path.
     * Consults the normalized {@link NetworkRouter} route/bindings/provider overlay metadata
     * so any mesh provider (Tailscale, EasyTier, etc.) classifies as remote while LAN routes
     * stay LAN.
     */
    public static boolean isRemoteRoute(Context context,
                                        String hostAddress,
                                        String hostUuid,
                                        boolean explicitRemoteFlag) {
        NetworkRouter router = NetworkRouter.getInstanceIfInitialized();
        if (router == null && context != null) {
            router = NetworkRouter.getInstance(context);
        }
        return isRemoteRoute(
                context,
                hostAddress,
                hostUuid,
                explicitRemoteFlag,
                router != null && router.isActiveLoopbackAddress(hostAddress),
                router != null && router.isLoopbackTargetForHost(hostUuid));
    }

    public static boolean isRemoteRoute(Context context,
                                        String hostAddress,
                                        String hostUuid,
                                        boolean explicitRemoteFlag,
                                        boolean activeLoopbackTarget,
                                        boolean loopbackTargetForUuid) {
        boolean activeVpn = isActiveNetworkVpn(context);
        boolean onLinkLocal = activeVpn && isOnLinkLocalAddress(context, hostAddress);
        NetworkRouter router = NetworkRouter.getInstanceIfInitialized();
        if (router == null && context != null) {
            router = NetworkRouter.getInstance(context);
        }
        MeshRoute normalizedRoute = (router != null && hostUuid != null)
                ? router.getHostRoute(hostUuid)
                : null;
        boolean providerOverlayAddress = router != null
                && router.isOverlayAddressForHost(hostUuid, hostAddress);
        boolean loopbackProxyActive = activeLoopbackTarget
                || (router != null && router.isActiveLoopbackAddress(hostAddress));
        boolean loopbackForUuid = loopbackTargetForUuid
                || (router != null && router.isLoopbackTargetForHost(hostUuid));
        return isRemoteRoute(
                hostAddress,
                explicitRemoteFlag,
                loopbackProxyActive,
                loopbackForUuid,
                activeVpn,
                onLinkLocal,
                normalizedRoute,
                providerOverlayAddress);
    }

    /**
     * Classifies whether a stream target uses a remote (Tailscale / VPN / WAN) route
     * rather than a direct LAN route. Assumes off-link when {@code activeVpn} is true;
     * prefer the 6-arg overload when on-link LAN membership is known.
     */
    public static boolean isRemoteRoute(String hostAddress,
                                        boolean explicitRemoteFlag,
                                        boolean activeLoopbackTarget,
                                        boolean loopbackTargetForUuid,
                                        boolean activeVpn) {
        return isRemoteRoute(
                hostAddress,
                explicitRemoteFlag,
                activeLoopbackTarget,
                loopbackTargetForUuid,
                activeVpn,
                false);
    }

    /**
     * Pure Java route classifier for JVM unit testing.
     *
     * <p>When {@code activeVpn} is true (e.g., split-tunnel proxy/ad-blocker or official
     * Tailscale VPN), a LAN address that is on-link on an active non-VPN Wi-Fi/Ethernet
     * network still classifies as LAN ({@code false}); off-link private IPs (e.g., over
     * 5G cellular or a VPN subnet router), Tailscale CGNAT/ULA IPs, active tsnet loopback
     * targets, and public WAN hosts classify as Remote ({@code true}).
     */
    public static boolean isRemoteRoute(String hostAddress,
                                        boolean explicitRemoteFlag,
                                        boolean activeLoopbackTarget,
                                        boolean loopbackTargetForUuid,
                                        boolean activeVpn,
                                        boolean onLinkLocalNetwork) {
        return isRemoteRoute(
                hostAddress,
                explicitRemoteFlag,
                activeLoopbackTarget,
                loopbackTargetForUuid,
                activeVpn,
                onLinkLocalNetwork,
                null,
                false);
    }

    /**
     * Pure Java route classifier aware of normalized router route decisions and provider
     * overlay metadata. Keeps legacy Tailscale CGNAT/ULA address heuristics for early
     * launch flows while allowing any non-Tailscale overlay IP (e.g. EasyTier 10.x)
     * to classify as remote even when it falls inside private RFC1918 space.
     */
    public static boolean isRemoteRoute(String hostAddress,
                                        boolean explicitRemoteFlag,
                                        boolean activeLoopbackTarget,
                                        boolean loopbackTargetForUuid,
                                        boolean activeVpn,
                                        boolean onLinkLocalNetwork,
                                        MeshRoute normalizedRoute,
                                        boolean providerOverlayAddress) {
        if (explicitRemoteFlag || activeLoopbackTarget) {
            return true;
        }
        String trimmedHost = hostAddress != null ? hostAddress.trim() : "";
        boolean emptyHost = trimmedHost.isEmpty();
        boolean loopbackHost = !emptyHost && TailscaleState.isLoopbackAddress(trimmedHost);
        if (!emptyHost && loopbackTargetForUuid && loopbackHost) {
            return true;
        }
        if (emptyHost) {
            return loopbackTargetForUuid || activeVpn;
        }
        if (loopbackHost) {
            return false;
        }
        if (providerOverlayAddress) {
            return true;
        }
        if (TailscaleState.isTailscaleIp(trimmedHost)) {
            return true;
        }
        if (activeVpn && !onLinkLocalNetwork) {
            return true;
        }
        if (normalizedRoute == MeshRoute.LAN) {
            return false;
        }
        if (normalizedRoute == MeshRoute.MESH_DIRECT
                || normalizedRoute == MeshRoute.MESH_RELAY
                || normalizedRoute == MeshRoute.WAN) {
            return true;
        }
        if (TailscaleState.isLanAddress(trimmedHost)) {
            return false;
        }
        return true;
    }

    /**
     * Provider-agnostic RTP packet-size cap: 1024B for any remote/overlay route,
     * 1392B for true LAN routes.
     */
    public static int maxPacketSizeForRoute(boolean remoteRoute) {
        return remoteRoute ? OVERLAY_MAX_PACKET_SIZE : LAN_MAX_PACKET_SIZE;
    }

    /**
     * Selects the persisted LAN vs remote bitrate preference based on the normalized route.
     */
    public static int selectBitrateKbps(boolean remoteRoute, int lanBitrateKbps, int remoteBitrateKbps) {
        return remoteRoute ? remoteBitrateKbps : lanBitrateKbps;
    }

    public static boolean prefixMatches(byte[] target, byte[] network, int prefixLength) {
        if (target == null || network == null || target.length != network.length) {
            return false;
        }
        int maxBits = target.length * 8;
        if (prefixLength <= 0 || prefixLength > maxBits) {
            return false;
        }
        int fullBytes = prefixLength / 8;
        for (int i = 0; i < fullBytes; i++) {
            if (target[i] != network[i]) {
                return false;
            }
        }
        int remBits = prefixLength % 8;
        if (remBits > 0) {
            int mask = (0xFF << (8 - remBits)) & 0xFF;
            if ((target[fullBytes] & mask) != (network[fullBytes] & mask)) {
                return false;
            }
        }
        return true;
    }

    public static byte[] parseNumericIpAddress(String rawHost) {
        if (rawHost == null) {
            return null;
        }
        String host = stripBracketsAndScope(rawHost.trim());
        if (host.isEmpty()) {
            return null;
        }
        if (!host.contains(":")) {
            return parseIpv4Bytes(host);
        }
        byte[] v6 = parseIpv6Bytes(host);
        if (v6 == null) {
            return null;
        }
        // Normalize IPv4-mapped IPv6 (::ffff:a.b.c.d) to 4-byte IPv4 for IPv4 subnet matching.
        boolean isV4Mapped = true;
        for (int i = 0; i < 10; i++) {
            if (v6[i] != 0) {
                isV4Mapped = false;
                break;
            }
        }
        if (isV4Mapped && (v6[10] & 0xFF) == 0xFF && (v6[11] & 0xFF) == 0xFF) {
            return new byte[]{v6[12], v6[13], v6[14], v6[15]};
        }
        return v6;
    }

    private static String stripBracketsAndScope(String host) {
        String s = host;
        if (s.startsWith("[") && s.endsWith("]") && s.length() >= 2) {
            s = s.substring(1, s.length() - 1);
        }
        int pct = s.indexOf('%');
        if (pct >= 0) {
            s = s.substring(0, pct);
        }
        return s;
    }

    private static byte[] parseIpv4Bytes(String host) {
        String[] parts = host.split("\\.", -1);
        if (parts.length != 4) {
            return null;
        }
        byte[] bytes = new byte[4];
        for (int i = 0; i < 4; i++) {
            String p = parts[i];
            if (p.isEmpty() || p.length() > 3) {
                return null;
            }
            int val = 0;
            for (int j = 0; j < p.length(); j++) {
                char c = p.charAt(j);
                if (c < '0' || c > '9') {
                    return null;
                }
                val = val * 10 + (c - '0');
            }
            if (val < 0 || val > 255) {
                return null;
            }
            bytes[i] = (byte) val;
        }
        return bytes;
    }

    private static byte[] parseIpv6Bytes(String host) {
        // Handle optional embedded IPv4 tail (e.g. ::ffff:192.168.1.50)
        byte[] embeddedV4 = null;
        int lastColon = host.lastIndexOf(':');
        if (host.contains(".") && lastColon >= 0) {
            embeddedV4 = parseIpv4Bytes(host.substring(lastColon + 1));
            if (embeddedV4 == null) {
                return null;
            }
            host = host.substring(0, lastColon + 1) + "0:0";
        }

        int doubleColon = host.indexOf("::");
        if (doubleColon >= 0 && host.indexOf("::", doubleColon + 2) >= 0) {
            return null;
        }

        int[] groups = new int[8];
        if (doubleColon >= 0) {
            String leftStr = host.substring(0, doubleColon);
            String rightStr = host.substring(doubleColon + 2);
            String[] leftParts = leftStr.isEmpty() ? new String[0] : leftStr.split(":", -1);
            String[] rightParts = rightStr.isEmpty() ? new String[0] : rightStr.split(":", -1);
            if (leftParts.length + rightParts.length > 7) {
                return null;
            }
            for (int i = 0; i < leftParts.length; i++) {
                int val = parseHex16(leftParts[i]);
                if (val < 0) return null;
                groups[i] = val;
            }
            int rightStart = 8 - rightParts.length;
            for (int i = 0; i < rightParts.length; i++) {
                int val = parseHex16(rightParts[i]);
                if (val < 0) return null;
                groups[rightStart + i] = val;
            }
        } else {
            String[] parts = host.split(":", -1);
            if (parts.length != 8) {
                return null;
            }
            for (int i = 0; i < 8; i++) {
                int val = parseHex16(parts[i]);
                if (val < 0) return null;
                groups[i] = val;
            }
        }

        byte[] out = new byte[16];
        for (int i = 0; i < 8; i++) {
            out[i * 2] = (byte) ((groups[i] >>> 8) & 0xFF);
            out[i * 2 + 1] = (byte) (groups[i] & 0xFF);
        }
        if (embeddedV4 != null) {
            out[12] = embeddedV4[0];
            out[13] = embeddedV4[1];
            out[14] = embeddedV4[2];
            out[15] = embeddedV4[3];
        }
        return out;
    }

    private static int parseHex16(String group) {
        if (group == null || group.isEmpty() || group.length() > 4) {
            return -1;
        }
        int val = 0;
        for (int i = 0; i < group.length(); i++) {
            char c = group.charAt(i);
            int digit;
            if (c >= '0' && c <= '9') {
                digit = c - '0';
            } else if (c >= 'a' && c <= 'f') {
                digit = 10 + (c - 'a');
            } else if (c >= 'A' && c <= 'F') {
                digit = 10 + (c - 'A');
            } else {
                return -1;
            }
            val = (val << 4) | digit;
        }
        return val;
    }
}
