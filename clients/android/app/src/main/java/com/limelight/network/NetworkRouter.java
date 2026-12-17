package com.limelight.network;

import android.content.Context;
import android.content.SharedPreferences;

import com.limelight.easytier.EasyTierManager;
import com.limelight.easytier.EasyTierProvider;
import com.limelight.tailscale.TailscaleManager;
import com.limelight.tailscale.TailscaleProvider;

import org.json.JSONException;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.Collections;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArrayList;

/**
 * Provider-agnostic coordinator managing registered MeshProviders, persistent per-host
 * provider bindings (with automatic non-destructive migration from legacy Tailscale bindings),
 * active route tracking, and single loopback slot switching.
 */
public final class NetworkRouter {
    public static final String PREFS_NAME = "sidelantern_network_router";
    public static final String KEY_HOST_BINDINGS_V2 = "host_bindings_v2_json";
    public static final String LEGACY_TAILSCALE_PREFS_NAME = "sidelantern_tailscale";
    public static final String LEGACY_TAILSCALE_BINDINGS_KEY = "peer_bindings_json";

    public interface BindingStorage {
        String readV2Json();
        void writeV2Json(String json);
        String readLegacyTailscaleJson();
    }

    public interface Listener {
        void onNetworkRouteChanged(String hostUuid);
    }

    private static volatile NetworkRouter instance;

    private final BindingStorage storage;
    private final Object registryLock = new Object();
    private final LinkedHashMap<String, MeshProvider> providers = new LinkedHashMap<>();
    private final Object bindingsLock = new Object();
    private final Map<String, Map<String, MeshRoute.HostBinding>> hostBindings = new LinkedHashMap<>();
    private final Object routeLock = new Object();
    private final ConcurrentHashMap<String, MeshRoute> hostRoutes = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<String, String> hostProviders = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<String, String> hostRelays = new ConcurrentHashMap<>();
    private final CopyOnWriteArrayList<Listener> listeners = new CopyOnWriteArrayList<>();

    private final Object targetLock = new Object();
    private String activeProviderId = "";
    private String activeTargetUuid = "";
    private String activeTargetIp = "";

    public static NetworkRouter getInstance(Context context) {
        if (instance == null) {
            synchronized (NetworkRouter.class) {
                if (instance == null) {
                    Context appCtx = context.getApplicationContext();
                    SharedPreferences routerPrefs = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
                    SharedPreferences legacyPrefs = appCtx.getSharedPreferences(LEGACY_TAILSCALE_PREFS_NAME, Context.MODE_PRIVATE);
                    BindingStorage androidStorage = new BindingStorage() {
                        @Override
                        public String readV2Json() {
                            return routerPrefs.getString(KEY_HOST_BINDINGS_V2, "");
                        }

                        @Override
                        public void writeV2Json(String json) {
                            routerPrefs.edit().putString(KEY_HOST_BINDINGS_V2, json).apply();
                        }

                        @Override
                        public String readLegacyTailscaleJson() {
                            return legacyPrefs.getString(LEGACY_TAILSCALE_BINDINGS_KEY, "");
                        }
                    };
                    NetworkRouter router = new NetworkRouter(androidStorage);
                    router.registerProvider(new TailscaleProvider(TailscaleManager.getInstance(appCtx)));
                    router.registerProvider(new EasyTierProvider(EasyTierManager.getInstance(appCtx)));
                    instance = router;
                }
            }
        }
        return instance;
    }

    public static NetworkRouter getInstanceIfInitialized() {
        return instance;
    }

    public NetworkRouter(BindingStorage storage) {
        this.storage = storage;
        loadAndMigrateBindings();
    }

