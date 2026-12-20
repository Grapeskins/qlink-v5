package com.limelight.tailscale;

import android.app.Activity;
import android.app.AlertDialog;
import android.graphics.Color;
import android.graphics.Typeface;
import android.os.Handler;
import android.os.Looper;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;
import android.widget.Toast;

import com.limelight.R;
import com.limelight.computers.ComputerManagerService;
import com.limelight.easytier.EasyTierDialog;
import com.limelight.easytier.EasyTierManager;
import com.limelight.easytier.EasyTierState;
import com.limelight.network.NetworkRouter;
import com.limelight.nvstream.http.ComputerDetails;
import com.limelight.ui.SideLanternTheme;
import com.limelight.ui.TvFocusHelper;

import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Dialog UI for managing embedded Tailscale Remote Access and connecting
 * to discovered Tailnet peers over the local 127.0.0.1 loopback forwarder.
 */
public final class TailscaleDialog {
    private static final long LIVE_REFRESH_INTERVAL_MS = 3000L;
    private static final int COLOR_DIRECT_BG = Color.parseColor("#2E7D32");
    private static final int COLOR_RELAY_BG = Color.parseColor("#D97706");

    public interface PeerConnectCallback {
        void onPeerConnected(ComputerDetails computer);
    }

    private TailscaleDialog() {}

