package com.limelight;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.Signature;
import android.content.pm.SigningInfo;
import android.net.Uri;
import android.os.Build;
import android.provider.Settings;
import android.widget.ProgressBar;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

import com.limelight.files.SideLanternFileProvider;

import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.concurrent.TimeUnit;

import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;

/**
 * QLink v5.0 Android in-app 1-tap updater:
 * - Reads version-android.json from GitHub Releases with China mirror fallback
 * - 12h throttled silent check on launch + manual check in App Settings
 * - Real-time progress dialog + size + SHA-256 + signing certificate verification
 * - Android 8+ unknown-source install permission flow with auto-resume
 */
public final class QLinkApkUpdater {
    private static final String PREFS_NAME = "qlink_updater_prefs";
    private static final String KEY_LAST_CHECK_MS = "apk_last_check_ms";
    private static final long CHECK_THROTTLE_MS = 12L * 60L * 60L * 1000L;

    private static final String VERSION_JSON_URL =
            "https://github.com/Grapeskins/qlink-v5/releases/latest/download/version-android.json";

    private static final String[] MIRROR_PREFIXES = new String[]{
            "https://ghfast.top/",
            "https://gh-proxy.com/",
            ""
    };

    private static volatile QLinkApkUpdater instance;

    public static QLinkApkUpdater getInstance(Context context) {
        if (instance == null) {
            synchronized (QLinkApkUpdater.class) {
                if (instance == null) {
                    instance = new QLinkApkUpdater(context.getApplicationContext());
                }
            }
        }
        return instance;
    }

    public interface ProgressListener {
        void onProgress(int pct, String message);
    }

    private final Context appContext;
    private final File updateDir;
    private final OkHttpClient httpClient;
    private volatile JSONObject latestManifest = null;
    private volatile File pendingInstallFile = null;

    private QLinkApkUpdater(Context context) {
        this.appContext = context.getApplicationContext();
        this.updateDir = new File(new File(appContext.getFilesDir(), "SideLanternTransfers"), "apk_updates");
        this.httpClient = new OkHttpClient.Builder()
                .connectTimeout(12, TimeUnit.SECONDS)
                .readTimeout(45, TimeUnit.SECONDS)
                .followRedirects(true)
                .followSslRedirects(true)
                .build();
    }

    public void cleanupOldApks() {
        try {
            if (!updateDir.exists()) return;
            File[] files = updateDir.listFiles();
            if (files == null) return;
            for (File f : files) {
                if (f.isFile() && (f.getName().endsWith(".apk") || f.getName().endsWith(".part"))) {
                    //noinspection ResultOfMethodCallIgnored
                    f.delete();
                }
            }
        } catch (Exception ignored) {
        }
    }