    private void loadAndMigrateBindings() {
        if (storage == null) {
            return;
        }
        boolean migrated = false;
        synchronized (bindingsLock) {
            String v2Json = storage.readV2Json();
            if (v2Json != null && !v2Json.trim().isEmpty()) {
                try {
                    JSONObject root = new JSONObject(v2Json);
                    Iterator<String> uuids = root.keys();
                    while (uuids.hasNext()) {
                        String uuid = uuids.next();
                        JSONObject perProviderObj = root.optJSONObject(uuid);
                        if (perProviderObj == null) continue;
                        Map<String, MeshRoute.HostBinding> perProvider = new LinkedHashMap<>();
                        Iterator<String> pids = perProviderObj.keys();
                        while (pids.hasNext()) {
                            String pid = pids.next();
                            MeshRoute.HostBinding binding = MeshRoute.HostBinding.fromJson(perProviderObj.optJSONObject(pid), pid);
                            if (binding != null) {
                                perProvider.put(pid, binding);
                            }
                        }
                        if (!perProvider.isEmpty()) {
                            hostBindings.put(uuid, perProvider);
                        }
                    }
                } catch (JSONException ignored) {
                    // Corrupt storage falls back cleanly.
                }
            }

            // Non-destructively import legacy V1 Tailscale bindings for any UUID not yet present under "tailscale".
            String legacyJson = storage.readLegacyTailscaleJson();
            if (legacyJson != null && !legacyJson.trim().isEmpty()) {
                try {
                    JSONObject legacyRoot = new JSONObject(legacyJson);
                    Iterator<String> uuids = legacyRoot.keys();
                    while (uuids.hasNext()) {
                        String uuid = uuids.next();
                        Map<String, MeshRoute.HostBinding> perProvider = hostBindings.get(uuid);
                        if (perProvider != null && perProvider.containsKey(TailscaleProvider.PROVIDER_ID)) {
                            continue;
                        }
                        MeshRoute.HostBinding binding = MeshRoute.HostBinding.fromJson(
                                legacyRoot.optJSONObject(uuid),
                                TailscaleProvider.PROVIDER_ID);
                        if (binding != null) {
                            if (perProvider == null) {
                                perProvider = new LinkedHashMap<>();
                                hostBindings.put(uuid, perProvider);
                            }
                            perProvider.put(TailscaleProvider.PROVIDER_ID, binding);
                            migrated = true;
                        }
                    }
                } catch (JSONException ignored) {
                    // Ignore malformed legacy JSON.
                }
            }

            if (migrated) {
                persistBindingsLocked();
            }
        }
    }

    private void persistBindingsLocked() {
        if (storage == null) {
            return;
        }
        try {
            JSONObject root = new JSONObject();
            for (Map.Entry<String, Map<String, MeshRoute.HostBinding>> entry : hostBindings.entrySet()) {
                JSONObject providerMap = new JSONObject();
                for (Map.Entry<String, MeshRoute.HostBinding> pEntry : entry.getValue().entrySet()) {
                    providerMap.put(pEntry.getKey(), pEntry.getValue().toJson());
                }
                if (providerMap.length() > 0) {
                    root.put(entry.getKey(), providerMap);
                }
            }
            storage.writeV2Json(root.toString());
        } catch (JSONException ignored) {
            // Best-effort persistence.
        }
    }

    public void registerProvider(MeshProvider provider) {
        if (provider == null || provider.getId() == null || provider.getId().trim().isEmpty()) {
            return;
        }
        synchronized (registryLock) {
            providers.put(provider.getId(), provider);
        }
    }

    public MeshProvider getProvider(String providerId) {
        synchronized (registryLock) {
            if (providerId == null || providerId.isEmpty()) {
                return providers.isEmpty() ? null : providers.values().iterator().next();
            }
            return providers.get(providerId);
        }
    }

    public List<MeshProvider> getProviders() {
        synchronized (registryLock) {
            return Collections.unmodifiableList(new ArrayList<>(providers.values()));
        }
    }

    public void bindHost(String hostUuid, MeshRoute.HostBinding binding) {
        if (hostUuid == null || hostUuid.trim().isEmpty() || binding == null || !binding.isValid()) {
            return;
        }
        synchronized (bindingsLock) {
            Map<String, MeshRoute.HostBinding> perProvider = hostBindings.get(hostUuid);
            if (perProvider == null) {
                perProvider = new LinkedHashMap<>();
                hostBindings.put(hostUuid, perProvider);
            }
            perProvider.put(binding.providerId, binding);
            persistBindingsLocked();
        }
    }

    public MeshRoute.HostBinding getBinding(String hostUuid, String providerId) {
        if (hostUuid == null || providerId == null) {
            return null;
        }
        synchronized (bindingsLock) {
            Map<String, MeshRoute.HostBinding> perProvider = hostBindings.get(hostUuid);
            return perProvider != null ? perProvider.get(providerId) : null;
        }
    }

    public Map<String, MeshRoute.HostBinding> getAllBindings(String hostUuid) {
        if (hostUuid == null) {
            return Collections.emptyMap();
        }
        synchronized (bindingsLock) {
            Map<String, MeshRoute.HostBinding> perProvider = hostBindings.get(hostUuid);
            return perProvider != null ? Collections.unmodifiableMap(new LinkedHashMap<>(perProvider)) : Collections.emptyMap();
        }
    }

