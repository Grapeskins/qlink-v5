package com.limelight;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.content.SharedPreferences;
import android.text.InputType;
import android.widget.ArrayAdapter;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.Spinner;
import android.widget.TextView;
import android.widget.Toast;

import com.limelight.nvstream.http.ComputerDetails;

import org.json.JSONObject;

import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.URLEncoder;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.TimeUnit;

import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;

/**
 * QLink v5.0 Android Remote Wake (WoL + Bemfa ESP8266 Hardware Power Card):
 * - Supports 1-tap offline wake on device cards
 * - Bemfa va/online check + postJsonMsg boot command
 * - Local LAN WoL magic packet fallback
 * - 5s cooldown anti-double-tap protection
 */
public final class QLinkPowerWake {
    private static final String PREFS_NAME = "qlink_power_wake_prefs";
    private static final String BEMFA_BASE = "https://apis.bemfa.com/va";
    private static final long COOLDOWN_MS = 5000L;
    private static final MediaType JSON_MEDIA = MediaType.parse("application/json; charset=utf-8");

    private static final Map<String, Long> cooldownMap = new ConcurrentHashMap<>();
    private static final OkHttpClient httpClient = new OkHttpClient.Builder()
            .connectTimeout(8, TimeUnit.SECONDS)
            .readTimeout(10, TimeUnit.SECONDS)
            .build();

    private QLinkPowerWake() {}

    public static void showConfigDialog(final Activity activity, final ComputerDetails computer) {
        if (activity == null || computer == null) return;
        final String hostKey = computer.uuid != null && !computer.uuid.isEmpty() ? computer.uuid : computer.name;
        final SharedPreferences sp = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);

        LinearLayout layout = new LinearLayout(activity);
        layout.setOrientation(LinearLayout.VERTICAL);
        int pad = (int) (18 * activity.getResources().getDisplayMetrics().density);
        layout.setPadding(pad, pad / 2, pad, pad / 2);

        TextView hint = new TextView(activity);
        hint.setText("配置巴法云 ESP8266 开机卡或局域网 WoL MAC，电脑关机时可一键远程唤醒。");
        layout.addView(hint);

        final EditText uidInput = new EditText(activity);
        uidInput.setHint("巴法云 32 位私钥 (UID)");
        uidInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        uidInput.setText(sp.getString("bemfa_uid_" + hostKey, ""));
        layout.addView(uidInput);

        final EditText topicInput = new EditText(activity);
        topicInput.setHint("巴法云主题名称 (例如 pc006)");
        topicInput.setText(sp.getString("bemfa_topic_" + hostKey, ""));
        layout.addView(topicInput);

        final Spinner protoSpinner = new Spinner(activity);
        ArrayAdapter<String> protoAdapter = new ArrayAdapter<>(
                activity,
                android.R.layout.simple_spinner_dropdown_item,
                new String[]{"MQTT 协议 (type=1，推荐)", "TCP 协议 (type=3)"}
        );
        protoSpinner.setAdapter(protoAdapter);
        int savedType = sp.getInt("bemfa_type_" + hostKey, 1);
        protoSpinner.setSelection(savedType == 3 ? 1 : 0);
        layout.addView(protoSpinner);

        final EditText macInput = new EditText(activity);
        macInput.setHint("网卡 MAC 地址 (WoL 备用，例如 AA:BB:CC:DD:EE:FF)");
        String defaultMac = sp.getString("wol_mac_" + hostKey, computer.macAddress != null ? computer.macAddress : "");
        macInput.setText(defaultMac);
        layout.addView(macInput);