    public static void show(final Activity activity,
                            final ComputerManagerService.ComputerManagerBinder managerBinder,
                            final PeerConnectCallback onPeerConnected) {
        if (activity == null || activity.isFinishing() || activity.isDestroyed()) {
            return;
        }
        final TailscaleManager manager = TailscaleManager.getInstance(activity);

        final int surface = SideLanternTheme.surface(activity);
        final int primary = SideLanternTheme.textPrimary(activity);
        final int secondary = SideLanternTheme.textSecondary(activity);
        final int blue = SideLanternTheme.accentBlue(activity);

        ScrollView scroll = new ScrollView(activity);
        scroll.setFillViewport(true);
        TvFocusHelper.allowChildFocusOverflow(scroll);

        LinearLayout root = new LinearLayout(activity);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(activity, 20), dp(activity, 12), dp(activity, 20), dp(activity, 8));
        TvFocusHelper.allowChildFocusOverflow(root);
        scroll.addView(root, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        // Enable toggle row
        LinearLayout toggleRow = new LinearLayout(activity);
        toggleRow.setOrientation(LinearLayout.HORIZONTAL);
        toggleRow.setGravity(Gravity.CENTER_VERTICAL);

        LinearLayout toggleTextCol = new LinearLayout(activity);
        toggleTextCol.setOrientation(LinearLayout.VERTICAL);
        TextView enableLabel = new TextView(activity);
        enableLabel.setText(R.string.sl_ts_enable);
        enableLabel.setTextColor(primary);
        enableLabel.setTextSize(16);
        enableLabel.setTypeface(null, Typeface.BOLD);
        toggleTextCol.addView(enableLabel);

        TextView enableHint = new TextView(activity);
        enableHint.setText(R.string.sl_ts_enable_hint);
        enableHint.setTextColor(secondary);
        enableHint.setTextSize(12);
        toggleTextCol.addView(enableHint);
        toggleRow.addView(toggleTextCol, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        final Switch enableSwitch = new Switch(activity);
        enableSwitch.setChecked(manager.isEnabled());
        enableSwitch.setOnCheckedChangeListener((btn, isChecked) -> manager.setEnabled(isChecked));
        TvFocusHelper.applyFocusRing(enableSwitch, 14f);
        TvFocusHelper.setFocusKey(enableSwitch, "ts:enable");
        toggleRow.addView(enableSwitch);
        root.addView(toggleRow);

        // Status box
        LinearLayout statusBox = new LinearLayout(activity);
        statusBox.setOrientation(LinearLayout.VERTICAL);
        statusBox.setBackground(SideLanternTheme.roundedRect(surface, dp(activity, 12)));
        statusBox.setPadding(dp(activity, 14), dp(activity, 12), dp(activity, 14), dp(activity, 12));
        LinearLayout.LayoutParams statusBoxLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        statusBoxLp.topMargin = dp(activity, 14);
        root.addView(statusBox, statusBoxLp);

        LinearLayout statusTop = new LinearLayout(activity);
        statusTop.setOrientation(LinearLayout.HORIZONTAL);
        statusTop.setGravity(Gravity.CENTER_VERTICAL);

        final View statusDot = new View(activity);
        LinearLayout.LayoutParams dotLp = new LinearLayout.LayoutParams(dp(activity, 9), dp(activity, 9));
        dotLp.rightMargin = dp(activity, 8);
        statusTop.addView(statusDot, dotLp);

        final TextView statusText = new TextView(activity);
        statusText.setTextColor(primary);
        statusText.setTextSize(15);
        statusText.setTypeface(null, Typeface.BOLD);
        statusTop.addView(statusText, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        final TextView statusModeBadge = new TextView(activity);
        statusModeBadge.setTextColor(Color.WHITE);
        statusModeBadge.setTextSize(11);
        statusModeBadge.setTypeface(null, Typeface.BOLD);
        statusModeBadge.setSingleLine(true);
        statusModeBadge.setPadding(dp(activity, 8), dp(activity, 3), dp(activity, 8), dp(activity, 3));
        statusModeBadge.setVisibility(View.GONE);
        statusTop.addView(statusModeBadge);

        statusBox.addView(statusTop);

        final TextView ipText = new TextView(activity);
        ipText.setTextColor(secondary);
        ipText.setTextSize(13);
        ipText.setVisibility(View.GONE);
        statusBox.addView(ipText);

        final TextView errorText = new TextView(activity);
        errorText.setTextColor(Color.parseColor("#EF5350"));
        errorText.setTextSize(13);
        errorText.setVisibility(View.GONE);
        statusBox.addView(errorText);

        // Action buttons row
        final LinearLayout actionRow = new LinearLayout(activity);
        actionRow.setOrientation(LinearLayout.HORIZONTAL);
        actionRow.setGravity(Gravity.END);
        TvFocusHelper.allowChildFocusOverflow(actionRow);
        LinearLayout.LayoutParams actionLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        actionLp.topMargin = dp(activity, 10);
        root.addView(actionRow, actionLp);

        final Button signInBtn = makeActionButton(activity, R.string.sl_ts_sign_in, blue);
        final Button refreshBtn = makeActionButton(activity, R.string.sl_ts_refresh_peers, blue);
        final Button signOutBtn = makeActionButton(activity, R.string.sl_ts_sign_out, SideLanternTheme.dangerRed(activity));
        TvFocusHelper.setFocusKey(signInBtn, "ts:signin");
        TvFocusHelper.setFocusKey(refreshBtn, "ts:refresh");
        TvFocusHelper.setFocusKey(signOutBtn, "ts:signout");
        actionRow.addView(signInBtn);
        actionRow.addView(refreshBtn);
        actionRow.addView(signOutBtn);

        // Peers section
        final TextView peersHeader = new TextView(activity);
        peersHeader.setText(R.string.sl_ts_peers_header);
        peersHeader.setTextColor(secondary);
        peersHeader.setTextSize(13);
        peersHeader.setTypeface(null, Typeface.BOLD);
        LinearLayout.LayoutParams peersHeaderLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        peersHeaderLp.topMargin = dp(activity, 14);
        peersHeaderLp.bottomMargin = dp(activity, 6);
        root.addView(peersHeader, peersHeaderLp);

        final LinearLayout peersContainer = new LinearLayout(activity);
        peersContainer.setOrientation(LinearLayout.VERTICAL);
        TvFocusHelper.allowChildFocusOverflow(peersContainer);
        root.addView(peersContainer, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        // Secondary quiet entry: BYO Node Direct (EasyTier)
        View divider = new View(activity);
        divider.setBackgroundColor(Color.argb(36, 128, 128, 128));
        LinearLayout.LayoutParams divLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(activity, 1));
        divLp.topMargin = dp(activity, 14);
        divLp.bottomMargin = dp(activity, 10);
        root.addView(divider, divLp);

        final EasyTierManager etManager = EasyTierManager.getInstance(activity);
        LinearLayout etRow = new LinearLayout(activity);
        etRow.setOrientation(LinearLayout.HORIZONTAL);
        etRow.setGravity(Gravity.CENTER_VERTICAL);
        etRow.setBackground(SideLanternTheme.roundedRect(surface, dp(activity, 10)));
        etRow.setPadding(dp(activity, 12), dp(activity, 10), dp(activity, 12), dp(activity, 10));
        TvFocusHelper.applyFocusRing(etRow, 10f);
        TvFocusHelper.setFocusKey(etRow, "ts:easytier");

        final View etDot = new View(activity);
        LinearLayout.LayoutParams etDotLp = new LinearLayout.LayoutParams(dp(activity, 8), dp(activity, 8));
        etDotLp.rightMargin = dp(activity, 10);
        etRow.addView(etDot, etDotLp);

        LinearLayout etTextCol = new LinearLayout(activity);
        etTextCol.setOrientation(LinearLayout.VERTICAL);

        TextView etTitle = new TextView(activity);
        etTitle.setText(R.string.sl_et_entry_title);
        etTitle.setTextColor(primary);
        etTitle.setTextSize(14);
        etTitle.setTypeface(null, Typeface.BOLD);
        etTextCol.addView(etTitle);

        final TextView etStatus = new TextView(activity);
        etStatus.setTextColor(secondary);
        etStatus.setTextSize(12);
        etTextCol.addView(etStatus);
        etRow.addView(etTextCol, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        TextView etArrow = new TextView(activity);
        etArrow.setText("›");
        etArrow.setTextColor(secondary);
        etArrow.setTextSize(20);
        etRow.addView(etArrow);
        root.addView(etRow, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        final AlertDialog dialog = new AlertDialog.Builder(activity)
                .setTitle(R.string.sl_ts_dialog_title)
                .setView(scroll)
                .setNegativeButton(R.string.sl_ft_close, null)
                .create();

        etRow.setOnClickListener(v -> EasyTierDialog.show(activity, managerBinder, computer -> {
            if (dialog.isShowing()) {
                dialog.dismiss();
            }
            if (onPeerConnected != null) {
                onPeerConnected.onPeerConnected(computer);
            }
        }));

        final EasyTierManager.Listener etListener = etState -> {
            if (activity.isFinishing() || activity.isDestroyed() || !dialog.isShowing()) {
                return;
            }
            int color = EasyTierDialog.resolveStatusDotColor(etManager, etState);
            etDot.setBackground(SideLanternTheme.roundedRect(color, dp(activity, 4)));
            etStatus.setText(EasyTierDialog.formatCompactStatus(activity, etManager, etState));
        };

        final AtomicBoolean connecting = new AtomicBoolean(false);

        final TailscaleManager.Listener stateListener = state -> {
            if (activity.isFinishing() || activity.isDestroyed() || !dialog.isShowing()) {
                return;
            }
            int dotColor;
            int statusRes;
            switch (state.phase) {
                case TailscaleState.PHASE_RUNNING:
                    dotColor = SideLanternTheme.STATUS_GREEN;
                    statusRes = R.string.sl_ts_status_running;
                    break;
                case TailscaleState.PHASE_STARTING:
                    dotColor = SideLanternTheme.STATUS_ORANGE;
                    statusRes = R.string.sl_ts_status_starting;
                    break;
                case TailscaleState.PHASE_RECOVERING:
                    dotColor = SideLanternTheme.STATUS_ORANGE;
                    statusRes = R.string.sl_ts_status_recovering;
                    break;
                case TailscaleState.PHASE_NEEDS_LOGIN:
                    dotColor = SideLanternTheme.STATUS_ORANGE;
                    statusRes = R.string.sl_ts_status_needs_login;
                    break;
                case TailscaleState.PHASE_NEEDS_MACHINE_AUTH:
                    dotColor = SideLanternTheme.STATUS_ORANGE;
                    statusRes = R.string.sl_ts_status_needs_machine_auth;
                    break;
                case TailscaleState.PHASE_ERROR:
                    dotColor = Color.parseColor("#EF5350");
                    statusRes = R.string.sl_ts_status_error;
                    break;
                default:
                    dotColor = SideLanternTheme.STATUS_GRAY;
                    statusRes = R.string.sl_ts_status_stopped;
                    break;
            }
            statusDot.setBackground(SideLanternTheme.roundedRect(dotColor, dp(activity, 5)));
            statusText.setText(statusRes);

            if (!state.ip.isEmpty()) {
                String info = state.hostname.isEmpty() ? state.ip : (state.hostname + " · " + state.ip);
                ipText.setText(info);
                ipText.setVisibility(View.VISIBLE);
            } else {
                ipText.setVisibility(View.GONE);
            }

            if (state.isRunning()) {
                applyModeBadge(activity, statusModeBadge, state.connectionMode, state.relay);
            } else {
                statusModeBadge.setVisibility(View.GONE);
            }

            if (!state.error.isEmpty()) {
                errorText.setText(state.error);
                errorText.setVisibility(View.VISIBLE);
            } else {
                errorText.setVisibility(View.GONE);
            }

            boolean showSignIn = state.needsLogin() || !state.authUrl.isEmpty();
            signInBtn.setVisibility(showSignIn ? View.VISIBLE : View.GONE);
            signInBtn.setOnClickListener(v -> {
                if (!state.authUrl.isEmpty()) {
                    manager.openAuthUrl(activity, state.authUrl);
                } else {
                    manager.login();
                }
            });

            refreshBtn.setVisibility(state.isRunning() ? View.VISIBLE : View.GONE);
            refreshBtn.setOnClickListener(v -> manager.refreshPeers());

            signOutBtn.setVisibility(state.isRunning() ? View.VISIBLE : View.GONE);
            signOutBtn.setOnClickListener(v -> manager.logout());

            String prevPeerFocusKey = TvFocusHelper.captureFocusKey(peersContainer);
            peersHeader.setVisibility(state.isRunning() ? View.VISIBLE : View.GONE);
            peersContainer.setVisibility(state.isRunning() ? View.VISIBLE : View.GONE);
            peersContainer.removeAllViews();

            if (state.isRunning()) {
                if (state.peers.isEmpty()) {
                    TextView empty = new TextView(activity);
                    empty.setText(R.string.sl_ts_peers_empty);
                    empty.setTextColor(secondary);
                    empty.setTextSize(13);
                    empty.setPadding(dp(activity, 4), dp(activity, 8), dp(activity, 4), dp(activity, 8));
                    peersContainer.addView(empty);
                } else {
                    for (final TailscaleState.Peer peer : state.peers) {
                        peersContainer.addView(createPeerRow(
                                activity, peer, surface, primary, secondary, blue,
                                () -> connectToPeer(activity, manager, managerBinder, dialog, connecting, peer, onPeerConnected)));
                    }
                }
            }
            if (prevPeerFocusKey != null) {
                if (!TvFocusHelper.restoreFocusKey(peersContainer, prevPeerFocusKey)) {
                    View fallback = TvFocusHelper.findFirstFocusableView(peersContainer);
                    if (fallback != null) {
                        fallback.requestFocus();
                    } else if (refreshBtn.getVisibility() == View.VISIBLE) {
                        refreshBtn.requestFocus();
                    } else {
                        enableSwitch.requestFocus();
                    }
                }
            }
        };

        final Handler refreshHandler = new Handler(Looper.getMainLooper());
        final Runnable refreshRunnable = new Runnable() {
            @Override
            public void run() {
                if (activity.isFinishing() || activity.isDestroyed() || !dialog.isShowing()) {
                    return;
                }
                if (manager.isEnabled() && manager.getState().isRunning()) {
                    manager.refreshPeers();
                }
                refreshHandler.postDelayed(this, LIVE_REFRESH_INTERVAL_MS);
            }
        };

        dialog.setOnShowListener(d -> {
            manager.addListener(stateListener);
            etManager.addListener(etListener);
            stateListener.onTailscaleStateChanged(manager.getState());
            etListener.onEasyTierStateChanged(etManager.getState());
            if (manager.isEnabled() && manager.getState().isRunning()) {
                manager.refreshPeers();
            }
            refreshHandler.postDelayed(refreshRunnable, LIVE_REFRESH_INTERVAL_MS);
        });
        dialog.setOnDismissListener(d -> {
            refreshHandler.removeCallbacks(refreshRunnable);
            manager.removeListener(stateListener);
            etManager.removeListener(etListener);
        });
        dialog.show();
    }

    private static View createPeerRow(Activity activity,
                                      TailscaleState.Peer peer,
                                      int surface,
                                      int primary,
                                      int secondary,
                                      int blue,
                                      Runnable onClick) {
        LinearLayout row = new LinearLayout(activity);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setBackground(SideLanternTheme.roundedRect(surface, dp(activity, 10)));
        row.setPadding(dp(activity, 12), dp(activity, 10), dp(activity, 12), dp(activity, 10));
        LinearLayout.LayoutParams rowLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        rowLp.bottomMargin = dp(activity, 8);
        row.setLayoutParams(rowLp);

        View dot = new View(activity);
        dot.setBackground(SideLanternTheme.roundedRect(
                peer.online ? SideLanternTheme.STATUS_GREEN : SideLanternTheme.STATUS_GRAY, dp(activity, 4)));
        LinearLayout.LayoutParams dotLp = new LinearLayout.LayoutParams(dp(activity, 8), dp(activity, 8));
        dotLp.rightMargin = dp(activity, 10);
        row.addView(dot, dotLp);

        LinearLayout textCol = new LinearLayout(activity);
        textCol.setOrientation(LinearLayout.VERTICAL);

        LinearLayout nameLine = new LinearLayout(activity);
        nameLine.setOrientation(LinearLayout.HORIZONTAL);
        nameLine.setGravity(Gravity.CENTER_VERTICAL);

        TextView nameTv = new TextView(activity);
        nameTv.setText(peer.displayName());
        nameTv.setTextColor(peer.online ? primary : secondary);
        nameTv.setTextSize(15);
        nameTv.setTypeface(null, Typeface.BOLD);
        nameTv.setSingleLine(true);
        nameTv.setEllipsize(TextUtils.TruncateAt.END);
        nameLine.addView(nameTv, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        if (peer.isSideLantern) {
            TextView badge = new TextView(activity);
            badge.setText(R.string.sl_ts_peer_sidelantern_badge);
            badge.setTextColor(Color.WHITE);
            badge.setTextSize(10);
            badge.setTypeface(null, Typeface.BOLD);
            badge.setSingleLine(true);
            badge.setBackground(SideLanternTheme.roundedRect(blue, dp(activity, 6)));
            badge.setPadding(dp(activity, 6), dp(activity, 2), dp(activity, 6), dp(activity, 2));
            LinearLayout.LayoutParams badgeLp = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            badgeLp.leftMargin = dp(activity, 6);
            nameLine.addView(badge, badgeLp);
        }
        textCol.addView(nameLine, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        LinearLayout subLine = new LinearLayout(activity);
        subLine.setOrientation(LinearLayout.HORIZONTAL);
        subLine.setGravity(Gravity.CENTER_VERTICAL);

        TextView subTv = new TextView(activity);
        String sub = peer.online
                ? peer.ip
                : (peer.ip.isEmpty()
                        ? activity.getString(R.string.sl_ts_peer_offline)
                        : peer.ip + " · " + activity.getString(R.string.sl_ts_peer_offline));
        subTv.setText(sub);
        subTv.setTextColor(secondary);
        subTv.setTextSize(12);
        subTv.setSingleLine(true);
        subTv.setEllipsize(TextUtils.TruncateAt.END);
        subLine.addView(subTv, new LinearLayout.LayoutParams(
                0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        if (peer.online && (peer.isDirect() || peer.isRelay())) {
            TextView peerModeBadge = new TextView(activity);
            peerModeBadge.setTextColor(Color.WHITE);
            peerModeBadge.setTextSize(10);
            peerModeBadge.setTypeface(null, Typeface.BOLD);
            peerModeBadge.setSingleLine(true);
            peerModeBadge.setPadding(dp(activity, 6), dp(activity, 1), dp(activity, 6), dp(activity, 1));
            applyModeBadge(activity, peerModeBadge, peer.connectionMode, peer.relay);
            LinearLayout.LayoutParams modeLp = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            modeLp.leftMargin = dp(activity, 8);
            subLine.addView(peerModeBadge, modeLp);
        }

        LinearLayout.LayoutParams subLineLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        subLineLp.topMargin = dp(activity, 2);
        textCol.addView(subLine, subLineLp);

        row.addView(textCol, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        if (peer.online && !peer.ip.isEmpty()) {
            TextView arrow = new TextView(activity);
            arrow.setText("›");
            arrow.setTextColor(blue);
            arrow.setTextSize(20);
            LinearLayout.LayoutParams arrowLp = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            arrowLp.leftMargin = dp(activity, 8);
            row.addView(arrow, arrowLp);
            row.setOnClickListener(v -> onClick.run());
            TvFocusHelper.applyFocusRing(row, 10f);
            TvFocusHelper.setFocusKey(row, "peer:" + peer.ip);
        } else {
            row.setAlpha(0.6f);
        }
        return row;
    }

    private static void connectToPeer(Activity activity,
                                      TailscaleManager manager,
                                      ComputerManagerService.ComputerManagerBinder managerBinder,
                                      AlertDialog dialog,
                                      AtomicBoolean connecting,
                                      TailscaleState.Peer peer,
                                      PeerConnectCallback onPeerConnected) {
        if (!peer.online || peer.ip.isEmpty() || managerBinder == null) {
            return;
        }
        if (!connecting.compareAndSet(false, true)) {
            return;
        }
        Toast.makeText(activity,
                activity.getString(R.string.sl_ts_peer_connecting, peer.displayName()),
                Toast.LENGTH_SHORT).show();

        new Thread(() -> {
            ComputerDetails connected = null;
            try {
                if (manager.isNeedsRecovery() || !manager.getState().isRunning()) {
                    manager.recoverIfNeededBlocking();
                }
                int basePort = peer.basePort > 0 ? peer.basePort : TailscaleState.DEFAULT_BASE_PORT;
                NetworkRouter router = NetworkRouter.getInstance(activity);
                if (!router.selectTarget("", TailscaleProvider.PROVIDER_ID, peer.ip, basePort)) {
                    manager.setTargetBlocking(peer.ip, basePort);
                }
                connected = managerBinder.connectViaLoopbackProxy(basePort);
                if (connected != null && connected.uuid != null) {
                    manager.bindHostUuid(connected.uuid, peer);
                    manager.setActiveTargetUuid(connected.uuid, peer.ip);
                    TailscaleState.RouteInfo routeInfo = TailscaleState.routeInfoForPeer(peer, manager.getState());
                    manager.setHostRoute(connected.uuid, routeInfo.route, routeInfo.relay);
                    router.setHostRoute(connected.uuid, TailscaleState.toMeshRoute(routeInfo.route),
                            TailscaleProvider.PROVIDER_ID, routeInfo.relay);
                }
            } catch (Exception ignored) {
                connected = null;
            }

            final ComputerDetails result = connected;
            activity.runOnUiThread(() -> {
                connecting.set(false);
                if (activity.isFinishing() || activity.isDestroyed()) {
                    return;
                }
                if (result != null) {
                    if (dialog.isShowing()) {
                        dialog.dismiss();
                    }
                    if (onPeerConnected != null) {
                        onPeerConnected.onPeerConnected(result);
                    }
                } else {
                    Toast.makeText(activity,
                            activity.getString(R.string.sl_ts_peer_connect_failed, peer.displayName()),
                            Toast.LENGTH_LONG).show();
                }
            });
        }, "TailscalePeerConnect").start();
    }

    private static Button makeActionButton(Activity activity, int textRes, int textColor) {
        Button btn = new Button(activity);
        btn.setAllCaps(false);
        btn.setText(textRes);
        btn.setTextColor(textColor);
        btn.setTextSize(13);
        btn.setBackground(SideLanternTheme.pillButtonBg(activity));
        btn.setPadding(dp(activity, 12), dp(activity, 6), dp(activity, 12), dp(activity, 6));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.leftMargin = dp(activity, 8);
        btn.setLayoutParams(lp);
        TvFocusHelper.applyFocusRing(btn, 999f);
        return btn;
    }

    private static void applyModeBadge(Activity activity, TextView badge, String connectionMode, String relay) {
        if (TailscaleState.MODE_DIRECT.equals(connectionMode)) {
            badge.setText(R.string.sl_ts_mode_direct);
            badge.setBackground(SideLanternTheme.roundedRect(COLOR_DIRECT_BG, dp(activity, 6)));
            badge.setVisibility(View.VISIBLE);
        } else if (TailscaleState.MODE_RELAY.equals(connectionMode)) {
            if (relay != null && !relay.isEmpty()) {
                badge.setText(activity.getString(R.string.sl_ts_mode_relay_region, relay));
            } else {
                badge.setText(R.string.sl_ts_mode_relay);
            }
            badge.setBackground(SideLanternTheme.roundedRect(COLOR_RELAY_BG, dp(activity, 6)));
            badge.setVisibility(View.VISIBLE);
        } else {
            badge.setVisibility(View.GONE);
        }
    }

    private static int dp(Activity activity, int dp) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP, dp, activity.getResources().getDisplayMetrics()));
    }
}