    public void removeBindings(String hostUuid) {
        if (hostUuid == null || hostUuid.isEmpty()) {
            return;
        }
        synchronized (bindingsLock) {
            hostBindings.remove(hostUuid);
            persistBindingsLocked();
        }
        clearHostRoute(hostUuid);
    }

    public void removeBinding(String hostUuid, String providerId) {
        if (hostUuid == null || hostUuid.isEmpty() || providerId == null || providerId.isEmpty()) {
            return;
        }
        synchronized (bindingsLock) {
            Map<String, MeshRoute.HostBinding> perProvider = hostBindings.get(hostUuid);
            if (perProvider != null) {
                perProvider.remove(providerId);
                if (perProvider.isEmpty()) {
                    hostBindings.remove(hostUuid);
                }
                persistBindingsLocked();
            }
        }
        clearHostRouteForProvider(hostUuid, providerId);
    }

    public MeshRoute getHostRoute(String hostUuid) {
        if (hostUuid == null) return MeshRoute.NONE;
        synchronized (routeLock) {
            MeshRoute route = hostRoutes.get(hostUuid);
            return route != null ? route : MeshRoute.NONE;
        }
    }

    public String getHostProviderId(String hostUuid) {
        if (hostUuid == null) return "";
        synchronized (routeLock) {
            String pid = hostProviders.get(hostUuid);
            return pid != null ? pid : "";
        }
    }

    public String getHostRelay(String hostUuid) {
        if (hostUuid == null) return "";
        synchronized (routeLock) {
            String relay = hostRelays.get(hostUuid);
            return relay != null ? relay : "";
        }
    }

    public void setHostRoute(String hostUuid, MeshRoute route, String providerId, String relay) {
        setHostRouteForProvider(hostUuid, route, providerId, relay, null);
    }

    /**
     * Atomically sets a host route. When {@code ownerProviderId} is non-empty, the mutation
     * is skipped if the host is currently owned by a different provider.
     */
    public boolean setHostRouteForProvider(String hostUuid,
                                           MeshRoute route,
                                           String providerId,
                                           String relay,
                                           String ownerProviderId) {
        if (hostUuid == null || hostUuid.isEmpty()) return false;
        MeshRoute normalizedRoute = route != null ? route : MeshRoute.NONE;
        String normalizedProvider = providerId != null ? providerId : "";
        String normalizedRelay = relay != null ? relay : "";
        boolean changed;
        synchronized (routeLock) {
            if (ownerProviderId != null && !ownerProviderId.isEmpty()) {
                String existingProvider = hostProviders.getOrDefault(hostUuid, "");
                if (!existingProvider.isEmpty() && !ownerProviderId.equals(existingProvider)) {
                    return false;
                }
            }
            MeshRoute oldRoute = hostRoutes.get(hostUuid);
            String oldProvider = hostProviders.getOrDefault(hostUuid, "");
            String oldRelay = hostRelays.getOrDefault(hostUuid, "");
            changed = oldRoute != normalizedRoute
                    || !oldProvider.equals(normalizedProvider)
                    || !oldRelay.equals(normalizedRelay);
            hostRoutes.put(hostUuid, normalizedRoute);
            if (!normalizedProvider.isEmpty()) {
                hostProviders.put(hostUuid, normalizedProvider);
            } else {
                hostProviders.remove(hostUuid);
            }
            if (!normalizedRelay.isEmpty()) {
                hostRelays.put(hostUuid, normalizedRelay);
            } else {
                hostRelays.remove(hostUuid);
            }
        }
        if (changed) {
            notifyRouteChanged(hostUuid);
        }
        return true;
    }

    public void clearHostRoute(String hostUuid) {
        if (hostUuid == null || hostUuid.isEmpty()) return;
        boolean changed;
        synchronized (routeLock) {
            MeshRoute oldRoute = hostRoutes.remove(hostUuid);
            String oldProvider = hostProviders.remove(hostUuid);
            String oldRelay = hostRelays.remove(hostUuid);
            changed = oldRoute != null || oldProvider != null || oldRelay != null;
        }
        if (changed) {
            notifyRouteChanged(hostUuid);
        }
    }

