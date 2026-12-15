package com.limelight.computers;

import java.io.IOException;
import java.io.OutputStream;
import java.io.StringReader;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.UnknownHostException;
import java.util.HashSet;
import java.util.LinkedList;
import java.util.List;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.locks.Lock;
import java.util.concurrent.locks.ReentrantLock;

import com.limelight.LimeLog;
import com.limelight.binding.PlatformBinding;
import com.limelight.discovery.DiscoveryService;
import com.limelight.nvstream.NvConnection;
import com.limelight.nvstream.http.ComputerDetails;
import com.limelight.nvstream.http.NvApp;
import com.limelight.nvstream.http.NvHTTP;
import com.limelight.nvstream.http.PairingManager;
import com.limelight.tailscale.TailscaleManager;
import com.limelight.tailscale.TailscaleState;
import com.limelight.nvstream.mdns.MdnsComputer;
import com.limelight.nvstream.mdns.MdnsDiscoveryListener;
import com.limelight.utils.CacheHelper;
import com.limelight.utils.DeviceNameHelper;
import com.limelight.utils.NetHelper;
import com.limelight.utils.ServerHelper;

import android.app.Service;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.ServiceConnection;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.Binder;
import android.os.Build;
import android.os.IBinder;
import android.os.SystemClock;

import org.xmlpull.v1.XmlPullParserException;

public class ComputerManagerService extends Service {
    private static final int SERVERINFO_POLLING_PERIOD_MS = 1500;
    private static final int APPLIST_POLLING_PERIOD_MS = 30000;
    private static final int APPLIST_FAILED_POLLING_RETRY_MS = 2000;
    private static final int MDNS_QUERY_PERIOD_MS = 1000;
    private static final int OFFLINE_POLL_TRIES = 3;
    private static final int INITIAL_POLL_TRIES = 2;
    private static final int EMPTY_LIST_THRESHOLD = 3;
    private static final int POLL_DATA_TTL_MS = 30000;
    private static final int TAILSCALE_PROBE_TIMEOUT_MS = 2500;

    private enum PollOutcome {
        ONLINE,
        CHECKING,
        OFFLINE
    }

    private final ComputerManagerBinder binder = new ComputerManagerBinder();

    private ComputerDatabaseManager dbManager;
    private final AtomicInteger dbRefCount = new AtomicInteger(0);

    private IdentityManager idManager;
    private final LinkedList<PollingTuple> pollingTuples = new LinkedList<>();
    private ComputerManagerListener listener = null;
    private final AtomicInteger activePolls = new AtomicInteger(0);
    private boolean pollingActive = false;
    private final Lock defaultNetworkLock = new ReentrantLock();

    private ConnectivityManager.NetworkCallback networkCallback;

    private DiscoveryService.DiscoveryBinder discoveryBinder;
    private final ServiceConnection discoveryServiceConnection = new ServiceConnection() {
        public void onServiceConnected(ComponentName className, IBinder binder) {
            synchronized (discoveryServiceConnection) {
                DiscoveryService.DiscoveryBinder privateBinder = ((DiscoveryService.DiscoveryBinder)binder);

                // Set us as the event listener
                privateBinder.setListener(createDiscoveryListener());

                // Signal a possible waiter that we're all setup
                discoveryBinder = privateBinder;
                discoveryServiceConnection.notifyAll();
            }
        }

        public void onServiceDisconnected(ComponentName className) {
            discoveryBinder = null;
        }
    };

    private PollOutcome runPoll(ComputerDetails details, boolean newPc, int offlineCount) throws InterruptedException {
        if (!getLocalDatabaseReference()) {
            return PollOutcome.OFFLINE;
        }

        final int pollTriesBeforeOffline = details.state == ComputerDetails.State.UNKNOWN ?
                INITIAL_POLL_TRIES : OFFLINE_POLL_TRIES;

        activePolls.incrementAndGet();

        // Poll the machine
        PollOutcome outcome;
        try {
            outcome = pollComputerWithStatus(details);
            if (outcome == PollOutcome.CHECKING) {
                if (details.state != ComputerDetails.State.UNKNOWN) {
                    details.state = ComputerDetails.State.UNKNOWN;
                    if (!newPc && listener != null) {
                        listener.notifyComputerUpdated(details);
                    }
                }
                releaseLocalDatabaseReference();
                return PollOutcome.CHECKING;
            }
            if (outcome == PollOutcome.OFFLINE) {
                if (!newPc && offlineCount < pollTriesBeforeOffline) {
                    // Return without calling the listener
                    releaseLocalDatabaseReference();
                    return PollOutcome.OFFLINE;
                }

                details.state = ComputerDetails.State.OFFLINE;
                TailscaleManager.getInstance(this).clearHostRoute(details.uuid);
            }
        } catch (InterruptedException e) {
            releaseLocalDatabaseReference();
            throw e;
        } finally {
            activePolls.decrementAndGet();
        }

        // If it's online, update our persistent state
        if (details.state == ComputerDetails.State.ONLINE) {
            ComputerDetails existingComputer = dbManager.getComputerByUUID(details.uuid);

            // Check if it's in the database because it could have been
            // removed after this was issued
            if (!newPc && existingComputer == null) {
                // It's gone
                releaseLocalDatabaseReference();
                return PollOutcome.OFFLINE;
            }

            // If we already have an entry for this computer in the DB, we must
            // combine the existing data with this new data (which may be partially available
            // due to detecting the PC via mDNS) without the saved external address. If we
            // write to the DB without doing this first, we can overwrite our existing data.
            if (existingComputer != null) {
                existingComputer.update(details);
                dbManager.updateComputer(existingComputer);
            }
            else {
                try {
                    // If the active address is a site-local address (RFC 1918),
                    // then use STUN to populate the external address field if
                    // it's not set already.
                    if (details.remoteAddress == null && details.activeAddress != null) {
                        InetAddress addr = InetAddress.getByName(details.activeAddress.address);
                        if (addr.isSiteLocalAddress()) {
                            populateExternalAddress(details);
                        }
                    }
                } catch (UnknownHostException ignored) {}

                dbManager.updateComputer(details);
            }
        }

        // Don't call the listener if this is a failed lookup of a new PC
        if ((!newPc || details.state == ComputerDetails.State.ONLINE) && listener != null) {
            listener.notifyComputerUpdated(details);
        }

        releaseLocalDatabaseReference();
        return outcome;
    }

