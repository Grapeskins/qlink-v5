package com.limelight.easytier;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.graphics.Color;
import android.graphics.Typeface;
import android.os.Handler;
import android.os.Looper;
import android.text.InputType;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;
import android.widget.Toast;

import com.limelight.R;
import com.limelight.computers.ComputerManagerService;
import com.limelight.network.MeshRoute;
import com.limelight.network.NetworkRouter;
import com.limelight.nvstream.http.ComputerDetails;
import com.limelight.tailscale.TailscaleDialog;
import com.limelight.tailscale.TailscaleManager;
import com.limelight.ui.SideLanternTheme;
import com.limelight.ui.TvFocusHelper;

import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Secondary BYO Node Remote Access dialog for embedded pure-userspace EasyTier.
 * Features one-tap {@code sl-et://v1/...} invite token onboarding, zero false-green
 * signaling status, BYO node URL editor (tcp/udp, IPv4/domain/IPv6), and discovered host list.
 */
public final class EasyTierDialog {
    private static final long LIVE_REFRESH_INTERVAL_MS = 3000L;
    private static final int COLOR_DIRECT_BG = Color.parseColor("#2E7D32");
    private static final int COLOR_RELAY_BG = Color.parseColor("#D97706");
    private static final int COLOR_ERROR_RED = Color.parseColor("#EF5350");

    private EasyTierDialog() {}

    public static void show(final Activity activity,
                            final ComputerManagerService.ComputerManagerBinder managerBinder,
                            final TailscaleDialog.PeerConnectCallback onPeerConnected) {
        if (activity == null || activity.isFinishing() || activity.isDestroyed()) {
            return;
        }
        final EasyTierManager manager = EasyTierManager.getInstance(activity);

        final int surface = SideLanternTheme.surface(activity);
        final int primary = SideLanternTheme.textPrimary(activity);
        final int secondary = SideLanternTheme.textSecondary(activity);
        final int blue = SideLanternTheme.accentBlue(activity);

        ScrollView scroll = new ScrollView(activity);
        scroll.setFillViewport(true);
        TvFocusHelper.allowChildFocusOverflow(scroll);

        LinearLayout root = new LinearLayout(activity);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(activity, 20), dp(activity, 12), dp(activity, 20), dp(activity, 12));
        TvFocusHelper.allowChildFocusOverflow(root);
        scroll.addView(root, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        // 1. Enable toggle row
        LinearLayout toggleRow = new LinearLayout(activity);
        toggleRow.setOrientation(LinearLayout.HORIZONTAL);
        toggleRow.setGravity(Gravity.CENTER_VERTICAL);

        LinearLayout toggleTextCol = new LinearLayout(activity);
        toggleTextCol.setOrientation(LinearLayout.VERTICAL);
        TextView enableLabel = new TextView(activity);
        enableLabel.setText(R.string.sl_et_enable);
        enableLabel.setTextColor(primary);
        enableLabel.setTextSize(16);
        enableLabel.setTypeface(null, Typeface.BOLD);
        toggleTextCol.addView(enableLabel);

        TextView enableHint = new TextView(activity);
        enableHint.setText(R.string.sl_et_enable_hint);
        enableHint.setTextColor(secondary);
        enableHint.setTextSize(12);
        toggleTextCol.addView(enableHint);
        toggleRow.addView(toggleTextCol, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        final Switch enableSwitch = new Switch(activity);
        enableSwitch.setChecked(manager.isEnabled());
        TvFocusHelper.applyFocusRing(enableSwitch, 14f);
        TvFocusHelper.setFocusKey(enableSwitch, "et:enable");
        toggleRow.addView(enableSwitch);
        root.addView(toggleRow);

        // 2. Real status card (never false green)
        LinearLayout statusBox = new LinearLayout(activity);
        statusBox.setOrientation(LinearLayout.VERTICAL);
        statusBox.setBackground(SideLanternTheme.roundedRect(surface, dp(activity, 12)));
        statusBox.setPadding(dp(activity, 14), dp(activity, 12), dp(activity, 14), dp(activity, 12));
        LinearLayout.LayoutParams statusBoxLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        statusBoxLp.topMargin = dp(activity, 12);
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

        final TextView ipAndPeersText = new TextView(activity);
        ipAndPeersText.setTextColor(secondary);
        ipAndPeersText.setTextSize(13);
        ipAndPeersText.setVisibility(View.GONE);
        LinearLayout.LayoutParams ipLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        ipLp.topMargin = dp(activity, 4);
        statusBox.addView(ipAndPeersText, ipLp);

        final TextView networkNameText = new TextView(activity);
        networkNameText.setTextColor(secondary);
        networkNameText.setTextSize(12);
        LinearLayout.LayoutParams netLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        netLp.topMargin = dp(activity, 2);
        statusBox.addView(networkNameText, netLp);

        final TextView errorText = new TextView(activity);
        errorText.setTextColor(COLOR_ERROR_RED);
        errorText.setTextSize(12);
        errorText.setVisibility(View.GONE);
        LinearLayout.LayoutParams errLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        errLp.topMargin = dp(activity, 6);
        statusBox.addView(errorText, errLp);

        // 3. Hero Action: Paste Invite Token (sl-et://v1/...)
        Button pasteInviteBtn = new Button(activity);
        pasteInviteBtn.setAllCaps(false);
        pasteInviteBtn.setText(R.string.sl_et_paste_invite);
        pasteInviteBtn.setTextColor(Color.WHITE);
        pasteInviteBtn.setTextSize(14);
        pasteInviteBtn.setTypeface(null, Typeface.BOLD);
        pasteInviteBtn.setBackground(SideLanternTheme.roundedRect(blue, dp(activity, 10)));
        pasteInviteBtn.setPadding(dp(activity, 16), dp(activity, 11), dp(activity, 16), dp(activity, 11));
        TvFocusHelper.applyFocusRing(pasteInviteBtn, 10f, true);
        TvFocusHelper.setFocusKey(pasteInviteBtn, "et:paste");
        LinearLayout.LayoutParams heroLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        heroLp.topMargin = dp(activity, 12);
        root.addView(pasteInviteBtn, heroLp);

        // 4. Configured BYO Nodes section + Secondary action buttons
        TextView nodesHeader = new TextView(activity);
        nodesHeader.setText(R.string.sl_et_nodes_header);
        nodesHeader.setTextColor(secondary);
        nodesHeader.setTextSize(13);
        nodesHeader.setTypeface(null, Typeface.BOLD);
        LinearLayout.LayoutParams nodesHeaderLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        nodesHeaderLp.topMargin = dp(activity, 14);
        nodesHeaderLp.bottomMargin = dp(activity, 6);
        root.addView(nodesHeader, nodesHeaderLp);

        final TextView nodesSummary = new TextView(activity);
        nodesSummary.setTextColor(primary);
        nodesSummary.setTextSize(12);
        nodesSummary.setBackground(SideLanternTheme.roundedRect(surface, dp(activity, 10)));
        nodesSummary.setPadding(dp(activity, 12), dp(activity, 10), dp(activity, 12), dp(activity, 10));
        root.addView(nodesSummary, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        LinearLayout actionRow1 = new LinearLayout(activity);
        actionRow1.setOrientation(LinearLayout.HORIZONTAL);
        actionRow1.setGravity(Gravity.START);
        TvFocusHelper.allowChildFocusOverflow(actionRow1);
        LinearLayout.LayoutParams actionRowLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        actionRowLp.topMargin = dp(activity, 8);
        root.addView(actionRow1, actionRowLp);

        Button editNodesBtn = makeActionButton(activity, R.string.sl_et_edit_nodes, blue);
        final Button copyInviteBtn = makeActionButton(activity, R.string.sl_et_copy_invite, blue);
        TvFocusHelper.setFocusKey(editNodesBtn, "et:edit_nodes");
        TvFocusHelper.setFocusKey(copyInviteBtn, "et:copy_invite");
        actionRow1.addView(editNodesBtn);
        actionRow1.addView(copyInviteBtn);

        LinearLayout actionRow2 = new LinearLayout(activity);
        actionRow2.setOrientation(LinearLayout.HORIZONTAL);
        actionRow2.setGravity(Gravity.START);
        TvFocusHelper.allowChildFocusOverflow(actionRow2);
        LinearLayout.LayoutParams actionRow2Lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        actionRow2Lp.topMargin = dp(activity, 6);
        root.addView(actionRow2, actionRow2Lp);

        final Button refreshBtn = makeActionButton(activity, R.string.sl_ts_refresh_peers, blue);
        Button regenBtn = makeActionButton(activity, R.string.sl_et_regenerate_credentials, SideLanternTheme.dangerRed(activity));
        TvFocusHelper.setFocusKey(refreshBtn, "et:refresh");
        TvFocusHelper.setFocusKey(regenBtn, "et:regen");
        actionRow2.addView(refreshBtn);
        actionRow2.addView(regenBtn);

        // 5. Discovered SideLantern hosts section
        final TextView peersHeader = new TextView(activity);
        peersHeader.setText(R.string.sl_et_peers_header);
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

        final AlertDialog dialog = new AlertDialog.Builder(activity)
                .setTitle(R.string.sl_et_dialog_title)
                .setView(scroll)
                .setNegativeButton(R.string.sl_ft_close, null)
                .create();

        final AtomicBoolean connecting = new AtomicBoolean(false);
        final AtomicBoolean suppressSwitchEvent = new AtomicBoolean(false);

        final Runnable refreshStaticConfigViews = () -> {
            suppressSwitchEvent.set(true);
            enableSwitch.setChecked(manager.isEnabled());
            suppressSwitchEvent.set(false);

            networkNameText.setText(activity.getString(R.string.sl_et_network_info, manager.getNetworkName()));
            List<String> nodes = manager.getCustomPeers();
            if (nodes.isEmpty()) {
                nodesSummary.setText(R.string.sl_et_nodes_empty);
                nodesSummary.setTextColor(secondary);
                copyInviteBtn.setEnabled(false);
                copyInviteBtn.setFocusable(false);
                copyInviteBtn.setAlpha(0.5f);
            } else {
                nodesSummary.setText(TextUtils.join("\n", nodes));
                nodesSummary.setTextColor(primary);
                copyInviteBtn.setEnabled(true);
                copyInviteBtn.setFocusable(true);
                copyInviteBtn.setAlpha(1.0f);
            }
        };

        enableSwitch.setOnCheckedChangeListener((btn, isChecked) -> {
            if (suppressSwitchEvent.get()) {
                return;
            }
            if (isChecked) {
                if (!manager.setEnabled(true)) {
                    suppressSwitchEvent.set(true);
                    enableSwitch.setChecked(false);
                    suppressSwitchEvent.set(false);
                    Toast.makeText(activity, R.string.sl_et_need_node_first, Toast.LENGTH_LONG).show();
                }
            } else {
                manager.setEnabled(false);
            }
            refreshStaticConfigViews.run();
        });

        pasteInviteBtn.setOnClickListener(v -> handlePasteInviteToken(activity, manager, refreshStaticConfigViews));

        editNodesBtn.setOnClickListener(v -> showEditNodesDialog(activity, manager, refreshStaticConfigViews));

        copyInviteBtn.setOnClickListener(v -> {
            try {
                String token = manager.exportInviteToken();
                ClipboardManager cm = (ClipboardManager) activity.getSystemService(Context.CLIPBOARD_SERVICE);
                if (cm != null) {
                    cm.setPrimaryClip(ClipData.newPlainText("SideLantern EasyTier Invite", token));
                }
                Toast.makeText(activity, R.string.sl_et_invite_copied, Toast.LENGTH_SHORT).show();
            } catch (IllegalArgumentException e) {
                Toast.makeText(activity, R.string.sl_et_need_node_first, Toast.LENGTH_LONG).show();
            }
        });

        refreshBtn.setOnClickListener(v -> manager.refreshPeers());

        regenBtn.setOnClickListener(v -> new AlertDialog.Builder(activity)
                .setTitle(R.string.sl_et_regenerate_confirm_title)
                .setMessage(R.string.sl_et_regenerate_confirm_msg)
                .setPositiveButton(R.string.sl_et_regenerate_credentials, (d, which) -> {
                    manager.regenerateCredentials();
                    refreshStaticConfigViews.run();
                    Toast.makeText(activity, R.string.sl_et_credentials_regenerated, Toast.LENGTH_SHORT).show();
                })
                .setNegativeButton(R.string.sl_cancel, null)
                .show());

        final EasyTierManager.Listener stateListener = state -> {
            if (activity.isFinishing() || activity.isDestroyed() || !dialog.isShowing()) {
                return;
            }
            refreshStaticConfigViews.run();

            int dotColor;
            int statusRes;
            if (!manager.isEnabled()) {
                dotColor = SideLanternTheme.STATUS_GRAY;
                statusRes = R.string.sl_et_status_disabled;
            } else if (state.isConnected()) {
                dotColor = SideLanternTheme.STATUS_GREEN;
                statusRes = R.string.sl_et_status_connected;
            } else if (state.phase == EasyTierState.Phase.RECONNECTING) {
                dotColor = SideLanternTheme.STATUS_ORANGE;
                statusRes = R.string.sl_et_status_reconnecting;
            } else if (state.isStartingOrReconnecting()) {
                dotColor = SideLanternTheme.STATUS_ORANGE;
                statusRes = R.string.sl_et_status_starting;
            } else if (state.phase == EasyTierState.Phase.ERROR) {
                dotColor = COLOR_ERROR_RED;
                statusRes = R.string.sl_et_status_error;
            } else {
                dotColor = SideLanternTheme.STATUS_GRAY;
                statusRes = R.string.sl_et_status_stopped;
            }
            statusDot.setBackground(SideLanternTheme.roundedRect(dotColor, dp(activity, 5)));
            statusText.setText(statusRes);

            if (state.isConnected()) {
                int onlineCount = 0;
                for (EasyTierState.Peer p : state.peers) {
                    if (p != null && p.online) {
                        onlineCount++;
                    }
                }
                StringBuilder info = new StringBuilder();
                if (!state.hostname.isEmpty()) {
                    info.append(state.hostname).append(" · ");
                }
                info.append(state.ip);
                info.append(" · ").append(activity.getString(R.string.sl_et_online_peers_count, onlineCount));
                ipAndPeersText.setText(info.toString());
                ipAndPeersText.setVisibility(View.VISIBLE);
                applyModeBadge(activity, statusModeBadge, state.connectionMode, state.directIpFamily, 0);
            } else {
                ipAndPeersText.setVisibility(View.GONE);
                statusModeBadge.setVisibility(View.GONE);
            }

            if (!state.error.isEmpty()) {
                errorText.setText(state.error);
                errorText.setVisibility(View.VISIBLE);
            } else {
                errorText.setVisibility(View.GONE);
            }

            String prevPeerFocusKey = TvFocusHelper.captureFocusKey(peersContainer);
            refreshBtn.setVisibility(state.isConnected() ? View.VISIBLE : View.GONE);
            peersHeader.setVisibility(state.isConnected() ? View.VISIBLE : View.GONE);
            peersContainer.setVisibility(state.isConnected() ? View.VISIBLE : View.GONE);
            peersContainer.removeAllViews();

            if (state.isConnected()) {
                if (state.peers.isEmpty()) {
                    TextView empty = new TextView(activity);
                    empty.setText(R.string.sl_et_peers_empty);
                    empty.setTextColor(secondary);
                    empty.setTextSize(13);
                    empty.setPadding(dp(activity, 4), dp(activity, 8), dp(activity, 4), dp(activity, 8));
                    peersContainer.addView(empty);
                } else {
                    for (final EasyTierState.Peer peer : state.peers) {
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
                        pasteInviteBtn.requestFocus();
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
                if (manager.isEnabled() && manager.getState().isConnected()) {
                    manager.refreshPeers();
                }
                refreshHandler.postDelayed(this, LIVE_REFRESH_INTERVAL_MS);
            }
        };

        dialog.setOnShowListener(d -> {
            manager.addListener(stateListener);
            stateListener.onEasyTierStateChanged(manager.getState());
            if (manager.isEnabled() && manager.getState().isConnected()) {
                manager.refreshPeers();
            }
            refreshHandler.postDelayed(refreshRunnable, LIVE_REFRESH_INTERVAL_MS);
        });
        dialog.setOnDismissListener(d -> {
            refreshHandler.removeCallbacks(refreshRunnable);
            manager.removeListener(stateListener);
        });
        dialog.show();
    }

    /**
     * Formats a concise, zero-false-green live summary string for the secondary EasyTier entry
     * inside {@link TailscaleDialog}.
     */
    public static String formatCompactStatus(Context context, EasyTierManager manager, EasyTierState state) {
        if (manager == null || !manager.isEnabled()) {
            return context.getString(R.string.sl_et_status_disabled);
        }
        if (state != null && state.isConnected()) {
            if (EasyTierState.MODE_DIRECT.equals(state.connectionMode)) {
                return context.getString(R.string.sl_et_status_direct_ip, state.ip);
            }
            if (EasyTierState.MODE_RELAY.equals(state.connectionMode)) {
                return context.getString(R.string.sl_et_status_relay_ip, state.ip);
            }
            return context.getString(R.string.sl_et_status_connected_ip, state.ip);
        }
        if (state != null && state.phase == EasyTierState.Phase.RECONNECTING) {
            return context.getString(R.string.sl_et_status_reconnecting);
        }
        if (state != null && state.isStartingOrReconnecting()) {
            return context.getString(R.string.sl_et_status_starting);
        }
        if (state != null && state.phase == EasyTierState.Phase.ERROR) {
            return context.getString(R.string.sl_et_status_error);
        }
        return context.getString(R.string.sl_et_status_stopped);
    }

    public static int resolveStatusDotColor(EasyTierManager manager, EasyTierState state) {
        if (manager == null || !manager.isEnabled() || state == null) {
            return SideLanternTheme.STATUS_GRAY;
        }
        if (state.isConnected()) {
            return SideLanternTheme.STATUS_GREEN;
        }
        if (state.isStartingOrReconnecting()) {
            return SideLanternTheme.STATUS_ORANGE;
        }
        if (state.phase == EasyTierState.Phase.ERROR) {
            return COLOR_ERROR_RED;
        }
        return SideLanternTheme.STATUS_GRAY;
    }

    private static void handlePasteInviteToken(Activity activity,
                                               EasyTierManager manager,
                                               Runnable onUpdated) {
        String clipboardText = readClipboardText(activity);
        if (clipboardText != null && clipboardText.trim().startsWith(EasyTierInviteCodec.PREFIX)) {
            try {
                manager.importInviteToken(clipboardText.trim());
                onUpdated.run();
                Toast.makeText(activity, R.string.sl_et_import_success, Toast.LENGTH_SHORT).show();
                return;
            } catch (IllegalArgumentException ignored) {
                // Fall through to editable prompt pre-filled with clipboard text so user can fix it.
            }
        }

        final EditText input = new EditText(activity);
        input.setHint(EasyTierInviteCodec.PREFIX + "...");
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE);
        input.setMinLines(2);
        input.setMaxLines(4);
        if (clipboardText != null && !clipboardText.trim().isEmpty()) {
            input.setText(clipboardText.trim());
            input.setSelection(input.getText().length());
        }

        LinearLayout container = new LinearLayout(activity);
        container.setOrientation(LinearLayout.VERTICAL);
        container.setPadding(dp(activity, 20), dp(activity, 12), dp(activity, 20), dp(activity, 4));
        container.addView(input, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        new AlertDialog.Builder(activity)
                .setTitle(R.string.sl_et_paste_invite_title)
                .setMessage(R.string.sl_et_paste_invite_hint)
                .setView(container)
                .setPositiveButton(R.string.sl_et_import, (d, which) -> {
                    String raw = input.getText() != null ? input.getText().toString().trim() : "";
                    try {
                        manager.importInviteToken(raw);
                        onUpdated.run();
                        Toast.makeText(activity, R.string.sl_et_import_success, Toast.LENGTH_SHORT).show();
                    } catch (IllegalArgumentException e) {
                        Toast.makeText(activity,
                                activity.getString(R.string.sl_et_import_failed, e.getMessage()),
                                Toast.LENGTH_LONG).show();
                    }
                })
                .setNegativeButton(R.string.sl_cancel, null)
                .show();
    }

    private static void showEditNodesDialog(Activity activity,
                                            EasyTierManager manager,
                                            Runnable onUpdated) {
        final EditText input = new EditText(activity);
        input.setHint("tcp://node.example.com:11010\nudp://[240e:...]:11010");
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE);
        input.setMinLines(3);
        input.setMaxLines(6);
        input.setGravity(Gravity.TOP | Gravity.START);
        List<String> existing = manager.getCustomPeers();
        if (!existing.isEmpty()) {
            input.setText(TextUtils.join("\n", existing));
            input.setSelection(input.getText().length());
        }

        LinearLayout container = new LinearLayout(activity);
        container.setOrientation(LinearLayout.VERTICAL);
        container.setPadding(dp(activity, 20), dp(activity, 12), dp(activity, 20), dp(activity, 4));
        container.addView(input, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        new AlertDialog.Builder(activity)
                .setTitle(R.string.sl_et_edit_nodes_title)
                .setMessage(R.string.sl_et_edit_nodes_hint)
                .setView(container)
                .setPositiveButton(R.string.sl_shortcut_editor_save, (d, which) -> {
                    String raw = input.getText() != null ? input.getText().toString() : "";
                    try {
                        List<String> parsed = EasyTierInviteCodec.parsePeersText(raw);
                        manager.setCustomPeers(parsed);
                        onUpdated.run();
                        Toast.makeText(activity, R.string.sl_et_nodes_saved, Toast.LENGTH_SHORT).show();
                    } catch (IllegalArgumentException e) {
                        Toast.makeText(activity,
                                activity.getString(R.string.sl_et_nodes_invalid, e.getMessage()),
                                Toast.LENGTH_LONG).show();
                    }
                })
                .setNegativeButton(R.string.sl_cancel, null)
                .show();
    }

    private static View createPeerRow(Activity activity,
                                      EasyTierState.Peer peer,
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
            applyModeBadge(activity, peerModeBadge, peer.connectionMode, peer.directIpFamily, peer.rttMs);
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
                                      EasyTierManager manager,
                                      ComputerManagerService.ComputerManagerBinder managerBinder,
                                      AlertDialog dialog,
                                      AtomicBoolean connecting,
                                      EasyTierState.Peer peer,
                                      TailscaleDialog.PeerConnectCallback onPeerConnected) {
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
                if (!manager.getState().isConnected()) {
                    manager.recoverIfNeededBlocking();
                }
                int basePort = peer.resolveBasePort(EasyTierState.DEFAULT_BASE_PORT);
                NetworkRouter router = NetworkRouter.getInstance(activity);
                boolean mounted = router.selectTarget(
                        peer.uniqueId, EasyTierProvider.PROVIDER_ID, peer.ip, basePort);
                if (mounted) {
                    connected = managerBinder.connectViaLoopbackProxy(basePort);
                    if (connected != null && connected.uuid != null) {
                        manager.bindHostUuid(connected.uuid, peer);
                        manager.setActiveTargetUuid(connected.uuid, peer.ip);
                        TailscaleManager.getInstance(activity).clearHostRoute(connected.uuid);
                        MeshRoute route = peer.isRelay() ? MeshRoute.MESH_RELAY : MeshRoute.MESH_DIRECT;
                        router.setHostRoute(connected.uuid, route, EasyTierProvider.PROVIDER_ID, peer.relay);
                    }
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
                            activity.getString(R.string.sl_et_peer_connect_failed, peer.displayName()),
                            Toast.LENGTH_LONG).show();
                }
            });
        }, "EasyTierPeerConnect").start();
    }

    private static String readClipboardText(Activity activity) {
        try {
            ClipboardManager cm = (ClipboardManager) activity.getSystemService(Context.CLIPBOARD_SERVICE);
            if (cm == null || !cm.hasPrimaryClip()) {
                return null;
            }
            ClipData clip = cm.getPrimaryClip();
            if (clip == null || clip.getItemCount() <= 0) {
                return null;
            }
            CharSequence seq = clip.getItemAt(0).coerceToText(activity);
            return seq != null ? seq.toString() : null;
        } catch (Exception e) {
            return null;
        }
    }

    private static Button makeActionButton(Activity activity, int textRes, int textColor) {
        Button btn = new Button(activity);
        btn.setAllCaps(false);
        btn.setText(textRes);
        btn.setTextColor(textColor);
        btn.setTextSize(12);
        btn.setBackground(SideLanternTheme.pillButtonBg(activity));
        btn.setPadding(dp(activity, 11), dp(activity, 5), dp(activity, 11), dp(activity, 5));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.rightMargin = dp(activity, 8);
        btn.setLayoutParams(lp);
        TvFocusHelper.applyFocusRing(btn, 999f);
        return btn;
    }

    private static void applyModeBadge(Activity activity,
                                       TextView badge,
                                       String connectionMode,
                                       String directIpFamily,
                                       int rttMs) {
        if (EasyTierState.MODE_DIRECT.equals(connectionMode)) {
            boolean isIpv6 = "ipv6".equals(directIpFamily);
            if (rttMs > 0) {
                badge.setText(activity.getString(
                        isIpv6 ? R.string.sl_et_mode_direct_ipv6_rtt : R.string.sl_et_mode_direct_rtt, rttMs));
            } else {
                badge.setText(isIpv6 ? R.string.sl_et_mode_direct_ipv6 : R.string.sl_et_mode_direct);
            }
            badge.setBackground(SideLanternTheme.roundedRect(COLOR_DIRECT_BG, dp(activity, 6)));
            badge.setVisibility(View.VISIBLE);
        } else if (EasyTierState.MODE_RELAY.equals(connectionMode)) {
            if (rttMs > 0) {
                badge.setText(activity.getString(R.string.sl_et_mode_relay_rtt, rttMs));
            } else {
                badge.setText(R.string.sl_et_mode_relay);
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