    public void clearHostRouteForProvider(String hostUuid, String providerId) {
        if (hostUuid == null || hostUuid.isEmpty()) return;
        boolean changed = false;
        synchronized (routeLock) {
            if (providerId != null && !providerId.isEmpty()
                    && !providerId.equals(hostProviders.getOrDefault(hostUuid, ""))) {
                return;
            }
            MeshRoute oldRoute = hostRoutes.remove(hostUuid);
            String oldProvider = hostProviders.remove(hostUuid);
            String oldRelay = hostRelays.remove(hostUuid);
            changed = oldRoute != null || oldProvider != null || oldRelay != null;
        }
        if (changed) {
            notifyRouteChanged(hostUuid);
        }
    }

    public void notifyProviderStateChanged(String providerId) {
        notifyRouteChanged("");
    }

    public void addListener(Listener listener) {
        if (listener != null && !listeners.contains(listener)) {
            listeners.add(listener);
        }
    }

    public void removeListener(Listener listener) {
        if (listener != null) {
            listeners.remove(listener);
        }
    }

    private void notifyRouteChanged(String hostUuid) {
        for (Listener listener : listeners) {
            listener.onNetworkRouteChanged(hostUuid);
        }
    }

    public boolean isOverlayRoute(String hostUuid) {
        return getHostRoute(hostUuid).isMesh();
    }

    public String getProviderIdForHost(String hostUuid) {
        if (hostUuid == null || hostUuid.isEmpty()) {
            return "";
        }
        String providerId = getHostProviderId(hostUuid);
        if (!providerId.isEmpty()) {
            return providerId;
        }
        synchronized (targetLock) {
            if (!activeProviderId.isEmpty() && hostUuid.equals(activeTargetUuid)) {
                return activeProviderId;
            }
        }
        Map<String, MeshRoute.HostBinding> bindings = getAllBindings(hostUuid);
        for (Map.Entry<String, MeshRoute.HostBinding> entry : bindings.entrySet()) {
            if (entry.getValue() != null && !entry.getKey().isEmpty()) {
                return entry.getKey();
            }
        }
        return "";
    }

    public MeshProvider resolveProviderForHostTarget(String hostUuid, String targetIp) {
        String providerId = getProviderIdForHost(hostUuid);
        if (!providerId.isEmpty()) {
            MeshProvider provider = getProvider(providerId);
            if (provider != null) {
                return provider;
            }
        }
        String strippedTarget = hostOnly(targetIp);
        Map<String, MeshRoute.HostBinding> bindings = getAllBindings(hostUuid);
        if (!bindings.isEmpty()) {
            if (!strippedTarget.isEmpty()) {
                for (Map.Entry<String, MeshRoute.HostBinding> entry : bindings.entrySet()) {
                    MeshRoute.HostBinding binding = entry.getValue();
                    if (binding != null && strippedTarget.equals(hostOnly(binding.peerIp))) {
                        MeshProvider provider = getProvider(entry.getKey());
                        if (provider != null) {
                            return provider;
                        }
                    }
                }
            }
            for (Map.Entry<String, MeshRoute.HostBinding> entry : bindings.entrySet()) {
                MeshProvider provider = getProvider(entry.getKey());
                if (provider != null) {
                    return provider;
                }
            }
        }
        if (!strippedTarget.isEmpty()) {
            for (MeshProvider provider : getProviders()) {
                if (provider == null) {
                    continue;
                }
                if (provider.isOverlayAddress(strippedTarget)) {
                    return provider;
                }
                if (hostUuid == null || hostUuid.isEmpty()) {
                    List<MeshRoute.Peer> peers = provider.getPeers();
                    if (peers != null) {
                        for (MeshRoute.Peer peer : peers) {
                            if (peer != null && strippedTarget.equals(hostOnly(peer.ip))) {
                                return provider;
                            }
                        }
                    }
                }
            }
        }
        return null;
    }

    private static boolean isProviderReady(MeshProvider provider) {
        return provider != null && provider.isEnabled()
                && provider.getPhase() == MeshRoute.Phase.RUNNING;
    }

    private boolean isProviderReadyForId(String providerId) {
        if (providerId == null || providerId.isEmpty()) {
            return false;
        }
        MeshProvider provider = getProvider(providerId);
        if (provider == null) {
            return false;
        }
        return isProviderReady(provider);
    }