    @SuppressWarnings("deprecation")
    public long getCurrentVersionCode() {
        try {
            PackageInfo pi = appContext.getPackageManager().getPackageInfo(appContext.getPackageName(), 0);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                return pi.getLongVersionCode();
            }
            return pi.versionCode;
        } catch (Exception e) {
            return 0L;
        }
    }

    public String getCurrentVersionName() {
        try {
            PackageInfo pi = appContext.getPackageManager().getPackageInfo(appContext.getPackageName(), 0);
            return pi.versionName != null ? pi.versionName : "5.0.0";
        } catch (Exception e) {
            return "5.0.0";
        }
    }

    public void checkAsyncWithDialog(final Activity activity, final boolean manual) {
        if (activity == null || activity.isFinishing()) return;
        if (manual) {
            Toast.makeText(activity, "正在检查 QLink 新版本…", Toast.LENGTH_SHORT).show();
        }
        new Thread(() -> {
            final JSONObject result = checkForUpdate(manual);
            if (activity.isFinishing() || activity.isDestroyed()) return;
            activity.runOnUiThread(() -> {
                if (activity.isFinishing() || activity.isDestroyed()) return;
                if (!result.optBoolean("ok", false)) {
                    if (manual) {
                        Toast.makeText(activity, result.optString("error", "检查更新失败"), Toast.LENGTH_LONG).show();
                    }
                    return;
                }
                if (!result.optBoolean("hasUpdate", false)) {
                    if (manual) {
                        Toast.makeText(activity, "当前已是最新版本 (v" + getCurrentVersionName() + ")", Toast.LENGTH_SHORT).show();
                    }
                    return;
                }
                String versionName = result.optString("versionName", "新版本");
                String notes = result.optString("releaseNotes", "发现新版本，建议立即更新以获得最佳体验。");
                new AlertDialog.Builder(activity)
                        .setTitle("发现新版本 QLink v" + versionName)
                        .setMessage(notes)
                        .setPositiveButton("立即更新", (d, w) -> startDownloadWithProgressDialog(activity))
                        .setNegativeButton("稍后再说", null)
                        .show();
            });
        }, "QLink-UpdateCheck").start();
    }

    private void startDownloadWithProgressDialog(final Activity activity) {
        LinearLayout box = new LinearLayout(activity);
        box.setOrientation(LinearLayout.VERTICAL);
        int pad = (int) (20 * activity.getResources().getDisplayMetrics().density);
        box.setPadding(pad, pad, pad, pad);

        final TextView statusTv = new TextView(activity);
        statusTv.setText("正在连接下载服务器…");
        box.addView(statusTv);

        final ProgressBar bar = new ProgressBar(activity, null, android.R.attr.progressBarStyleHorizontal);
        bar.setMax(100);
        bar.setProgress(0);
        LinearLayout.LayoutParams barLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        barLp.topMargin = pad / 2;
        box.addView(bar, barLp);

        final AlertDialog progressDialog = new AlertDialog.Builder(activity)
                .setTitle("正在更新 QLink")
                .setView(box)
                .setCancelable(false)
                .create();
        progressDialog.show();

        new Thread(() -> {
            final JSONObject res = downloadAndPrepareInstall(activity, (pct, msg) -> {
                if (!activity.isFinishing() && !activity.isDestroyed()) {
                    activity.runOnUiThread(() -> {
                        bar.setProgress(pct);
                        statusTv.setText(msg);
                    });
                }
            });
            if (!activity.isFinishing() && !activity.isDestroyed()) {
                activity.runOnUiThread(() -> {
                    try {
                        progressDialog.dismiss();
                    } catch (Exception ignored) {
                    }
                    if (!res.optBoolean("ok", false)) {
                        Toast.makeText(activity, res.optString("error", "更新失败"), Toast.LENGTH_LONG).show();
                    } else if (res.optBoolean("needPermission", false)) {
                        Toast.makeText(activity, res.optString("message", "请授予安装权限后返回继续"), Toast.LENGTH_LONG).show();
                    }
                });
            }
        }, "QLink-UpdateDownload").start();
    }

    public JSONObject checkForUpdate(boolean manual) {
        JSONObject out = new JSONObject();
        try {
            SharedPreferences sp = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
            long now = System.currentTimeMillis();
            if (!manual) {
                long last = sp.getLong(KEY_LAST_CHECK_MS, 0L);
                if (now - last < CHECK_THROTTLE_MS) {
                    out.put("ok", true);
                    out.put("throttled", true);
                    out.put("hasUpdate", false);
                    out.put("currentVersion", getCurrentVersionName());
                    return out;
                }
            }

            JSONObject manifest = fetchVersionManifestWithFallback();
            if (manifest == null) {
                out.put("ok", false);
                out.put("hasUpdate", false);
                out.put("error", "暂时无法连接更新服务器，请检查网络后重试");
                return out;
            }

            sp.edit().putLong(KEY_LAST_CHECK_MS, now).apply();
            latestManifest = manifest;

            long remoteCode = manifest.optLong("versionCode", 0L);
            String remoteName = manifest.optString("versionName", manifest.optString("version", ""));
            long localCode = getCurrentVersionCode();
            boolean hasUpdate = remoteCode > localCode && !manifest.optString("downloadUrl", "").isEmpty();

            out.put("ok", true);
            out.put("hasUpdate", hasUpdate);
            out.put("currentVersion", getCurrentVersionName());
            out.put("currentVersionCode", localCode);
            out.put("versionName", remoteName);
            out.put("versionCode", remoteCode);
            out.put("size", manifest.optLong("size", 0L));
            out.put("sha256", manifest.optString("sha256", ""));
            out.put("downloadUrl", manifest.optString("downloadUrl", ""));
            out.put("releaseNotes", manifest.optString("releaseNotes", ""));
        } catch (Exception e) {
            try {
                out.put("ok", false);
                out.put("hasUpdate", false);
                out.put("error", e.getMessage());
            } catch (Exception ignored) {
            }
        }
        return out;
    }

    public JSONObject downloadAndPrepareInstall(Activity activity, ProgressListener listener) {
        JSONObject out = new JSONObject();
        try {
            JSONObject manifest = latestManifest;
            if (manifest == null) {
                JSONObject checked = checkForUpdate(true);
                if (!checked.optBoolean("hasUpdate", false)) {
                    out.put("ok", false);
                    out.put("error", checked.optString("error", "当前已是最新版本"));
                    return out;
                }
                manifest = latestManifest;
            }

            String downloadUrl = manifest.optString("downloadUrl", "").trim();
            long expectedSize = manifest.optLong("size", 0L);
            String expectedSha256 = manifest.optString("sha256", "").trim().toLowerCase(Locale.US);
            String versionName = manifest.optString("versionName", manifest.optString("version", "latest"));

            if (downloadUrl.isEmpty()) {
                out.put("ok", false);
                out.put("error", "更新清单缺少安装包下载地址");
                return out;
            }

            if (!updateDir.exists()) {
                //noinspection ResultOfMethodCallIgnored
                updateDir.mkdirs();
            }
            File targetApk = new File(updateDir, "QLink-v" + versionName.replaceAll("[^0-9A-Za-z._-]", "_") + ".apk");
            File tmpApk = new File(updateDir, targetApk.getName() + ".part");
            if (tmpApk.exists()) {
                //noinspection ResultOfMethodCallIgnored
                tmpApk.delete();
            }

            boolean downloaded = downloadFileWithMirrors(downloadUrl, tmpApk, expectedSize, listener);
            if (!downloaded) {
                if (tmpApk.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    tmpApk.delete();
                }
                out.put("ok", false);
                out.put("error", "下载安装包失败（所有镜像源均不可达），请稍后重试");
                return out;
            }

            if (listener != null) listener.onProgress(100, "正在校验安装包完整性与签名…");

            if (expectedSize > 0 && tmpApk.length() != expectedSize) {
                //noinspection ResultOfMethodCallIgnored
                tmpApk.delete();
                out.put("ok", false);
                out.put("error", "安装包大小校验不一致，已取消安装");
                return out;
            }

            if (!expectedSha256.isEmpty()) {
                String actualSha = sha256File(tmpApk);
                if (!expectedSha256.equalsIgnoreCase(actualSha)) {
                    //noinspection ResultOfMethodCallIgnored
                    tmpApk.delete();
                    out.put("ok", false);
                    out.put("error", "安装包 SHA-256 校验失败，文件可能已损坏");
                    return out;
                }
            }

            if (!verifySigningCertMatch(tmpApk)) {
                //noinspection ResultOfMethodCallIgnored
                tmpApk.delete();
                out.put("ok", false);
                out.put("error", "安装包签名与当前应用不一致，无法覆盖安装（已拦截）");
                return out;
            }

            if (targetApk.exists()) {
                //noinspection ResultOfMethodCallIgnored
                targetApk.delete();
            }
            if (!tmpApk.renameTo(targetApk)) {
                out.put("ok", false);
                out.put("error", "准备安装包文件失败");
                return out;
            }

            pendingInstallFile = targetApk;
            boolean launched = triggerInstallOrRequestPermission(activity, targetApk);
            out.put("ok", true);
            out.put("needPermission", !launched);
            out.put("message", launched
                    ? "校验通过，正在拉起系统安装界面…"
                    : "请在系统设置中允许 QLink 安装应用，返回后将自动继续安装");
        } catch (Exception e) {
            try {
                out.put("ok", false);
                out.put("error", e.getMessage());
            } catch (Exception ignored) {
            }
        }
        return out;
    }

    public void resumePendingInstallIfPermitted(Activity activity) {
        File apk = pendingInstallFile;
        if (apk == null || !apk.isFile()) return;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (!appContext.getPackageManager().canRequestPackageInstalls()) {
                return;
            }
        }
        pendingInstallFile = null;
        launchSystemInstaller(activity, apk);
    }

    private boolean triggerInstallOrRequestPermission(Activity activity, File apkFile) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (!appContext.getPackageManager().canRequestPackageInstalls()) {
                Intent permIntent = new Intent(
                        Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:" + appContext.getPackageName())
                );
                permIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                activity.runOnUiThread(() -> {
                    try {
                        activity.startActivity(permIntent);
                    } catch (Exception ignored) {
                    }
                });
                return false;
            }
        }
        pendingInstallFile = null;
        launchSystemInstaller(activity, apkFile);
        return true;
    }

    private void launchSystemInstaller(Activity activity, File apkFile) {
        activity.runOnUiThread(() -> {
            try {
                Uri contentUri = SideLanternFileProvider.getUriForFile(appContext, apkFile);
                if (contentUri == null) {
                    Toast.makeText(activity, "无法生成安装包访问地址", Toast.LENGTH_LONG).show();
                    return;
                }
                Intent intent = new Intent(Intent.ACTION_VIEW);
                intent.setDataAndType(contentUri, "application/vnd.android.package-archive");
                intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
                activity.startActivity(intent);
            } catch (Exception e) {
                try {
                    Toast.makeText(activity, "无法拉起系统安装界面：" + e.getMessage(), Toast.LENGTH_LONG).show();
                } catch (Exception ignored) {
                }
            }
        });
    }

    private JSONObject fetchVersionManifestWithFallback() {
        for (String prefix : MIRROR_PREFIXES) {
            String url = prefix.isEmpty() ? VERSION_JSON_URL : (prefix + VERSION_JSON_URL);
            Request req = new Request.Builder()
                    .url(url)
                    .header("User-Agent", "QLink-Android/" + getCurrentVersionName())
                    .get()
                    .build();
            try (Response resp = httpClient.newCall(req).execute()) {
                if (resp.isSuccessful() && resp.body() != null) {
                    String body = resp.body().string();
                    JSONObject obj = new JSONObject(body);
                    if (obj.has("versionCode") && obj.has("downloadUrl")) {
                        return obj;
                    }
                }
            } catch (Exception ignored) {
            }
        }
        return null;
    }

    private boolean downloadFileWithMirrors(String rawUrl, File dst, long expectedSize, ProgressListener listener) {
        List<String> urls = new ArrayList<>();
        if (rawUrl.startsWith("https://github.com/")) {
            for (String prefix : MIRROR_PREFIXES) {
                urls.add(prefix.isEmpty() ? rawUrl : (prefix + rawUrl));
            }
        } else {
            urls.add(rawUrl);
        }

        for (int i = 0; i < urls.size(); i++) {
            String url = urls.get(i);
            String sourceLabel = i < urls.size() - 1 ? "国内镜像" : "官方源";
            if (listener != null) listener.onProgress(0, "正在通过" + sourceLabel + "连接下载…");
            Request req = new Request.Builder()
                    .url(url)
                    .header("User-Agent", "QLink-Android/" + getCurrentVersionName())
                    .get()
                    .build();
            try (Response resp = httpClient.newCall(req).execute()) {
                if (!resp.isSuccessful() || resp.body() == null) continue;
                long contentLen = resp.body().contentLength();
                long total = contentLen > 0 ? contentLen : expectedSize;
                try (InputStream is = resp.body().byteStream();
                     FileOutputStream fos = new FileOutputStream(dst)) {
                    byte[] buf = new byte[65536];
                    long downloaded = 0;
                    int lastPct = -1;
                    int read;
                    while ((read = is.read(buf)) != -1) {
                        fos.write(buf, 0, read);
                        downloaded += read;
                        if (total > 0 && listener != null) {
                            int pct = (int) Math.min(99, (downloaded * 100L) / total);
                            if (pct != lastPct) {
                                lastPct = pct;
                                listener.onProgress(pct, "正在下载 (" + sourceLabel + ") " + pct + "%");
                            }
                        }
                    }
                    fos.flush();
                }
                if (dst.length() > 0 && isValidDownloadedApk(dst, expectedSize)) {
                    return true;
                }
                //noinspection ResultOfMethodCallIgnored
                dst.delete();
            } catch (Exception ignored) {
                if (dst.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    dst.delete();
                }
            }
        }
        return false;
    }

    private static boolean isValidDownloadedApk(File file, long expectedSize) {
        if (file == null || !file.isFile()) return false;
        long len = file.length();
        if (len < 1024L) return false;
        if (expectedSize > 0L && len != expectedSize) return false;
        try (FileInputStream fis = new FileInputStream(file)) {
            byte[] header = new byte[4];
            if (fis.read(header) != 4) return false;
            return header[0] == 0x50 && header[1] == 0x4B && header[2] == 0x03 && header[3] == 0x04;
        } catch (Exception e) {
            return false;
        }
    }

    @SuppressWarnings("deprecation")
    private boolean verifySigningCertMatch(File apkFile) {
        try {
            PackageManager pm = appContext.getPackageManager();
            int flags = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
                    ? PackageManager.GET_SIGNING_CERTIFICATES
                    : PackageManager.GET_SIGNATURES;
            Set<String> installedDigests = getCertDigests(pm.getPackageInfo(appContext.getPackageName(), flags));
            PackageInfo archiveInfo = pm.getPackageArchiveInfo(apkFile.getAbsolutePath(), flags);
            if (archiveInfo == null) return false;
            Set<String> archiveDigests = getCertDigests(archiveInfo);
            if (installedDigests.isEmpty() || archiveDigests.isEmpty()) return false;
            return installedDigests.equals(archiveDigests);
        } catch (Exception e) {
            return false;
        }
    }

    @SuppressWarnings("deprecation")
    private static Set<String> getCertDigests(PackageInfo pi) throws Exception {
        Set<String> out = new HashSet<>();
        if (pi == null) return out;
        Signature[] sigs = null;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && pi.signingInfo != null) {
            SigningInfo si = pi.signingInfo;
            sigs = si.hasMultipleSigners() ? si.getApkContentsSigners() : si.getSigningCertificateHistory();
        } else if (pi.signatures != null) {
            sigs = pi.signatures;
        }
        if (sigs == null) return out;
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        for (Signature s : sigs) {
            byte[] d = md.digest(s.toByteArray());
            out.add(toHex(d));
        }
        return out;
    }

    private static String sha256File(File f) throws IOException {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            try (FileInputStream fis = new FileInputStream(f)) {
                byte[] buf = new byte[65536];
                int n;
                while ((n = fis.read(buf)) != -1) {
                    md.update(buf, 0, n);
                }
            }
            return toHex(md.digest());
        } catch (IOException e) {
            throw e;
        } catch (Exception e) {
            throw new IOException(e);
        }
    }

    private static String toHex(byte[] bytes) {
        StringBuilder sb = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) {
            sb.append(String.format(Locale.US, "%02x", b));
        }
        return sb.toString();
    }
}
