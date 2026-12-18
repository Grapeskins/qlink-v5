package com.limelight.nvstream;

import android.app.ActivityManager;
import android.content.Context;
import android.net.ConnectivityManager;
import android.net.IpPrefix;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkInfo;
import android.net.RouteInfo;
import android.os.Build;

import java.io.IOException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.security.NoSuchAlgorithmException;
import java.security.SecureRandom;
import java.security.cert.X509Certificate;
import java.util.Timer;
import java.util.TimerTask;
import java.util.concurrent.Semaphore;
import java.util.concurrent.atomic.AtomicBoolean;

import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;

import org.xmlpull.v1.XmlPullParserException;

import com.limelight.LimeLog;
import com.limelight.R;
import com.limelight.network.NetworkRouter;
import com.limelight.nvstream.av.audio.AudioRenderer;
import com.limelight.nvstream.av.video.VideoDecoderRenderer;
import com.limelight.nvstream.http.ComputerDetails;
import com.limelight.nvstream.http.HostHttpResponseException;
import com.limelight.nvstream.http.LimelightCryptoProvider;
import com.limelight.nvstream.http.NvApp;
import com.limelight.nvstream.http.NvHTTP;
import com.limelight.nvstream.http.PairingManager;
import com.limelight.nvstream.http.StreamModesResponse;
import com.limelight.nvstream.input.MouseButtonPacket;
import com.limelight.nvstream.jni.MoonBridge;
import com.limelight.utils.NetHelper;

public class NvConnection {
    /**
     * Abstraction over static {@link MoonBridge} native lifecycle calls so ownership and
     * single-instance serialization invariants can be verified deterministically in JVM tests.
     */
    public interface BridgeOps {
        void setupBridge(VideoDecoderRenderer videoRenderer, AudioRenderer audioRenderer, NvConnectionListener listener);
        int startConnection(String address, String appVersion, String gfeVersion,
                            String rtspSessionUrl, int serverCodecModeSupport,
                            int width, int height, int fps,
                            int bitrate, int packetSize, int streamingRemotely,
                            int audioConfiguration, int supportedVideoFormats,
                            int clientRefreshRateX100,
                            byte[] riAesKey, byte[] riAesIv,
                            int videoCapabilities,
                            int colorSpace, int colorRange);
        void interruptConnection();
        void stopConnection();
        void cleanupBridge();
        void requestIdrFrame();
    }

    private static final BridgeOps DEFAULT_BRIDGE_OPS = new BridgeOps() {
        @Override
        public void setupBridge(VideoDecoderRenderer videoRenderer, AudioRenderer audioRenderer, NvConnectionListener listener) {
            MoonBridge.setupBridge(videoRenderer, audioRenderer, listener);
        }

        @Override
        public int startConnection(String address, String appVersion, String gfeVersion,
                                   String rtspSessionUrl, int serverCodecModeSupport,
                                   int width, int height, int fps,
                                   int bitrate, int packetSize, int streamingRemotely,
                                   int audioConfiguration, int supportedVideoFormats,
                                   int clientRefreshRateX100,
                                   byte[] riAesKey, byte[] riAesIv,
                                   int videoCapabilities,
                                   int colorSpace, int colorRange) {
            return MoonBridge.startConnection(address, appVersion, gfeVersion,
                    rtspSessionUrl, serverCodecModeSupport,
                    width, height, fps, bitrate, packetSize, streamingRemotely,
                    audioConfiguration, supportedVideoFormats, clientRefreshRateX100,
                    riAesKey, riAesIv, videoCapabilities, colorSpace, colorRange);
        }

        @Override
        public void interruptConnection() {
            MoonBridge.interruptConnection();
        }

        @Override
        public void stopConnection() {
            MoonBridge.stopConnection();
        }

        @Override
        public void cleanupBridge() {
            MoonBridge.cleanupBridge();
        }

        @Override
        public void requestIdrFrame() {
            MoonBridge.requestIdrFrame();
        }
    };

    // Context parameters
    private LimelightCryptoProvider cryptoProvider;
    private String uniqueId;
    private ConnectionContext context;
    private static final Semaphore connectionAllowed = new Semaphore(1);
    private static final Object bridgeStateLock = new Object();
    private static NvConnection activeBridgeOwner = null;
    private static boolean activeBridgeStarted = false;
    private final BridgeOps bridgeOps;
    private final boolean isMonkey;
    private final Context appContext;
    private volatile int sessionBitrateOverrideKbps = 0;
    private final AtomicBoolean stopped = new AtomicBoolean(false);
    private final AtomicBoolean permitAcquired = new AtomicBoolean(false);
    private final AtomicBoolean ownsBridge = new AtomicBoolean(false);
    private volatile Thread startThread = null;