    private boolean isProviderReadyForActiveTarget() {
        String providerId;
        synchronized (targetLock) {
            providerId = activeProviderId;
        }
        if (providerId.isEmpty()) {
            return getProviders().isEmpty();
        }
        return isProviderReadyForId(providerId);
    }

    public String getConnectionModeForHost(String hostUuid, String targetIp) {
        MeshRoute route = getHostRoute(hostUuid);
        if (route == MeshRoute.LAN || route == MeshRoute.WAN) {
            return MeshRoute.MODE_IDLE;
        }
        MeshProvider provider = resolveProviderForHostTarget(hostUuid, targetIp);
        String providerMode = MeshRoute.MODE_IDLE;
        if (provider != null && targetIp != null && !targetIp.isEmpty()) {
            String rawMode = provider.getConnectionMode(targetIp);
            if (rawMode != null) {
                String normalized = rawMode.trim().toLowerCase(java.util.Locale.ROOT);
                if (MeshRoute.MODE_DIRECT.equals(normalized) || MeshRoute.MODE_RELAY.equals(normalized)) {
                    providerMode = normalized;
                } else if (!normalized.isEmpty()) {
                    providerMode = normalized;
                }
            }
        }
        if (MeshRoute.MODE_DIRECT.equals(providerMode) || MeshRoute.MODE_RELAY.equals(providerMode)) {
            return providerMode;
        }
        if (route == MeshRoute.MESH_DIRECT) {
            return MeshRoute.MODE_DIRECT;
        }
        if (route == MeshRoute.MESH_RELAY) {
            return MeshRoute.MODE_RELAY;
        }
        return providerMode;
    }

    public String waitForDirect(String hostUuid, String targetIp, int timeoutMs) {
        MeshRoute route = getHostRoute(hostUuid);
        if (route == MeshRoute.LAN || route == MeshRoute.WAN) {
            return MeshRoute.MODE_IDLE;
        }
        int clampedTimeout = Math.max(0, Math.min(3000, timeoutMs));
        if (targetIp == null || targetIp.isEmpty()) {
            return getConnectionModeForHost(hostUuid, targetIp);
        }
        MeshProvider provider = resolveProviderForHostTarget(hostUuid, targetIp);
        if (!isProviderReady(provider)) {
            return getConnectionModeForHost(hostUuid, targetIp);
        }
        String mode = provider.waitForDirect(targetIp, clampedTimeout);
        if (mode != null && !mode.trim().isEmpty()) {
            return mode.trim().toLowerCase(java.util.Locale.ROOT);
        }
        return getConnectionModeForHost(hostUuid, targetIp);
    }

    public void warmupPeersForHost(String hostUuid, String targetIp) {
        if (targetIp == null || targetIp.trim().isEmpty()) {
            return;
        }
        MeshProvider provider = resolveProviderForHostTarget(hostUuid, targetIp);
        if (isProviderReady(provider)) {
            provider.warmupPeers(Collections.singletonList(targetIp.trim()));
        }
    }

    public boolean isOverlayAddressForHost(String hostUuid, String hostAddress) {
        MeshRoute route = getHostRoute(hostUuid);
        if (route == MeshRoute.LAN || route == MeshRoute.WAN) {
            return false;
        }
        String stripped = hostOnly(hostAddress);
        if (stripped.isEmpty()) {
            return false;
        }
        boolean globalScan = hostUuid == null || hostUuid.isEmpty();
        List<String> matchedProviderIds = new ArrayList<>();
        synchronized (bindingsLock) {
            if (globalScan) {
                for (Map<String, MeshRoute.HostBinding> perProvider : this.hostBindings.values()) {
                    for (MeshRoute.HostBinding binding : perProvider.values()) {
                        if (binding != null && stripped.equals(hostOnly(binding.peerIp))) {
                            matchedProviderIds.add(binding.providerId);
                        }
                    }
                }
            } else {
                Map<String, MeshRoute.HostBinding> perProvider = this.hostBindings.get(hostUuid);
                if (perProvider != null) {
                    for (MeshRoute.HostBinding binding : perProvider.values()) {
                        if (binding != null && stripped.equals(hostOnly(binding.peerIp))) {
                            matchedProviderIds.add(binding.providerId);
                        }
                    }
                }
            }
        }
        for (String providerId : matchedProviderIds) {
            if (isProviderReadyForId(providerId)) {
                return true;
            }
        }
        for (MeshProvider provider : getProviders()) {
            if (!isProviderReady(provider)) {
                continue;
            }
            if (provider.isOverlayAddress(stripped)) {
                return true;
            }
            if (globalScan) {
                List<MeshRoute.Peer> peers = provider.getPeers();
                if (peers != null) {
                    for (MeshRoute.Peer peer : peers) {
                        if (peer != null && stripped.equals(hostOnly(peer.ip))) {
                            return true;
                        }
                    }
                }
            }
        }
        return false;
    }