        new AlertDialog.Builder(activity)
                .setTitle("远程开机配置 · " + computer.name)
                .setView(layout)
                .setPositiveButton("保存", (d, w) -> {
                    int selectedType = protoSpinner.getSelectedItemPosition() == 1 ? 3 : 1;
                    sp.edit()
                            .putString("bemfa_uid_" + hostKey, uidInput.getText().toString().trim())
                            .putString("bemfa_topic_" + hostKey, topicInput.getText().toString().trim())
                            .putInt("bemfa_type_" + hostKey, selectedType)
                            .putString("wol_mac_" + hostKey, macInput.getText().toString().trim())
                            .apply();
                    Toast.makeText(activity, "远程开机配置已保存", Toast.LENGTH_SHORT).show();
                })
                .setNegativeButton("取消", null)
                .show();
    }

    public static void triggerWake(final Activity activity, final ComputerDetails computer, final Runnable onRefreshRequested) {
        if (activity == null || computer == null) return;
        final String hostKey = computer.uuid != null && !computer.uuid.isEmpty() ? computer.uuid : computer.name;

        long now = System.currentTimeMillis();
        Long last = cooldownMap.get(hostKey);
        if (last != null && now - last < COOLDOWN_MS) {
            long sec = Math.max(1L, (COOLDOWN_MS - (now - last) + 999L) / 1000L);
            Toast.makeText(activity, "操作过于频繁，请等待 " + sec + " 秒后再试", Toast.LENGTH_SHORT).show();
            return;
        }
        cooldownMap.put(hostKey, now);

        final SharedPreferences sp = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        final String bemfaUid = sp.getString("bemfa_uid_" + hostKey, "").trim();
        final String bemfaTopic = sp.getString("bemfa_topic_" + hostKey, "").trim();
        final int bemfaType = sp.getInt("bemfa_type_" + hostKey, 1);
        final String wolMac = sp.getString("wol_mac_" + hostKey,
                computer.macAddress != null ? computer.macAddress : "").trim();

        if (bemfaUid.isEmpty() && wolMac.isEmpty()) {
            Toast.makeText(activity, "尚未配置巴法云开机卡或网卡 MAC，请先完成配置", Toast.LENGTH_SHORT).show();
            showConfigDialog(activity, computer);
            return;
        }

        Toast.makeText(activity, "正在向 " + computer.name + " 发送远程开机指令…", Toast.LENGTH_SHORT).show();
        new Thread(() -> {
            String resultMsg = null;
            boolean ok = false;

            if (!bemfaUid.isEmpty() && !bemfaTopic.isEmpty()) {
                String bemfaErr = sendBemfaBoot(bemfaUid, bemfaTopic, bemfaType);
                if (bemfaErr == null) {
                    ok = true;
                    resultMsg = "巴法云开机指令已签收，正在等待 " + computer.name + " 启动上线…";
                } else {
                    resultMsg = bemfaErr;
                }
            }

            if (!ok && !wolMac.isEmpty()) {
                if (sendWolPacket(wolMac)) {
                    ok = true;
                    resultMsg = "已发送局域网 WoL 唤醒魔术包，正在等待电脑启动…";
                } else if (resultMsg == null) {
                    resultMsg = "发送 WoL 魔术包失败，请检查 MAC 地址格式与网络";
                }
            }

            final String finalMsg = resultMsg != null ? resultMsg : "远程开机指令发送失败";
            final boolean finalOk = ok;
            if (!activity.isFinishing() && !activity.isDestroyed()) {
                activity.runOnUiThread(() -> {
                    Toast.makeText(activity, finalMsg, Toast.LENGTH_LONG).show();
                    if (finalOk && onRefreshRequested != null) {
                        onRefreshRequested.run();
                    }
                });
            }
        }, "QLink-PowerWake").start();
    }

    private static boolean checkBemfaOnline(String uid, String topic, int protocolType) throws Exception {
        String onlineUrl = BEMFA_BASE + "/online?uid=" + URLEncoder.encode(uid, "UTF-8")
                + "&topic=" + URLEncoder.encode(topic, "UTF-8") + "&type=" + protocolType;
        Request onlineReq = new Request.Builder().url(onlineUrl).get().build();
        try (Response resp = httpClient.newCall(onlineReq).execute()) {
            if (resp.isSuccessful() && resp.body() != null) {
                JSONObject obj = new JSONObject(resp.body().string());
                return obj.optInt("code", -1) == 0 && obj.optBoolean("data", false);
            }
        }
        return false;
    }

    private static String sendBemfaBoot(String uid, String topic, int preferredType) {
        if (!uid.matches("^[a-fA-F0-9]{32}$")) {
            return "巴法云私钥格式无效（应为 32 位字符），请重新配置";
        }
        try {
            int activeType = (preferredType == 3) ? 3 : 1;
            int fallbackType = (activeType == 1) ? 3 : 1;
            if (!checkBemfaOnline(uid, topic, activeType)) {
                if (checkBemfaOnline(uid, topic, fallbackType)) {
                    activeType = fallbackType;
                } else {
                    return "硬件开机卡当前离线，请检查 2.4G Wi-Fi 与主板 ErP 待机供电";
                }
            }

            JSONObject bodyJson = new JSONObject();
            bodyJson.put("uid", uid);
            bodyJson.put("topic", topic);
            bodyJson.put("type", activeType);
            bodyJson.put("msg", "on");
            Request postReq = new Request.Builder()
                    .url(BEMFA_BASE + "/postJsonMsg")
                    .post(RequestBody.create(bodyJson.toString(), JSON_MEDIA))
                    .build();
            try (Response resp = httpClient.newCall(postReq).execute()) {
                if (resp.isSuccessful() && resp.body() != null) {
                    JSONObject obj = new JSONObject(resp.body().string());
                    if (obj.optInt("code", -1) == 0) {
                        return null;
                    }
                    return "巴法云返回错误码 " + obj.optInt("code", -1);
                }
            }
            return "连接巴法云服务失败，请检查网络";
        } catch (Exception e) {
            return "巴法云开机请求失败：" + e.getMessage();
        }
    }

    private static boolean sendWolPacket(String rawMac) {
        String clean = rawMac.toUpperCase(Locale.US).replaceAll("[^0-9A-F]", "");
        if (clean.length() != 12) return false;
        byte[] macBytes = new byte[6];
        for (int i = 0; i < 6; i++) {
            macBytes[i] = (byte) Integer.parseInt(clean.substring(i * 2, i * 2 + 2), 16);
        }
        byte[] packet = new byte[6 + 16 * 6];
        for (int i = 0; i < 6; i++) packet[i] = (byte) 0xFF;
        for (int i = 6; i < packet.length; i += 6) {
            System.arraycopy(macBytes, 0, packet, i, 6);
        }
        try (DatagramSocket socket = new DatagramSocket()) {
            socket.setBroadcast(true);
            InetAddress addr = InetAddress.getByName("255.255.255.255");
            DatagramPacket dp = new DatagramPacket(packet, packet.length, addr, 9);
            for (int i = 0; i < 3; i++) {
                socket.send(dp);
            }
            return true;
        } catch (Exception e) {
            return false;
        }
    }
}