    public NvConnection(Context appContext, ComputerDetails.AddressTuple host, int httpsPort, String uniqueId, StreamConfiguration config, LimelightCryptoProvider cryptoProvider, X509Certificate serverCert)
    {
        this.appContext = appContext;
        this.cryptoProvider = cryptoProvider;
        this.uniqueId = uniqueId;
        this.bridgeOps = DEFAULT_BRIDGE_OPS;

        this.context = new ConnectionContext();
        this.context.serverAddress = host;
        this.context.httpsPort = httpsPort;
        this.context.streamConfig = config;
        this.context.serverCert = serverCert;

        // This is unique per connection
        this.context.riKey = generateRiAesKey();
        this.context.riKeyId = generateRiKeyId();

        this.isMonkey = ActivityManager.isUserAMonkey();
    }

    /**
     * Test-only constructor injecting a stub {@link BridgeOps} without touching Android framework APIs.
     */
    public NvConnection(BridgeOps bridgeOps) {
        this.appContext = null;
        this.cryptoProvider = null;
        this.uniqueId = "test";
        this.bridgeOps = bridgeOps != null ? bridgeOps : DEFAULT_BRIDGE_OPS;
        this.context = new ConnectionContext();
        this.isMonkey = false;
    }

    /**
     * Test helper exercising the exact single-instance permit + {@code MoonBridge} ownership
     * acquisition path without running HTTP app launch.
     */
    public boolean startBridgeOnlyForTesting(AudioRenderer audioRenderer,
                                             VideoDecoderRenderer videoDecoderRenderer,
                                             NvConnectionListener connectionListener) throws InterruptedException {
        return acquirePermitAndStartBridge(audioRenderer, videoDecoderRenderer, connectionListener,
                "", "", "", "", 0, 1920, 1080, 60, 10000, 1024, 0, 0, 0, 6000,
                new byte[16], new byte[16], 0, 0, 0);
    }

    public boolean ownsActiveBridge() {
        return ownsBridge.get();
    }

    public boolean isManualVideoEnabled() {
        return context.manualVideoEnabled;
    }

    public int getHttpsPort() {
        return context.httpsPort;
    }

    /**
     * Overrides the bitrate (kbps) used solely for this launched stream session without
     * mutating the caller's persisted preferences or base StreamConfiguration.
     */
    public void setSessionBitrateKbps(int bitrateKbps) {
        this.sessionBitrateOverrideKbps = bitrateKbps > 0 ? bitrateKbps : 0;
    }
    
    private static SecretKey generateRiAesKey() {
        try {
            KeyGenerator keyGen = KeyGenerator.getInstance("AES");

            // RI keys are 128 bits
            keyGen.init(128);

            return keyGen.generateKey();
        } catch (NoSuchAlgorithmException e) {
            e.printStackTrace();
            throw new RuntimeException(e);
        }
    }
    
    private static int generateRiKeyId() {
        return new SecureRandom().nextInt();
    }

    /**
     * Actively requests an IDR keyframe from the host via {@code LiRequestIdrFrame()} ONLY if
     * this exact {@link NvConnection} instance owns the live, started {@code MoonBridge} session.
     *
     * @return {@code true} if the IDR request was dispatched; {@code false} if this connection
     *         is stopped or does not own an active started bridge session.
     */
    public boolean requestIdrFrame() {
        if (stopped.get() || !ownsBridge.get()) {
            return false;
        }
        synchronized (MoonBridge.class) {
            synchronized (bridgeStateLock) {
                if (stopped.get() || activeBridgeOwner != this || !ownsBridge.get() || !activeBridgeStarted) {
                    return false;
                }
            }
            bridgeOps.requestIdrFrame();
            return true;
        }
    }