    private Thread createPollingThread(final PollingTuple tuple) {
        Thread t = new Thread() {
            @Override
            public void run() {

                int offlineCount = 0;
                while (!isInterrupted() && pollingActive && tuple.thread == this) {
                    try {
                        // Only allow one request to the machine at a time
                        synchronized (tuple.networkLock) {
                            // Check if this poll has modified the details
                            PollOutcome outcome = runPoll(tuple.computer, false, offlineCount);
                            if (outcome == PollOutcome.OFFLINE) {
                                LimeLog.warning(tuple.computer.name + " is offline (try " + offlineCount + ")");
                                offlineCount++;
                            } else if (outcome == PollOutcome.CHECKING) {
                                offlineCount = 0;
                            } else {
                                tuple.lastSuccessfulPollMs = SystemClock.elapsedRealtime();
                                offlineCount = 0;
                            }
                        }

                        // Wait until the next polling interval
                        Thread.sleep(SERVERINFO_POLLING_PERIOD_MS);
                    } catch (InterruptedException e) {
                        break;
                    }
                }
            }
        };
        t.setName("Polling thread for " + tuple.computer.name);
        return t;
    }

    public class ComputerManagerBinder extends Binder {
        public void startPolling(ComputerManagerListener listener) {
            // Polling is active
            pollingActive = true;

            // Set the listener
            ComputerManagerService.this.listener = listener;

            // Start mDNS autodiscovery too
            discoveryBinder.startDiscovery(MDNS_QUERY_PERIOD_MS);

            synchronized (pollingTuples) {
                for (PollingTuple tuple : pollingTuples) {
                    // Enforce the poll data TTL
                    if (SystemClock.elapsedRealtime() - tuple.lastSuccessfulPollMs > POLL_DATA_TTL_MS) {
                        LimeLog.info("Timing out polled state for "+tuple.computer.name);
                        tuple.computer.state = ComputerDetails.State.UNKNOWN;
                    }

                    // Report this computer initially
                    listener.notifyComputerUpdated(tuple.computer);

                    // This polling thread might already be there
                    if (tuple.thread == null) {
                        tuple.thread = createPollingThread(tuple);
                        tuple.thread.start();
                    }
                }
            }
        }

        public void waitForReady() {
            synchronized (discoveryServiceConnection) {
                try {
                    while (discoveryBinder == null) {
                        // Wait for the bind notification
                        discoveryServiceConnection.wait(1000);
                    }
                } catch (InterruptedException e) {
                    e.printStackTrace();

                    // InterruptedException clears the thread's interrupt status. Since we can't
                    // handle that here, we will re-interrupt the thread to set the interrupt
                    // status back to true.
                    Thread.currentThread().interrupt();
                }
            }
        }

        public void waitForPollingStopped() {
            while (activePolls.get() != 0) {
                try {
                    Thread.sleep(250);
                } catch (InterruptedException e) {
                    e.printStackTrace();

                    // InterruptedException clears the thread's interrupt status. Since we can't
                    // handle that here, we will re-interrupt the thread to set the interrupt
                    // status back to true.
                    Thread.currentThread().interrupt();
                }
            }
        }

        public boolean addComputerBlocking(ComputerDetails fakeDetails) throws InterruptedException {
            return ComputerManagerService.this.addComputerBlocking(fakeDetails);
        }

        public ComputerDetails connectViaLoopbackProxy(int port) {
            return ComputerManagerService.this.connectViaLoopbackProxy(port);
        }

        public void removeComputer(ComputerDetails computer) {
            ComputerManagerService.this.removeComputer(computer);
        }

        public void refreshDiscovery() {
            if (discoveryBinder != null) {
                discoveryBinder.refreshDiscovery(MDNS_QUERY_PERIOD_MS);
            }
        }

        public void stopPolling() {
            // Just call the unbind handler to cleanup
            ComputerManagerService.this.onUnbind(null);
        }

        public ApplistPoller createAppListPoller(ComputerDetails computer) {
            return new ApplistPoller(computer);
        }

        public String getUniqueId() {
            return idManager.getUniqueId();
        }

        public ComputerDetails getComputer(String uuid) {
            synchronized (pollingTuples) {
                for (PollingTuple tuple : pollingTuples) {
                    if (uuid.equals(tuple.computer.uuid)) {
                        return tuple.computer;
                    }
                }
            }

            return null;
        }