    public boolean isLoopbackTargetForHost(String hostUuid) {
        if (hostUuid == null || hostUuid.isEmpty()) {
            return false;
        }
        boolean matches = false;
        synchronized (targetLock) {
            matches = !activeTargetIp.isEmpty() && hostUuid.equals(activeTargetUuid);
        }
        return matches && isProviderReadyForActiveTarget();
    }

    public boolean isActiveLoopbackAddress(String hostAddress) {
        if (!isLoopbackAddress(hostAddress)) {
            return false;
        }
        if (isAnyProviderProxyingLoopback()) {
            return true;
        }
        synchronized (targetLock) {
            if (activeTargetIp.isEmpty()) {
                return false;
            }
        }
        return isProviderReadyForActiveTarget();
    }

    public boolean isProviderOverlayTransportAddress(String hostAddress) {
        return isActiveLoopbackAddress(hostAddress) || isOverlayAddressForHost(null, hostAddress);
    }

    public String resolveTargetIpForHost(String hostUuid, String hostAddress) {
        String stripped = hostOnly(hostAddress);
        String activeIp;
        String activeUuid;
        synchronized (targetLock) {
            activeIp = activeTargetIp;
            activeUuid = activeTargetUuid;
        }
        boolean activeReady = isProviderReadyForActiveTarget();
        if (hostAddress == null || hostAddress.trim().isEmpty() || isLoopbackAddress(hostAddress)) {
            if (hostUuid != null && !hostUuid.isEmpty() && hostUuid.equals(activeUuid)
                    && !activeIp.isEmpty() && activeReady) {
                return activeIp;
            }
            Map<String, MeshRoute.HostBinding> bindings = getAllBindings(hostUuid);
            String providerId = getProviderIdForHost(hostUuid);
            MeshRoute.HostBinding binding = providerId.isEmpty() ? null : bindings.get(providerId);
            if (binding != null && !binding.peerIp.isEmpty()
                    && isProviderReadyForId(binding.providerId)) {
                return binding.peerIp;
            }
            for (MeshRoute.HostBinding candidate : bindings.values()) {
                if (candidate != null && !candidate.peerIp.isEmpty()
                        && isProviderReadyForId(candidate.providerId)) {
                    return candidate.peerIp;
                }
            }
            if (!activeIp.isEmpty() && activeReady) {
                return activeIp;
            }
            return "";
        }
        if (!activeIp.isEmpty() && activeReady && stripped.equals(hostOnly(activeIp))) {
            return stripped;
        }
        Map<String, MeshRoute.HostBinding> bindings = getAllBindings(hostUuid);
        String providerId = getProviderIdForHost(hostUuid);
        if (!providerId.isEmpty()) {
            MeshRoute.HostBinding binding = bindings.get(providerId);
            if (binding != null && stripped.equals(hostOnly(binding.peerIp))
                    && isProviderReadyForId(providerId)) {
                return binding.peerIp;
            }
        }
        for (MeshRoute.HostBinding binding : bindings.values()) {
            if (binding != null && stripped.equals(hostOnly(binding.peerIp))
                    && isProviderReadyForId(binding.providerId)) {
                return binding.peerIp;
            }
        }
        for (MeshProvider provider : getProviders()) {
            if (!isProviderReady(provider)) {
                continue;
            }
            if (provider.isOverlayAddress(stripped)) {
                return stripped;
            }
            if (hostUuid == null || hostUuid.isEmpty()) {
                List<MeshRoute.Peer> peers = provider.getPeers();
                if (peers != null) {
                    for (MeshRoute.Peer peer : peers) {
                        if (peer != null && stripped.equals(hostOnly(peer.ip))) {
                            return peer.ip;
                        }
                    }
                }
            }
        }
        return "";
    }