    public void stop() {
        stopped.set(true);

        // Interrupt start thread if waiting on HTTP I/O or connectionAllowed.acquire()
        Thread t = startThread;
        if (t != null && t != Thread.currentThread()) {
            t.interrupt();
        }

        // Interrupt any pending native LiStartConnection() ONLY if THIS exact NvConnection
        // instance owns the active MoonBridge session. Holding bridgeStateLock across the
        // non-blocking interrupt flag write prevents racing with permit handoff to a newer instance.
        synchronized (bridgeStateLock) {
            if (activeBridgeOwner == this && ownsBridge.get()) {
                bridgeOps.interruptConnection();
            }
        }

        // Moonlight-core is not thread-safe with respect to connection start and stop, so
        // we must not invoke that functionality in parallel. Only tear down MoonBridge if
        // THIS exact instance owns it so a stale/duplicate stop() can never kill a newer session.
        synchronized (MoonBridge.class) {
            boolean mustStopBridge;
            synchronized (bridgeStateLock) {
                mustStopBridge = (activeBridgeOwner == this && ownsBridge.compareAndSet(true, false));
                if (mustStopBridge) {
                    activeBridgeStarted = false;
                }
            }
            if (mustStopBridge) {
                try {
                    bridgeOps.stopConnection();
                } finally {
                    bridgeOps.cleanupBridge();
                    synchronized (bridgeStateLock) {
                        if (activeBridgeOwner == this) {
                            activeBridgeOwner = null;
                            activeBridgeStarted = false;
                        }
                    }
                }
            }
        }

        // Release the permit strictly once and only if this connection actually acquired it.
        if (permitAcquired.compareAndSet(true, false)) {
            connectionAllowed.release();
        }
    }

    private InetAddress resolveServerAddress() throws IOException {
        // Try to find an address that works for this host
        InetAddress[] addrs = InetAddress.getAllByName(context.serverAddress.address);
        for (InetAddress addr : addrs) {
            try (Socket s = new Socket()) {
                s.setSoLinger(true, 0);
                s.connect(new InetSocketAddress(addr, context.serverAddress.port), 1000);
                return addr;
            } catch (IOException e) {
                e.printStackTrace();
            }
        }

        // If we made it here, we didn't manage to find a working address. If DNS returned any
        // address, we'll use the first available address and hope for the best.
        if (addrs.length > 0) {
            return addrs[0];
        }
        else {
            throw new IOException("No addresses found for "+context.serverAddress);
        }
    }

    static boolean usesProviderOverlayTransport(NetworkRouter router,
                                                ComputerDetails.AddressTuple serverAddress) {
        return router != null && serverAddress != null
                && router.isProviderOverlayTransportAddress(serverAddress.address);
    }

    private boolean usesProviderOverlayTransport() {
        NetworkRouter router = NetworkRouter.getInstanceIfInitialized();
        if (router == null && appContext != null) {
            router = NetworkRouter.getInstance(appContext);
        }
        return usesProviderOverlayTransport(router,
                context != null ? context.serverAddress : null);
    }