        public void invalidateStateForComputer(String uuid) {
            synchronized (pollingTuples) {
                for (PollingTuple tuple : pollingTuples) {
                    if (uuid.equals(tuple.computer.uuid)) {
                        // We need the network lock to prevent a concurrent poll
                        // from wiping this change out
                        synchronized (tuple.networkLock) {
                            tuple.computer.state = ComputerDetails.State.UNKNOWN;
                        }
                    }
                }
            }
        }

        public void invalidateTailscaleHosts() {
            TailscaleManager ts = TailscaleManager.getInstance(ComputerManagerService.this);
            java.util.List<ComputerDetails> toNotify = new java.util.ArrayList<>();
            synchronized (pollingTuples) {
                for (PollingTuple tuple : pollingTuples) {
                    String uuid = tuple.computer.uuid;
                    TailscaleState.HostRoute route = ts.getHostRoute(uuid);
                    boolean shouldCheck = route.isTailscale()
                            || (route != TailscaleState.HostRoute.LAN
                                    && ts.hasTailscaleAssociationForHost(tuple.computer));
                    if (shouldCheck) {
                        tuple.computer.state = ComputerDetails.State.UNKNOWN;
                        if (route.isTailscale()) {
                            ts.clearHostRoute(uuid);
                        }
                        toNotify.add(tuple.computer);
                    }
                }
            }
            ComputerManagerListener currentListener = listener;
            if (currentListener != null) {
                for (ComputerDetails computer : toNotify) {
                    currentListener.notifyComputerUpdated(computer);
                }
            }
        }
    }

    @Override
    public boolean onUnbind(Intent intent) {
        if (discoveryBinder != null) {
            // Stop mDNS autodiscovery
            discoveryBinder.stopDiscovery();
        }

        // Stop polling
        pollingActive = false;
        synchronized (pollingTuples) {
            for (PollingTuple tuple : pollingTuples) {
                if (tuple.thread != null) {
                    // Interrupt and remove the thread
                    tuple.thread.interrupt();
                    tuple.thread = null;
                }
            }
        }

        // Remove the listener
        listener = null;

        return false;
    }

    private void populateExternalAddress(ComputerDetails details) {
        boolean boundToNetwork = false;
        boolean activeNetworkIsVpn = NetHelper.isActiveNetworkVpn(this);
        ConnectivityManager connMgr = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);

