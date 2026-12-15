package com.limelight.network;

import android.content.Context;
import android.content.SharedPreferences;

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

    private static volatile NetworkRouter instance;

    private final BindingStorage storage;
    private final Object registryLock = new Object();
    private final LinkedHashMap<String, MeshProvider> providers = new LinkedHashMap<>();
    private final Object bindingsLock = new Object();
    private final Map<String, Map<String, MeshRoute.HostBinding>> hostBindings = new LinkedHashMap<>();
    private final ConcurrentHashMap<String, MeshRoute> hostRoutes = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<String, String> hostProviders = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<String, String> hostRelays = new ConcurrentHashMap<>();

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
        if (providerId.equals(hostProviders.get(hostUuid))) {
            clearHostRoute(hostUuid);
        }
    }

    public MeshRoute getHostRoute(String hostUuid) {
        if (hostUuid == null) return MeshRoute.NONE;
        MeshRoute route = hostRoutes.get(hostUuid);
        return route != null ? route : MeshRoute.NONE;
    }

    public String getHostProviderId(String hostUuid) {
        if (hostUuid == null) return "";
        String pid = hostProviders.get(hostUuid);
        return pid != null ? pid : "";
    }

    public String getHostRelay(String hostUuid) {
        if (hostUuid == null) return "";
        String relay = hostRelays.get(hostUuid);
        return relay != null ? relay : "";
    }

    public void setHostRoute(String hostUuid, MeshRoute route, String providerId, String relay) {
        if (hostUuid == null || hostUuid.isEmpty()) return;
        hostRoutes.put(hostUuid, route != null ? route : MeshRoute.NONE);
        if (providerId != null && !providerId.isEmpty()) {
            hostProviders.put(hostUuid, providerId);
        } else {
            hostProviders.remove(hostUuid);
        }
        if (relay != null && !relay.isEmpty()) {
            hostRelays.put(hostUuid, relay);
        } else {
            hostRelays.remove(hostUuid);
        }
    }

    public void clearHostRoute(String hostUuid) {
        if (hostUuid == null || hostUuid.isEmpty()) return;
        hostRoutes.remove(hostUuid);
        hostProviders.remove(hostUuid);
        hostRelays.remove(hostUuid);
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
            if (!activeProviderId.isEmpty() && !activeProviderId.equals(resolvedProviderId)) {
                MeshProvider prevProvider = getProvider(activeProviderId);
                activeProviderId = "";
                activeTargetUuid = "";
                activeTargetIp = "";
                if (prevProvider != null) {
                    prevProvider.clearTarget();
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
            if (provider.isProxyingLoopback()) {
                return true;
            }
        }
        return false;
    }
}