    private int detectServerConnectionType() {
        // Any provider loopback proxy or overlay address must be treated as remote so
        // moonlight-common-c uses 1024B packets without fragmentation over the overlay MTU.
        if (usesProviderOverlayTransport()) {
            return StreamConfiguration.STREAM_CFG_REMOTE;
        }
        ConnectivityManager connMgr = (ConnectivityManager) appContext.getSystemService(Context.CONNECTIVITY_SERVICE);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Network activeNetwork = connMgr.getActiveNetwork();
            if (activeNetwork != null) {
                NetworkCapabilities netCaps = connMgr.getNetworkCapabilities(activeNetwork);
                if (netCaps != null) {
                    if (netCaps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
                            !netCaps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)) {
                        // VPNs are treated as remote connections
                        return StreamConfiguration.STREAM_CFG_REMOTE;
                    }
                    else if (netCaps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) {
                        // Cellular is always treated as remote to avoid any possible
                        // issues with 464XLAT or similar technologies.
                        return StreamConfiguration.STREAM_CFG_REMOTE;
                    }
                }

                // Check if the server address is on-link
                LinkProperties linkProperties = connMgr.getLinkProperties(activeNetwork);
                if (linkProperties != null) {
                    InetAddress serverAddress;
                    try {
                        serverAddress = resolveServerAddress();
                    } catch (IOException e) {
                        e.printStackTrace();

                        // We can't decide without being able to resolve the server address
                        return StreamConfiguration.STREAM_CFG_AUTO;
                    }

                    // If the address is in the NAT64 prefix, always treat it as remote
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        IpPrefix nat64Prefix = linkProperties.getNat64Prefix();
                        if (nat64Prefix != null && nat64Prefix.contains(serverAddress)) {
                            return StreamConfiguration.STREAM_CFG_REMOTE;
                        }
                    }

                    for (RouteInfo route : linkProperties.getRoutes()) {
                        // Skip non-unicast routes (which are all we get prior to Android 13)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && route.getType() != RouteInfo.RTN_UNICAST) {
                            continue;
                        }

                        // Find the first route that matches this address
                        if (route.matches(serverAddress)) {
                            // If there's no gateway, this is an on-link destination
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                // We want to use hasGateway() because getGateway() doesn't adhere
                                // to documented behavior of returning null for on-link addresses.
                                if (!route.hasGateway()) {
                                    return StreamConfiguration.STREAM_CFG_LOCAL;
                                }
                            }
                            else {
                                // getGateway() is documented to return null for on-link destinations,
                                // but it actually returns the unspecified address (0.0.0.0 or ::).
                                InetAddress gateway = route.getGateway();
                                if (gateway == null || gateway.isAnyLocalAddress()) {
                                    return StreamConfiguration.STREAM_CFG_LOCAL;
                                }
                            }

                            // We _should_ stop after the first matching route, but for some reason
                            // Android doesn't always report IPv6 routes in descending order of
                            // specificity and metric. To handle that case, we enumerate all matching
                            // routes, assuming that an on-link route will always be preferred.
                        }
                    }
                }
            }
        }
        else {
            NetworkInfo activeNetworkInfo = connMgr.getActiveNetworkInfo();
            if (activeNetworkInfo != null) {
                switch (activeNetworkInfo.getType()) {
                    case ConnectivityManager.TYPE_VPN:
                    case ConnectivityManager.TYPE_MOBILE:
                    case ConnectivityManager.TYPE_MOBILE_DUN:
                    case ConnectivityManager.TYPE_MOBILE_HIPRI:
                    case ConnectivityManager.TYPE_MOBILE_MMS:
                    case ConnectivityManager.TYPE_MOBILE_SUPL:
                    case ConnectivityManager.TYPE_WIMAX:
                        // VPNs and cellular connections are always remote connections
                        return StreamConfiguration.STREAM_CFG_REMOTE;
                }
            }
        }

        // If we can't determine the connection type, let moonlight-common-c decide.
        return StreamConfiguration.STREAM_CFG_AUTO;
    }
    
    private boolean startApp() throws XmlPullParserException, IOException
    {
        NvHTTP h = new NvHTTP(appContext, context.serverAddress, context.httpsPort, uniqueId,
                context.serverCert, cryptoProvider);
        boolean remoteByConfig = context.streamConfig.getRemote() == StreamConfiguration.STREAM_CFG_REMOTE;
        boolean remoteByVpn = NetHelper.isActiveNetworkVpn(appContext)
                && !NetHelper.isOnLinkLocalAddress(appContext, context.serverAddress.address);
        boolean remoteByOverlay = usesProviderOverlayTransport();
        if (!h.isUsingRemoteTimeouts() && (remoteByConfig || remoteByVpn || remoteByOverlay)) {
            h.setUseRemoteTimeouts(true);
        }

        String serverInfo = h.getServerInfo(true);
        
        context.serverAppVersion = h.getServerVersion(serverInfo);
        if (context.serverAppVersion == null) {
            context.connListener.displayMessage("Server version malformed");
            return false;
        }

        ComputerDetails details = h.getComputerDetails(serverInfo);
        context.isNvidiaServerSoftware = details.nvidiaServer;
        if (context.httpsPort == 0 && details.httpsPort != 0) {
            context.httpsPort = details.httpsPort;
        }

        // May be missing for older servers
        context.serverGfeVersion = h.getGfeVersion(serverInfo);
                
        if (h.getPairState(serverInfo) != PairingManager.PairState.PAIRED) {
            context.connListener.displayMessage("Device not paired with computer");
            return false;
        }

        String requestedMode = context.streamConfig.getSideLanternMode();
        context.effectiveSideLanternMode = null;
        context.manualVideoEnabled = false;
        if (requestedMode != null) {
            StreamModesResponse modes = h.getStreamModes();
            if (!modes.supportsDisplayModes()) {
                if (modes.isLegacyHost() && StreamModesResponse.MODE_PRIMARY.equals(requestedMode)) {
                    // Preserve normal GameStream on hosts without explicit display selection.
                    context.effectiveSideLanternMode = null;
                } else {
                    int msgRes = modes.isLegacyHost()
                            ? R.string.sl_target_legacy
                            : R.string.sl_target_error_discovery;
                    context.connListener.displayMessage(appContext.getString(msgRes));
                    return false;
                }
            } else if (!modes.isModeAvailable(requestedMode)) {
                context.connListener.displayMessage(
                        StreamModesResponse.getFailureMessage(appContext, modes.reasonForMode(requestedMode)));
                return false;
            } else {
                context.effectiveSideLanternMode = requestedMode;
                context.manualVideoEnabled = modes.supportsManualVideo();
            }
        }

        context.serverCodecModeSupport = (int)h.getServerCodecModeSupport(serverInfo);

        context.negotiatedHdr = (context.streamConfig.getSupportedVideoFormats() & MoonBridge.VIDEO_FORMAT_MASK_10BIT) != 0;
        if ((context.serverCodecModeSupport & 0x20200) == 0 && context.negotiatedHdr) {
            context.connListener.displayTransientMessage("Your PC GPU does not support streaming HDR. The stream will be SDR.");
            context.negotiatedHdr = false;
        }
        
        //
        // Decide on negotiated stream parameters now
        //
        
        // Check for a supported stream resolution
        if ((context.streamConfig.getWidth() > 4096 || context.streamConfig.getHeight() > 4096) &&
                (h.getServerCodecModeSupport(serverInfo) & 0x200) == 0 && context.isNvidiaServerSoftware) {
            context.connListener.displayMessage("Your host PC does not support streaming at resolutions above 4K.");
            return false;
        }
        else if ((context.streamConfig.getWidth() > 4096 || context.streamConfig.getHeight() > 4096) &&
                (context.streamConfig.getSupportedVideoFormats() & ~MoonBridge.VIDEO_FORMAT_MASK_H264) == 0) {
            context.connListener.displayMessage("Your streaming device must support HEVC or AV1 to stream at resolutions above 4K.");
            return false;
        }
        else if (context.streamConfig.getHeight() >= 2160 && !h.supports4K(serverInfo)) {
            // Client wants 4K but the server can't do it
            context.connListener.displayTransientMessage("You must update GeForce Experience to stream in 4K. The stream will be 1080p.");
            
            // Lower resolution to 1080p
            context.negotiatedWidth = 1920;
            context.negotiatedHeight = 1080;
        }
        else {
            // Take what the client wanted
            context.negotiatedWidth = context.streamConfig.getWidth();
            context.negotiatedHeight = context.streamConfig.getHeight();
        }

        // We will perform some connection type detection if the caller asked for it
        if (context.streamConfig.getRemote() == StreamConfiguration.STREAM_CFG_AUTO) {
            context.negotiatedRemoteStreaming = detectServerConnectionType();
            context.negotiatedPacketSize =
                    context.negotiatedRemoteStreaming == StreamConfiguration.STREAM_CFG_REMOTE ?
                            1024 : context.streamConfig.getMaxPacketSize();
        }
        else {
            context.negotiatedRemoteStreaming = context.streamConfig.getRemote();
            context.negotiatedPacketSize =
                    context.negotiatedRemoteStreaming == StreamConfiguration.STREAM_CFG_REMOTE ?
                            Math.min(context.streamConfig.getMaxPacketSize(), 1024) :
                            context.streamConfig.getMaxPacketSize();
        }
        if (usesProviderOverlayTransport()) {
            context.negotiatedRemoteStreaming = StreamConfiguration.STREAM_CFG_REMOTE;
            context.negotiatedPacketSize = Math.min(context.negotiatedPacketSize, 1024);
        }
        
        //
        // Video stream format will be decided during the RTSP handshake
        //
        
        NvApp app = context.streamConfig.getApp();
        
        // If the client did not provide an exact app ID, do a lookup with the applist
        if (!context.streamConfig.getApp().isInitialized()) {
            LimeLog.info("Using deprecated app lookup method - Please specify an app ID in your StreamConfiguration instead");
            app = h.getAppByName(context.streamConfig.getApp().getAppName());
            if (app == null) {
                context.connListener.displayMessage("The app " + context.streamConfig.getApp().getAppName() + " is not in GFE app list");
                return false;
            }
        }
        
        // If there's a game running, resume it
        if (h.getCurrentGame(serverInfo) != 0) {
            try {
                if (h.getCurrentGame(serverInfo) == app.getAppId() || context.streamConfig.getResumeAnyRunningSession()) {
                    if (!h.launchApp(context, "resume", app.getAppId(), context.negotiatedHdr)) {
                        context.connListener.displayMessage("Failed to resume existing session");
                        return false;
                    }
                } else {
                    return quitAndLaunch(h, context);
                }
            } catch (HostHttpResponseException e) {
                if (e.getErrorCode() == 470) {
                    // This is the error you get when you try to resume a session that's not yours.
                    // Because this is fairly common, we'll display a more detailed message.
                    context.connListener.displayMessage("This session wasn't started by this device," +
                            " so it cannot be resumed. End streaming on the original " +
                            "device or the PC itself and try again. (Error code: "+e.getErrorCode()+")");
                    return false;
                }
                else if (e.getErrorCode() == 525) {
                    context.connListener.displayMessage("The application is minimized. Resume it on the PC manually or " +
                            "quit the session and start streaming again.");
                    return false;
                } else {
                    throw e;
                }
            }
            
            LimeLog.info("Resumed existing game session");
            return true;
        }
        else {
            return launchNotRunningApp(h, context);
        }
    }

    protected boolean quitAndLaunch(NvHTTP h, ConnectionContext context) throws IOException,
            XmlPullParserException {
        try {
            if (!h.quitApp()) {
                context.connListener.displayMessage("Failed to quit previous session! You must quit it manually");
                return false;
            } 
        } catch (HostHttpResponseException e) {
            if (e.getErrorCode() == 599) {
                context.connListener.displayMessage("This session wasn't started by this device," +
                        " so it cannot be quit. End streaming on the original " +
                        "device or the PC itself. (Error code: "+e.getErrorCode()+")");
                return false;
            }
            else {
                throw e;
            }
        }

        return launchNotRunningApp(h, context);
    }
    
    private boolean launchNotRunningApp(NvHTTP h, ConnectionContext context)
            throws IOException, XmlPullParserException {
        // Launch the app since it's not running
        if (!h.launchApp(context, "launch", context.streamConfig.getApp().getAppId(), context.negotiatedHdr)) {
            context.connListener.displayMessage("Failed to launch application");
            return false;
        }
        
        LimeLog.info("Launched new game session");
        
        return true;
    }

    public void start(final AudioRenderer audioRenderer, final VideoDecoderRenderer videoDecoderRenderer, final NvConnectionListener connectionListener)
    {
        Thread t = new Thread(new Runnable() {
            public void run() {
                if (stopped.get()) {
                    return;
                }
                context.connListener = connectionListener;
                context.videoCapabilities = videoDecoderRenderer.getCapabilities();

                String appName = context.streamConfig.getApp().getAppName();

                context.connListener.stageStarting(appName);

                try {
                    if (!startApp()) {
                        if (!stopped.get()) {
                            context.connListener.stageFailed(appName, 0, 0);
                        }
                        return;
                    }
                    if (stopped.get()) {
                        return;
                    }
                    context.connListener.stageComplete(appName);
                } catch (HostHttpResponseException e) {
                    e.printStackTrace();
                    if (!stopped.get()) {
                        String errorMessage = e.getSideLanternReason() != null
                                ? StreamModesResponse.getFailureMessage(appContext, e.getSideLanternReason())
                                : e.getMessage();
                        context.connListener.displayMessage(errorMessage);
                        context.connListener.stageFailed(appName, 0, e.getErrorCode());
                    }
                    return;
                } catch (XmlPullParserException | IOException e) {
                    e.printStackTrace();
                    if (!stopped.get()) {
                        context.connListener.displayMessage(e.getMessage());
                        context.connListener.stageFailed(appName, MoonBridge.ML_PORT_FLAG_TCP_47984 | MoonBridge.ML_PORT_FLAG_TCP_47989, 0);
                    }
                    return;
                }

                if (stopped.get()) {
                    return;
                }

                ByteBuffer ib = ByteBuffer.allocate(16);
                ib.putInt(context.riKeyId);

                // Acquire the connection semaphore to ensure we only have one
                // connection going at once.
                int effectiveBitrate = sessionBitrateOverrideKbps > 0
                        ? sessionBitrateOverrideKbps
                        : context.streamConfig.getBitrate();
                try {
                    acquirePermitAndStartBridge(
                            audioRenderer, videoDecoderRenderer, connectionListener,
                            context.serverAddress.address,
                            context.serverAppVersion, context.serverGfeVersion, context.rtspSessionUrl,
                            context.serverCodecModeSupport,
                            context.negotiatedWidth, context.negotiatedHeight,
                            context.streamConfig.getRefreshRate(), effectiveBitrate,
                            context.negotiatedPacketSize, context.negotiatedRemoteStreaming,
                            context.streamConfig.getAudioConfiguration().toInt(),
                            context.streamConfig.getSupportedVideoFormats(),
                            context.streamConfig.getClientRefreshRateX100(),
                            context.riKey.getEncoded(), ib.array(),
                            context.videoCapabilities,
                            context.streamConfig.getColorSpace(),
                            context.streamConfig.getColorRange());
                } catch (InterruptedException e) {
                    if (!stopped.get()) {
                        context.connListener.displayMessage(e.getMessage());
                        context.connListener.stageFailed(appName, 0, 0);
                    }
                    return;
                }
            }
        });
        startThread = t;
        t.start();
    }

    private boolean acquirePermitAndStartBridge(
            AudioRenderer audioRenderer, VideoDecoderRenderer videoDecoderRenderer,
            NvConnectionListener connectionListener,
            String address, String appVersion, String gfeVersion, String rtspSessionUrl,
            int serverCodecModeSupport, int width, int height, int fps, int bitrate,
            int packetSize, int streamingRemotely, int audioConfig, int supportedVideoFormats,
            int clientRefreshRateX100, byte[] riAesKey, byte[] riAesIv,
            int videoCapabilities, int colorSpace, int colorRange) throws InterruptedException {
        if (stopped.get()) {
            return false;
        }
        connectionAllowed.acquire();
        permitAcquired.set(true);

        if (stopped.get()) {
            if (permitAcquired.compareAndSet(true, false)) {
                connectionAllowed.release();
            }
            return false;
        }

        // Moonlight-core is not thread-safe with respect to connection start and stop, so
        // we must not invoke that functionality in parallel.
        synchronized (MoonBridge.class) {
            if (stopped.get()) {
                if (permitAcquired.compareAndSet(true, false)) {
                    connectionAllowed.release();
                }
                return false;
            }
            synchronized (bridgeStateLock) {
                activeBridgeOwner = this;
                activeBridgeStarted = false;
                ownsBridge.set(true);
            }
            bridgeOps.setupBridge(videoDecoderRenderer, audioRenderer, connectionListener);
            int ret = bridgeOps.startConnection(address, appVersion, gfeVersion, rtspSessionUrl,
                    serverCodecModeSupport, width, height, fps, bitrate, packetSize,
                    streamingRemotely, audioConfig, supportedVideoFormats, clientRefreshRateX100,
                    riAesKey, riAesIv, videoCapabilities, colorSpace, colorRange);
            if (ret != 0) {
                // LiStartConnection() failed, so the caller is not expected to stop the
                // connection themselves. Release bridge ownership and semaphore permit here.
                bridgeOps.cleanupBridge();
                synchronized (bridgeStateLock) {
                    if (activeBridgeOwner == this) {
                        activeBridgeOwner = null;
                        activeBridgeStarted = false;
                    }
                    ownsBridge.set(false);
                }
                if (permitAcquired.compareAndSet(true, false)) {
                    connectionAllowed.release();
                }
                return false;
            }
            synchronized (bridgeStateLock) {
                if (activeBridgeOwner == this) {
                    activeBridgeStarted = true;
                }
            }
            return true;
        }
    }
    
    public void sendMouseMove(final short deltaX, final short deltaY)
    {
        if (!isMonkey) {
            MoonBridge.sendMouseMove(deltaX, deltaY);
        }
    }

    public void sendMousePosition(short x, short y, short referenceWidth, short referenceHeight)
    {
        if (!isMonkey) {
            MoonBridge.sendMousePosition(x, y, referenceWidth, referenceHeight);
        }
    }

    public void sendMouseMoveAsMousePosition(short deltaX, short deltaY, short referenceWidth, short referenceHeight)
    {
        if (!isMonkey) {
            MoonBridge.sendMouseMoveAsMousePosition(deltaX, deltaY, referenceWidth, referenceHeight);
        }
    }

    public void sendMouseButtonDown(final byte mouseButton)
    {
        if (!isMonkey) {
            MoonBridge.sendMouseButton(MouseButtonPacket.PRESS_EVENT, mouseButton);
        }
    }
    
    public void sendMouseButtonUp(final byte mouseButton)
    {
        if (!isMonkey) {
            MoonBridge.sendMouseButton(MouseButtonPacket.RELEASE_EVENT, mouseButton);
        }
    }
    
    public void sendControllerInput(final short controllerNumber,
            final short activeGamepadMask, final int buttonFlags,
            final byte leftTrigger, final byte rightTrigger,
            final short leftStickX, final short leftStickY,
            final short rightStickX, final short rightStickY)
    {
        if (!isMonkey) {
            MoonBridge.sendMultiControllerInput(controllerNumber, activeGamepadMask, buttonFlags,
                    leftTrigger, rightTrigger, leftStickX, leftStickY, rightStickX, rightStickY);
        }
    }

    public void sendKeyboardInput(final short keyMap, final byte keyDirection, final byte modifier, final byte flags) {
        if (!isMonkey) {
            MoonBridge.sendKeyboardInput(keyMap, keyDirection, modifier, flags);
        }
    }
    
    public void sendMouseScroll(final byte scrollClicks) {
        if (!isMonkey) {
            MoonBridge.sendMouseHighResScroll((short)(scrollClicks * 120)); // WHEEL_DELTA
        }
    }

    public void sendMouseHScroll(final byte scrollClicks) {
        if (!isMonkey) {
            MoonBridge.sendMouseHighResHScroll((short)(scrollClicks * 120)); // WHEEL_DELTA
        }
    }

    public void sendMouseHighResScroll(final short scrollAmount) {
        if (!isMonkey) {
            MoonBridge.sendMouseHighResScroll(scrollAmount);
        }
    }

    public void sendMouseHighResHScroll(final short scrollAmount) {
        if (!isMonkey) {
            MoonBridge.sendMouseHighResHScroll(scrollAmount);
        }
    }

    public int sendTouchEvent(byte eventType, int pointerId, float x, float y, float pressureOrDistance,
                              float contactAreaMajor, float contactAreaMinor, short rotation) {
        if (!isMonkey) {
            return MoonBridge.sendTouchEvent(eventType, pointerId, x, y, pressureOrDistance,
                    contactAreaMajor, contactAreaMinor, rotation);
        }
        else {
            return MoonBridge.LI_ERR_UNSUPPORTED;
        }
    }

    public int sendPenEvent(byte eventType, byte toolType, byte penButtons, float x, float y,
                            float pressureOrDistance, float contactAreaMajor, float contactAreaMinor,
                            short rotation, byte tilt) {
        if (!isMonkey) {
            return MoonBridge.sendPenEvent(eventType, toolType, penButtons, x, y, pressureOrDistance,
                    contactAreaMajor, contactAreaMinor, rotation, tilt);
        }
        else {
            return MoonBridge.LI_ERR_UNSUPPORTED;
        }
    }

    public int sendControllerArrivalEvent(byte controllerNumber, short activeGamepadMask, byte type,
                                          int supportedButtonFlags, short capabilities) {
        return MoonBridge.sendControllerArrivalEvent(controllerNumber, activeGamepadMask, type, supportedButtonFlags, capabilities);
    }

    public int sendControllerTouchEvent(byte controllerNumber, byte eventType, int pointerId,
                                        float x, float y, float pressure) {
        if (!isMonkey) {
            return MoonBridge.sendControllerTouchEvent(controllerNumber, eventType, pointerId, x, y, pressure);
        }
        else {
            return MoonBridge.LI_ERR_UNSUPPORTED;
        }
    }

    public int sendControllerMotionEvent(byte controllerNumber, byte motionType,
                                         float x, float y, float z) {
        if (!isMonkey) {
            return MoonBridge.sendControllerMotionEvent(controllerNumber, motionType, x, y, z);
        }
        else {
            return MoonBridge.LI_ERR_UNSUPPORTED;
        }
    }

    public void sendControllerBatteryEvent(byte controllerNumber, byte batteryState, byte batteryPercentage) {
        MoonBridge.sendControllerBatteryEvent(controllerNumber, batteryState, batteryPercentage);
    }

    public void sendUtf8Text(final String text) {
        if (!isMonkey && text != null && !text.isEmpty()) {
            MoonBridge.sendUtf8Text(text);
        }
    }

    public static String findExternalAddressForMdns(String stunHostname, int stunPort) {
        return MoonBridge.findExternalAddressIP4(stunHostname, stunPort);
    }
}