        // Check if we're currently connected to a VPN which may send our
        // STUN request from an unexpected interface
        if (activeNetworkIsVpn) {
            // Acquire the default network lock since we could be changing global process state
            defaultNetworkLock.lock();

            // On Lollipop or later, we can bind our process to the underlying interface
            // to ensure our STUN request goes out on that interface or not at all (which is
            // preferable to getting a VPN endpoint address back).
            Network[] networks = connMgr.getAllNetworks();
            for (Network net : networks) {
                NetworkCapabilities netCaps = connMgr.getNetworkCapabilities(net);
                if (netCaps != null) {
                    if (!netCaps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) &&
                            !netCaps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                        // This network looks like an underlying multicast-capable transport,
                        // so let's guess that it's probably where our mDNS response came from.
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            if (connMgr.bindProcessToNetwork(net)) {
                                boundToNetwork = true;
                                break;
                            }
                        } else if (ConnectivityManager.setProcessDefaultNetwork(net)) {
                            boundToNetwork = true;
                            break;
                        }
                    }
                }
            }

            // Perform the STUN request if we're not on a VPN or if we bound to a network
            if (!activeNetworkIsVpn || boundToNetwork) {
                String stunResolvedAddress = NvConnection.findExternalAddressForMdns("stun.moonlight-stream.org", 3478);
                if (stunResolvedAddress != null) {
                    // We don't know for sure what the external port is, so we will have to guess.
                    // When we contact the PC (if we haven't already), it will update the port.
                    details.remoteAddress = new ComputerDetails.AddressTuple(stunResolvedAddress, details.guessExternalPort());
                }
            }

            // Unbind from the network
            if (boundToNetwork) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    connMgr.bindProcessToNetwork(null);
                } else {
                    ConnectivityManager.setProcessDefaultNetwork(null);
                }
            }

            // Unlock the network state
            if (activeNetworkIsVpn) {
                defaultNetworkLock.unlock();
            }
        }
    }

    private MdnsDiscoveryListener createDiscoveryListener() {
        return new MdnsDiscoveryListener() {
            @Override
            public void notifyComputerAdded(MdnsComputer computer) {
                ComputerDetails details = new ComputerDetails();

                // Populate the computer template with mDNS info
                if (computer.getLocalAddress() != null) {
                    details.localAddress = new ComputerDetails.AddressTuple(computer.getLocalAddress().getHostAddress(), computer.getPort());

                    // Since we're on the same network, we can use STUN to find
                    // our WAN address, which is also very likely the WAN address
                    // of the PC. We can use this later to connect remotely.
                    if (computer.getLocalAddress() instanceof Inet4Address) {
                        populateExternalAddress(details);
                    }
                }
                if (computer.getIpv6Address() != null) {
                    details.ipv6Address = new ComputerDetails.AddressTuple(computer.getIpv6Address().getHostAddress(), computer.getPort());
                }

                try {
                    // Kick off a blocking serverinfo poll on this machine
                    if (!addComputerBlocking(details)) {
                        LimeLog.warning("Auto-discovered PC failed to respond: "+details);
                    }
                } catch (InterruptedException e) {
                    e.printStackTrace();

                    // InterruptedException clears the thread's interrupt status. Since we can't
                    // handle that here, we will re-interrupt the thread to set the interrupt
                    // status back to true.
                    Thread.currentThread().interrupt();
                }
            }

            @Override
            public void notifyDiscoveryFailure(Exception e) {
                LimeLog.severe("mDNS discovery failed");
                e.printStackTrace();
            }
        };
    }

    private void addTuple(ComputerDetails details) {
        synchronized (pollingTuples) {
            for (PollingTuple tuple : pollingTuples) {
                // Check if this is the same computer
                if (tuple.computer.uuid.equals(details.uuid)) {
                    // Update the saved computer with potentially new details
                    tuple.computer.update(details);

                    // Start a polling thread if polling is active
                    if (pollingActive && tuple.thread == null) {
                        tuple.thread = createPollingThread(tuple);
                        tuple.thread.start();
                    }

                    // Found an entry so we're done
                    return;
                }
            }

            // If we got here, we didn't find an entry
            PollingTuple tuple = new PollingTuple(details, null);
            if (pollingActive) {
                tuple.thread = createPollingThread(tuple);
            }
            pollingTuples.add(tuple);
            if (tuple.thread != null) {
                tuple.thread.start();
            }
        }
    }

    public boolean addComputerBlocking(ComputerDetails fakeDetails) throws InterruptedException {
        // Block while we try to fill the details

        // We cannot use runPoll() here because it will attempt to persist the state of the machine
        // in the database, which would be bad because we don't have our pinned cert loaded yet.
        if (pollComputer(fakeDetails)) {
            // See if we have record of this PC to pull its pinned cert
            synchronized (pollingTuples) {
                for (PollingTuple tuple : pollingTuples) {
                    if (tuple.computer.uuid.equals(fakeDetails.uuid)) {
                        fakeDetails.serverCert = tuple.computer.serverCert;
                        break;
                    }
                }
            }

            // Poll again, possibly with the pinned cert, to get accurate pairing information.
            // This will insert the host into the database too.
            runPoll(fakeDetails, true, 0);
        }

        // If the machine is reachable, it was successful
        if (fakeDetails.state == ComputerDetails.State.ONLINE) {
            LimeLog.info("New PC ("+fakeDetails.name+") is UUID "+fakeDetails.uuid);

            // Start a polling thread for this machine
            addTuple(fakeDetails);
            return true;
        }
        else {
            return false;
        }
    }

    /**
     * Probes the currently active embedded Tailscale loopback proxy at 127.0.0.1:{@code port},
     * reuses any existing pinned serverCert for the discovered UUID, and updates the host's
     * transient activeAddress without persisting 127.0.0.1 into manualAddress.
     */
    public ComputerDetails connectViaLoopbackProxy(int port) {
        int safePort = port > 0 ? port : TailscaleState.DEFAULT_BASE_PORT;
        ComputerDetails.AddressTuple loopback = new ComputerDetails.AddressTuple(
                TailscaleState.LOOPBACK_HOST,
                safePort);

        ComputerDetails probe = new ComputerDetails();
        ComputerDetails initial = tryPollIp(probe, loopback);
        if (initial == null || initial.uuid == null) {
            return null;
        }

        ComputerDetails existing = null;
        synchronized (pollingTuples) {
            for (PollingTuple tuple : pollingTuples) {
                if (initial.uuid.equals(tuple.computer.uuid)) {
                    existing = tuple.computer;
                    break;
                }
            }
        }

        ComputerDetails target = existing != null ? existing : new ComputerDetails();
        if (existing == null) {
            target.uuid = initial.uuid;
        }

        ComputerDetails verified = tryPollIp(target, loopback);
        if (verified == null) {
            verified = initial;
        }
        verified.activeAddress = loopback;
        verified.state = ComputerDetails.State.ONLINE;
        verified.manualAddress = null;
        target.update(verified);

        TailscaleManager ts = TailscaleManager.getInstance(this);
        if (target.uuid != null && !target.uuid.isEmpty()) {
            String targetIp = ts.getActiveTargetIp();
            if (targetIp != null && !targetIp.isEmpty()) {
                ts.setActiveTargetUuid(target.uuid, targetIp);
                ts.bindHostUuidFromActiveTarget(target.uuid, target.name, safePort);
            }
        }

        if (getLocalDatabaseReference()) {
            dbManager.updateComputer(target);
            releaseLocalDatabaseReference();
        }
        if (existing == null) {
            addTuple(target);
        }
        if (listener != null) {
            listener.notifyComputerUpdated(target);
        }
        return target;
    }

    public void removeComputer(ComputerDetails computer) {
        if (!getLocalDatabaseReference()) {
            return;
        }

        // Remove it from the database
        dbManager.deleteComputer(computer);
        TailscaleManager.getInstance(this).removeHostBinding(computer.uuid);

        synchronized (pollingTuples) {
            // Remove the computer from the computer list
            for (PollingTuple tuple : pollingTuples) {
                if (tuple.computer.uuid.equals(computer.uuid)) {
                    if (tuple.thread != null) {
                        // Interrupt the thread on this entry
                        tuple.thread.interrupt();
                        tuple.thread = null;
                    }
                    pollingTuples.remove(tuple);
                    break;
                }
            }
        }

        releaseLocalDatabaseReference();

        if (pollingActive && discoveryBinder != null) {
            discoveryBinder.refreshDiscovery(MDNS_QUERY_PERIOD_MS);
        }
    }

    private boolean getLocalDatabaseReference() {
        if (dbRefCount.get() == 0) {
            return false;
        }

        dbRefCount.incrementAndGet();
        return true;
    }

    private void releaseLocalDatabaseReference() {
        if (dbRefCount.decrementAndGet() == 0) {
            dbManager.close();
        }
    }

    private ComputerDetails tryPollIp(ComputerDetails details, ComputerDetails.AddressTuple address) {
        try {
            // If the current address's port number matches the active address's port number, we can also assume
            // the HTTPS port will also match. This assumption is currently safe because Sunshine sets all ports
            // as offsets from the base HTTP port and doesn't allow custom HttpsPort responses for WAN vs LAN.
            boolean portMatchesActiveAddress = details.state == ComputerDetails.State.ONLINE &&
                    details.activeAddress != null && address.port == details.activeAddress.port;

            NvHTTP http = new NvHTTP(ComputerManagerService.this, address, portMatchesActiveAddress ? details.httpsPort : 0, idManager.getUniqueId(), details.serverCert,
                    PlatformBinding.getCryptoProvider(ComputerManagerService.this));

            // If this PC is currently online at this address, extend the timeouts to allow more time for the PC to respond.
            boolean isLikelyOnline = details.state == ComputerDetails.State.ONLINE && address.equals(details.activeAddress);

            ComputerDetails newDetails = http.getComputerDetails(isLikelyOnline);

            // Check if this is the PC we expected
            if (newDetails.uuid == null) {
                LimeLog.severe("Polling returned no UUID!");
                return null;
            }
            // details.uuid can be null on initial PC add
            else if (details.uuid != null && !details.uuid.equals(newDetails.uuid)) {
                // We got the wrong PC!
                LimeLog.info("Polling returned the wrong PC!");
                return null;
            }

            return newDetails;
        } catch (XmlPullParserException e) {
            e.printStackTrace();
            return null;
        } catch (IOException e) {
            return null;
        }
    }

    private static class ParallelPollTuple {
        public ComputerDetails.AddressTuple address;
        public ComputerDetails existingDetails;

        public boolean complete;
        public Thread pollingThread;
        public ComputerDetails returnedDetails;

        public ParallelPollTuple(ComputerDetails.AddressTuple address, ComputerDetails existingDetails) {
            this.address = address;
            this.existingDetails = existingDetails;
        }

        public void interrupt() {
            if (pollingThread != null) {
                pollingThread.interrupt();
            }
        }
    }

    private void startParallelPollThread(ParallelPollTuple tuple, HashSet<ComputerDetails.AddressTuple> uniqueAddresses) {
        // Don't bother starting a polling thread for an address that doesn't exist
        // or if the address has already been polled with an earlier tuple
        if (tuple.address == null || !uniqueAddresses.add(tuple.address)) {
            tuple.complete = true;
            tuple.returnedDetails = null;
            return;
        }

        tuple.pollingThread = new Thread() {
            @Override
            public void run() {
                ComputerDetails details = tryPollIp(tuple.existingDetails, tuple.address);

                synchronized (tuple) {
                    tuple.complete = true; // Done
                    tuple.returnedDetails = details; // Polling result

                    tuple.notify();
                }
            }
        };
        tuple.pollingThread.setName("Parallel Poll - "+tuple.address+" - "+tuple.existingDetails.name);
        tuple.pollingThread.start();
    }

    private ComputerDetails pollAddressesInOrder(ComputerDetails details,
                                                 ComputerDetails.AddressTuple... candidates)
            throws InterruptedException {
        ParallelPollTuple[] tuples = new ParallelPollTuple[candidates.length];
        HashSet<ComputerDetails.AddressTuple> uniqueAddresses = new HashSet<>();
        for (int i = 0; i < candidates.length; i++) {
            tuples[i] = new ParallelPollTuple(candidates[i], details);
            startParallelPollThread(tuples[i], uniqueAddresses);
        }

        try {
            for (ParallelPollTuple tuple : tuples) {
                synchronized (tuple) {
                    while (!tuple.complete) {
                        tuple.wait();
                    }
                    if (tuple.returnedDetails != null) {
                        tuple.returnedDetails.activeAddress = tuple.address;
                        return tuple.returnedDetails;
                    }
                }
            }
        } finally {
            for (ParallelPollTuple tuple : tuples) {
                tuple.interrupt();
            }
        }
        return null;
    }

    private PollOutcome pollComputerWithStatus(ComputerDetails details) throws InterruptedException {
        LimeLog.info("Starting parallel poll for "+details.name+" ("+details.localAddress +", "+details.remoteAddress +", "+details.manualAddress+", "+details.ipv6Address+")");

        final TailscaleManager ts = TailscaleManager.getInstance(this);
        final TailscaleState.PeerBinding binding = ts.getPeerBinding(details.uuid);
        final HashSet<String> knownTailscaleIps = new HashSet<>();
        if (binding != null && binding.ip != null && !binding.ip.isEmpty()) {
            knownTailscaleIps.add(binding.ip);
        }
        TailscaleState tsSnapshot = ts.getState();
        if (tsSnapshot != null && tsSnapshot.peers != null) {
            for (TailscaleState.Peer peer : tsSnapshot.peers) {
                if (peer != null && peer.ip != null && !peer.ip.isEmpty()) {
                    knownTailscaleIps.add(peer.ip);
                }
            }
        }
        final boolean vpnActive = NetHelper.isActiveNetworkVpn(this);
        final boolean localIsKnownTailscale = details.localAddress != null
                && knownTailscaleIps.contains(details.localAddress.address);
        final boolean localOnLink = details.localAddress != null
                && (!vpnActive || NetHelper.isOnLinkLocalAddress(this, details.localAddress.address));
        final boolean localIsLan = isLanLocalProbeCandidate(
                details.localAddress != null ? details.localAddress.address : null,
                localIsKnownTailscale,
                vpnActive,
                localOnLink);
        final ComputerDetails.AddressTuple lanLocal = localIsLan ? details.localAddress : null;
        final ComputerDetails.AddressTuple wanLocal = (!localIsLan && isOffLinkVpnFallbackCandidate(
                details.localAddress != null ? details.localAddress.address : null,
                localIsKnownTailscale))
                ? details.localAddress : null;

        final boolean manualIsKnownTailscale = details.manualAddress != null
                && knownTailscaleIps.contains(details.manualAddress.address);
        final boolean manualOnLink = details.manualAddress != null
                && (!vpnActive || NetHelper.isOnLinkLocalAddress(this, details.manualAddress.address));
        final boolean manualIsLan = isLanManualProbeCandidate(
                details.manualAddress != null ? details.manualAddress.address : null,
                manualIsKnownTailscale,
                vpnActive,
                manualOnLink);
        final ComputerDetails.AddressTuple lanManual = manualIsLan ? details.manualAddress : null;
        final ComputerDetails.AddressTuple wanManual = (!manualIsLan && isOffLinkVpnFallbackCandidate(
                details.manualAddress != null ? details.manualAddress.address : null,
                manualIsKnownTailscale))
                ? details.manualAddress : null;

        final ComputerDetails[] polledHolder = new ComputerDetails[1];
        TailscaleState.RouteArbitrationInput input = new TailscaleState.RouteArbitrationInput(
                ts.isEnabled(),
                ts.getState(),
                ts.isNeedsRecovery(),
                details.uuid,
                details.name,
                binding,
                TailscaleManager.isLoopbackTargetForUuid(details.uuid));

        TailscaleState.RouteDecision decision = TailscaleState.arbitrateRoute(input, new TailscaleState.RouteProber() {
            @Override
            public boolean probeLan() throws InterruptedException {
                ComputerDetails polled = pollAddressesInOrder(details, lanLocal, lanManual);
                if (polled != null) {
                    polledHolder[0] = polled;
                    return true;
                }
                return false;
            }

            @Override
            public boolean probeLoopback() {
                ComputerDetails.AddressTuple loopbackAddr = new ComputerDetails.AddressTuple(
                        TailscaleState.LOOPBACK_HOST, TailscaleManager.getActiveTargetBasePort());
                ComputerDetails polled = tryPollIp(details, loopbackAddr);
                if (polled == null && details.state == ComputerDetails.State.ONLINE
                        && ts.trySelfHealActiveTargetBlocking()) {
                    polled = tryPollIp(details, loopbackAddr);
                }
                if (polled != null) {
                    polled.activeAddress = loopbackAddr;
                    polled.manualAddress = null;
                    polledHolder[0] = polled;
                    return true;
                }
                return false;
            }

            @Override
            public boolean probeTailscalePeer(TailscaleState.Peer peer) {
                int basePort = TailscaleState.resolvePeerBasePort(peer, binding);
                return ts.probeHostBlocking(peer.ip, basePort, TAILSCALE_PROBE_TIMEOUT_MS);
            }

            @Override
            public boolean probeWan() throws InterruptedException {
                ComputerDetails polled = pollAddressesInOrder(
                        details, wanLocal, wanManual, details.remoteAddress, details.ipv6Address);
                if (polled != null) {
                    polledHolder[0] = polled;
                    return true;
                }
                return false;
            }
        });

        if (decision.status == TailscaleState.PollStatus.ONLINE) {
            if (decision.route == TailscaleState.HostRoute.LAN) {
                ts.setHostRoute(details.uuid, TailscaleState.HostRoute.LAN, "");
                ts.clearActiveTargetUuidIfMatches(details.uuid);
                if (polledHolder[0] != null) {
                    details.update(polledHolder[0]);
                }
                details.state = ComputerDetails.State.ONLINE;
            } else if (decision.route.isTailscale()) {
                ts.setHostRoute(details.uuid, decision.route, decision.relay);
                if (decision.matchedPeer != null && details.uuid != null && !details.uuid.isEmpty()) {
                    ts.bindHostUuid(details.uuid, decision.matchedPeer);
                }
                if (decision.usedLoopback && polledHolder[0] != null) {
                    details.update(polledHolder[0]);
                } else if (!TailscaleManager.isLoopbackTargetForUuid(details.uuid)
                        && details.activeAddress != null
                        && TailscaleState.LOOPBACK_HOST.equals(details.activeAddress.address)) {
                    details.activeAddress = null;
                }
                details.state = ComputerDetails.State.ONLINE;
            } else {
                ts.setHostRoute(details.uuid, TailscaleState.HostRoute.WAN, "");
                ts.clearActiveTargetUuidIfMatches(details.uuid);
                if (polledHolder[0] != null) {
                    details.update(polledHolder[0]);
                }
                details.state = ComputerDetails.State.ONLINE;
            }
            LimeLog.info("Parallel poll for "+details.name+" returned route="+decision.route+" address="+details.activeAddress);
            return PollOutcome.ONLINE;
        }

        ts.clearHostRoute(details.uuid);
        if (decision.status == TailscaleState.PollStatus.CHECKING) {
            LimeLog.info("Parallel poll for "+details.name+" waiting for Tailscale recovery");
            return PollOutcome.CHECKING;
        }

        LimeLog.info("Parallel poll for "+details.name+" returned OFFLINE");
        return PollOutcome.OFFLINE;
    }

    private boolean pollComputer(ComputerDetails details) throws InterruptedException {
        return pollComputerWithStatus(details) == PollOutcome.ONLINE;
    }

    /**
     * Pure Java guard determining whether a host's persisted {@code localAddress} may be
     * probed as a LAN candidate. Excludes loopback, known Tailscale peer IPs, link-local
     * {@code 169.254.0.0/16}, and off-link addresses while a system VPN is active.
     */
    public static boolean isLanLocalProbeCandidate(String address,
                                                   boolean knownTailscaleIp,
                                                   boolean vpnActive,
                                                   boolean onLinkLocal) {
        if (address == null || address.trim().isEmpty()) {
            return false;
        }
        if (knownTailscaleIp
                || TailscaleState.isLoopbackAddress(address)
                || TailscaleState.isLinkLocalIpv4Address(address)) {
            return false;
        }
        return !vpnActive || onLinkLocal;
    }

    /**
     * Pure Java guard determining whether a host's {@code manualAddress} may be probed as a
     * LAN candidate. Excludes loopback, known Tailscale peer IPs, link-local
     * {@code 169.254.0.0/16}, non-LAN addresses, and off-link private IPs while a VPN is active.
     */
    public static boolean isLanManualProbeCandidate(String address,
                                                    boolean knownTailscaleIp,
                                                    boolean vpnActive,
                                                    boolean onLinkLocal) {
        if (!isLanLocalProbeCandidate(address, knownTailscaleIp, vpnActive, onLinkLocal)) {
            return false;
        }
        return TailscaleState.isLanAddress(address);
    }

    /**
     * Returns true when a non-LAN candidate may still be probed in the WAN fallback stage
     * (excluding empty, loopback, known Tailscale peer IPs, and 169.254.0.0/16 link-local).
     */
    public static boolean isOffLinkVpnFallbackCandidate(String address, boolean knownTailscaleIp) {
        if (address == null || address.trim().isEmpty()) {
            return false;
        }
        return !knownTailscaleIp
                && !TailscaleState.isLoopbackAddress(address)
                && !TailscaleState.isLinkLocalIpv4Address(address);
    }

    @Override
    public void onCreate() {
        // Bind to the discovery service
        bindService(new Intent(this, DiscoveryService.class),
                discoveryServiceConnection, Service.BIND_AUTO_CREATE);

        // Lookup or generate this device's UID
        idManager = new IdentityManager(this);
        DeviceNameHelper.initialize(this, idManager.getUniqueId());

        // Initialize the DB
        dbManager = new ComputerDatabaseManager(this);
        dbRefCount.set(1);

        // Grab known machines into our computer list
        if (!getLocalDatabaseReference()) {
            return;
        }

        for (ComputerDetails computer : dbManager.getAllComputers()) {
            // Add tuples for each computer
            addTuple(computer);
        }

        releaseLocalDatabaseReference();

        // Monitor for network changes to invalidate our PC state
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            networkCallback = new ConnectivityManager.NetworkCallback() {
                @Override
                public void onAvailable(Network network) {
                    LimeLog.info("Resetting PC state for new available network");
                    TailscaleManager ts = TailscaleManager.getInstance(ComputerManagerService.this);
                    synchronized (pollingTuples) {
                        for (PollingTuple tuple : pollingTuples) {
                            tuple.computer.state = ComputerDetails.State.UNKNOWN;
                            ts.clearHostRoute(tuple.computer.uuid);
                            if (listener != null) {
                                listener.notifyComputerUpdated(tuple.computer);
                            }
                        }
                    }
                }

                @Override
                public void onLost(Network network) {
                    LimeLog.info("Offlining PCs due to network loss");
                    TailscaleManager ts = TailscaleManager.getInstance(ComputerManagerService.this);
                    synchronized (pollingTuples) {
                        for (PollingTuple tuple : pollingTuples) {
                            tuple.computer.state = ComputerDetails.State.OFFLINE;
                            ts.clearHostRoute(tuple.computer.uuid);
                            if (listener != null) {
                                listener.notifyComputerUpdated(tuple.computer);
                            }
                        }
                    }
                }
            };

            ConnectivityManager connMgr = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
            connMgr.registerDefaultNetworkCallback(networkCallback);
        }
    }

    @Override
    public void onDestroy() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            ConnectivityManager connMgr = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
            connMgr.unregisterNetworkCallback(networkCallback);
        }

        if (discoveryBinder != null) {
            // Unbind from the discovery service
            unbindService(discoveryServiceConnection);
        }

        // FIXME: Should await termination here but we have timeout issues in HttpURLConnection

        // Remove the initial DB reference
        releaseLocalDatabaseReference();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return binder;
    }

    public class ApplistPoller {
        private Thread thread;
        private final ComputerDetails computer;
        private final Object pollEvent = new Object();
        private boolean receivedAppList = false;

        public ApplistPoller(ComputerDetails computer) {
            this.computer = computer;
        }

        public void pollNow() {
            synchronized (pollEvent) {
                pollEvent.notify();
            }
        }

        private boolean waitPollingDelay() {
            try {
                synchronized (pollEvent) {
                    if (receivedAppList) {
                        // If we've already reported an app list successfully,
                        // wait the full polling period
                        pollEvent.wait(APPLIST_POLLING_PERIOD_MS);
                    }
                    else {
                        // If we've failed to get an app list so far, retry much earlier
                        pollEvent.wait(APPLIST_FAILED_POLLING_RETRY_MS);
                    }
                }
            } catch (InterruptedException e) {
                return false;
            }

            return thread != null && !thread.isInterrupted();
        }

        private PollingTuple getPollingTuple(ComputerDetails details) {
            synchronized (pollingTuples) {
                for (PollingTuple tuple : pollingTuples) {
                    if (details.uuid.equals(tuple.computer.uuid)) {
                        return tuple;
                    }
                }
            }

            return null;
        }

        public void start() {
            thread = new Thread() {
                @Override
                public void run() {
                    int emptyAppListResponses = 0;
                    do {
                        // Can't poll if it's not online or paired
                        if (computer.state != ComputerDetails.State.ONLINE ||
                                computer.pairState != PairingManager.PairState.PAIRED) {
                            if (listener != null) {
                                listener.notifyComputerUpdated(computer);
                            }
                            continue;
                        }

                        // Can't poll if there's no UUID yet
                        if (computer.uuid == null) {
                            continue;
                        }

                        PollingTuple tuple = getPollingTuple(computer);

                        try {
                            NvHTTP http = new NvHTTP(ComputerManagerService.this, ServerHelper.getCurrentAddressFromComputer(computer), computer.httpsPort, idManager.getUniqueId(),
                                    computer.serverCert, PlatformBinding.getCryptoProvider(ComputerManagerService.this));

                            String appList;
                            if (tuple != null) {
                                // If we're polling this machine too, grab the network lock
                                // while doing the app list request to prevent other requests
                                // from being issued in the meantime.
                                synchronized (tuple.networkLock) {
                                    appList = http.getAppListRaw();
                                }
                            }
                            else {
                                // No polling is happening now, so we just call it directly
                                appList = http.getAppListRaw();
                            }

                            List<NvApp> list = NvHTTP.getAppListByReader(new StringReader(appList));
                            if (list.isEmpty()) {
                                LimeLog.warning("Empty app list received from "+computer.uuid);

                                // The app list might actually be empty, so if we get an empty response a few times
                                // in a row, we'll go ahead and believe it.
                                emptyAppListResponses++;
                            }
                            if (!appList.isEmpty() &&
                                    (!list.isEmpty() || emptyAppListResponses >= EMPTY_LIST_THRESHOLD)) {
                                // Open the cache file
                                try (final OutputStream cacheOut = CacheHelper.openCacheFileForOutput(
                                        getCacheDir(), "applist", computer.uuid)
                                ) {
                                    CacheHelper.writeStringToOutputStream(cacheOut, appList);
                                } catch (IOException e) {
                                    e.printStackTrace();
                                }

                                // Reset empty count if it wasn't empty this time
                                if (!list.isEmpty()) {
                                    emptyAppListResponses = 0;
                                }

                                // Update the computer
                                computer.rawAppList = appList;
                                receivedAppList = true;

                                // Notify that the app list has been updated
                                // and ensure that the thread is still active
                                if (listener != null && thread != null) {
                                    listener.notifyComputerUpdated(computer);
                                }
                            }
                            else if (appList.isEmpty()) {
                                LimeLog.warning("Null app list received from "+computer.uuid);
                            }
                        } catch (IOException e) {
                            e.printStackTrace();
                        } catch (XmlPullParserException e) {
                            e.printStackTrace();
                        }
                    } while (waitPollingDelay());
                }
            };
            thread.setName("App list polling thread for " + computer.name);
            thread.start();
        }

        public void stop() {
            if (thread != null) {
                thread.interrupt();

                // Don't join here because we might be blocked on network I/O

                thread = null;
            }
        }
    }
}

class PollingTuple {
    public Thread thread;
    public final ComputerDetails computer;
    public final Object networkLock;
    public long lastSuccessfulPollMs;

    public PollingTuple(ComputerDetails computer, Thread thread) {
        this.computer = computer;
        this.thread = thread;
        this.networkLock = new Object();
    }
}

class ReachabilityTuple {
    public final String reachableAddress;
    public final ComputerDetails computer;

    public ReachabilityTuple(ComputerDetails computer, String reachableAddress) {
        this.computer = computer;
        this.reachableAddress = reachableAddress;
    }
}
