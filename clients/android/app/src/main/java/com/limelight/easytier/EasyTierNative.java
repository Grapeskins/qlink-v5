package com.limelight.easytier;

/**
 * JNI bridge for {@code libeasytier_mobile.so} (pure-userspace EasyTier mobile engine).
 * Method names and signatures MUST remain 1:1 with {@code desktop/native/easytier-mobile/src/jni_bridge.rs}.
 */
public final class EasyTierNative {
    public interface StateListener {
        void onStateChanged(String stateJson);
    }

    private static final boolean NATIVE_AVAILABLE;
    private static final String LOAD_ERROR;

    static {
        boolean loaded = false;
        String err = "";
        try {
            System.loadLibrary("easytier_mobile");
            loaded = true;
        } catch (UnsatisfiedLinkError | SecurityException e) {
            err = e.getMessage() != null ? e.getMessage() : e.getClass().getSimpleName();
        }
        NATIVE_AVAILABLE = loaded;
        LOAD_ERROR = err;
    }

    private EasyTierNative() {}

    public static boolean isNativeAvailable() {
        return NATIVE_AVAILABLE;
    }

    public static String getLoadError() {
        return LOAD_ERROR;
    }

    public static native long nativeCreate(String stateDir, Object listener);

    public static native String nativeStart(long handle, String configJson);

    public static native void nativeStop(long handle);

    public static native void nativeDestroy(long handle);

    public static native String nativeStateJson(long handle);

    public static native void nativeRefreshPeers(long handle);

    public static native void nativeWarmupPeers(long handle, String ipsJson);

    public static native String nativeWaitForDirect(long handle, String targetIp, int timeoutMs);

    public static native boolean nativeProbeHost(long handle, String targetIp, int basePort, int timeoutMs);

    public static native String nativeSelectTarget(long handle, String targetIp, int basePort);

    public static native void nativeClearTarget(long handle);

    public static native boolean nativeIsProxyingLoopback(long handle);
}