    public void recordActiveTarget(String hostUuid, String providerId, String targetIp) {
        synchronized (targetLock) {
            String resolvedProviderId = providerId != null && !providerId.isEmpty() ? providerId : activeProviderId;
            if (!activeProviderId.isEmpty() && !resolvedProviderId.isEmpty()
                    && !activeProviderId.equals(resolvedProviderId)) {
                return;
            }
            String nextIp = targetIp != null ? targetIp : "";
            boolean sameTarget = !resolvedProviderId.isEmpty()
                    && resolvedProviderId.equals(activeProviderId)
                    && !nextIp.isEmpty()
                    && nextIp.equals(activeTargetIp);
            if (!resolvedProviderId.isEmpty()) {
                activeProviderId = resolvedProviderId;
            }
            if (hostUuid != null && !hostUuid.isEmpty()) {
                activeTargetUuid = hostUuid;
            } else if (!sameTarget) {
                activeTargetUuid = "";
            }
            activeTargetIp = nextIp;
        }
    }

    public void clearActiveTargetForProvider(String providerId) {
        synchronized (targetLock) {
            if (providerId != null && !providerId.isEmpty()
                    && !activeProviderId.isEmpty()
                    && !activeProviderId.equals(providerId)) {
                return;
            }
            activeProviderId = "";
            activeTargetUuid = "";
            activeTargetIp = "";
        }
    }

    public String getActiveProviderId() {
        synchronized (targetLock) {
            return activeProviderId;
        }
    }

    public String getActiveTargetUuid() {
        synchronized (targetLock) {
            return activeTargetUuid;
        }
    }

    public String getActiveTargetIp() {
        synchronized (targetLock) {
            return activeTargetIp;
        }
    }

    /**
     * Switches the single mobile loopback slot safely: releases any previous provider before
     * activating the requested provider.
     */
    public boolean selectTarget(String hostUuid, String providerId, String targetIp, int basePort) {
        MeshProvider nextProvider = getProvider(providerId);
        if (nextProvider == null) {
            return false;
        }
        String resolvedProviderId = nextProvider.getId();
        if (resolvedProviderId == null || resolvedProviderId.isEmpty()) {
            return false;
        }

        synchronized (targetLock) {
            String prevActiveProviderId = activeProviderId;
            if (!activeProviderId.isEmpty() && !activeProviderId.equals(resolvedProviderId)) {
                activeProviderId = "";
                activeTargetUuid = "";
                activeTargetIp = "";
            }
            for (MeshProvider other : getProviders()) {
                if (other == null) {
                    continue;
                }
                String otherId = other.getId();
                if (otherId == null || otherId.equals(resolvedProviderId)) {
                    continue;
                }
                if (otherId.equals(prevActiveProviderId) || other.mayHoldLoopbackPorts() || other.isProxyingLoopback()) {
                    other.clearTarget();
                }
            }

            boolean ok = nextProvider.selectTarget(targetIp, basePort);
            if (ok) {
                activeProviderId = resolvedProviderId;
                activeTargetUuid = hostUuid != null ? hostUuid : "";
                activeTargetIp = targetIp != null ? targetIp : "";
            }
            return ok;
        }
    }

    public void clearActiveTarget() {
        synchronized (targetLock) {
            MeshProvider current = !activeProviderId.isEmpty() ? getProvider(activeProviderId) : null;
            activeProviderId = "";
            activeTargetUuid = "";
            activeTargetIp = "";
            if (current != null) {
                current.clearTarget();
            }
        }
    }

    public boolean isAnyProviderProxyingLoopback() {
        for (MeshProvider provider : getProviders()) {
            if (isProviderReady(provider) && provider.isProxyingLoopback()) {
                return true;
            }
        }
        return false;
    }

    private static boolean isLoopbackAddress(String hostAddress) {
        String host = hostOnly(hostAddress).toLowerCase(java.util.Locale.ROOT);
        if (host.isEmpty()) {
            return false;
        }
        if ("localhost".equals(host) || "::1".equals(host)) {
            return true;
        }
        return host.startsWith("127.");
    }

    public static String hostOnly(String addressPortString) {
        if (addressPortString == null) {
            return "";
        }
        String trimmed = addressPortString.trim();
        if (trimmed.isEmpty()) {
            return "";
        }
        if (trimmed.startsWith("[")) {
            int close = trimmed.indexOf(']');
            if (close > 0) {
                return trimmed.substring(1, close);
            }
            return trimmed;
        }
        int firstColon = trimmed.indexOf(':');
        int lastColon = trimmed.lastIndexOf(':');
        if (firstColon > 0 && firstColon == lastColon) {
            return trimmed.substring(0, firstColon);
        }
        return trimmed;
    }
}
