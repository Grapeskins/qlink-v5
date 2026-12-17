package com.limelight.utils;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.ClipData;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.os.Process;

import com.limelight.BuildConfig;
import com.limelight.LimeLog;
import com.limelight.easytier.EasyTierManager;
import com.limelight.easytier.EasyTierState;
import com.limelight.files.SideLanternFileProvider;
import com.limelight.network.NetworkRouter;
import com.limelight.preferences.AppLanguageManager;
import com.limelight.tailscale.TailscaleManager;
import com.limelight.tailscale.TailscaleState;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.URI;
import java.net.URISyntaxException;
import java.nio.charset.StandardCharsets;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import java.util.regex.Pattern;

/**
 * Collects, redacts, writes, prunes, and shares SideLantern Android diagnostic logs.
 * Exported files are stored under {@code files/SideLanternTransfers/diagnostics/} so
 * {@link SideLanternFileProvider} can share them safely without extra dependencies.
 */
public final class DiagnosticsLogExporter {
    public static final int MAX_EXPORTED_FILES = 3;
    public static final int MAX_LOGCAT_LINES = 1500;
    public static final int MAX_LOGCAT_BYTES = 512 * 1024;
    public static final long LOGCAT_TIMEOUT_MS = 3000L;

    private static final String TRANSFERS_DIR_NAME = "SideLanternTransfers";
    private static final String DIAGNOSTICS_DIR_NAME = "diagnostics";
    private static final String FILE_PREFIX = "sidelantern-android-";
    private static final String FILE_SUFFIX = ".log";

    private static final String REDACTED = "[REDACTED]";
    private static final String REDACTED_PRIVATE_KEY = "[REDACTED_PRIVATE_KEY]";

    private static final String SENSITIVE_KEYS =
            "rikey|riKeyHex|networkSecret|network_secret|password|pin|clientpairingsecret|serverchallengeresp";

    private static final Pattern PEM_PRIVATE_KEY_PATTERN = Pattern.compile(
            "-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\\s\\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----");

    private static final Pattern EASYTIER_INVITE_PATTERN = Pattern.compile(
            "(?i)sl-et://v1/(?!\\[REDACTED\\])[^\\s\"'<>\\)\\]},;]+");

    private static final Pattern URL_USERINFO_PATTERN = Pattern.compile(
            "(://[^/\\s:@]+:)(?!\\[REDACTED\\])([^/\\s@]+)(@)");

    private static final Pattern AUTH_BEARER_PATTERN = Pattern.compile(
            "(?i)(Authorization[\"']?\\s*(?:[:=]|%3A|%3D)\\s*[\"']?Bearer\\s+)(?!\\[REDACTED\\])((?:(?!%26)[^\\s\"',;\\]}&])+)");

    private static final Pattern JSON_SECRET_STRING_PATTERN = Pattern.compile(
            "(?i)(\"(?:" + SENSITIVE_KEYS + ")\"\\s*:\\s*\")(?!\\[REDACTED\\]\")((?:\\\\.|[^\"\\\\])*)(\")");

    private static final Pattern JSON_SECRET_UNQUOTED_PATTERN = Pattern.compile(
            "(?i)(\"(?:" + SENSITIVE_KEYS + ")\"\\s*:\\s*)(?!(?:null|true|false)\\b)(?!\\[REDACTED\\])([^\\s,\"'\\]}]+)");

    private static final Pattern KV_SECRET_QUOTED_PATTERN = Pattern.compile(
            "(?i)(?<![A-Za-z0-9_\"])((?:" + SENSITIVE_KEYS + ")\\s*(?:=|%3D|:|%3A)\\s*)([\"'])(?!\\[REDACTED\\]\\2)((?:\\\\.|(?!\\2)[^\\\\])*)(\\2)");

    private static final Pattern KV_SECRET_UNQUOTED_PATTERN = Pattern.compile(
            "(?i)(?<![A-Za-z0-9_\"])((?:" + SENSITIVE_KEYS + ")\\s*(?:=|%3D|:|%3A)\\s*)(?!\\[REDACTED\\])((?:(?!%26)[^\\s&;,\"'\\]})])+)");

    private DiagnosticsLogExporter() {}

    /**
     * Strictly scrubs secrets, session keys, credentials, invite tokens, bearer tokens,
     * and PEM private keys from diagnostic log text while preserving normal diagnostic fields.
     */
    public static String redactLogText(String raw) {
        if (raw == null || raw.isEmpty()) {
            return "";
        }
        String text = raw;
        text = PEM_PRIVATE_KEY_PATTERN.matcher(text).replaceAll(REDACTED_PRIVATE_KEY);
        text = EASYTIER_INVITE_PATTERN.matcher(text).replaceAll("sl-et://v1/" + REDACTED);
        text = URL_USERINFO_PATTERN.matcher(text).replaceAll("$1" + REDACTED + "$3");
        text = AUTH_BEARER_PATTERN.matcher(text).replaceAll("$1" + REDACTED);
        text = JSON_SECRET_STRING_PATTERN.matcher(text).replaceAll("$1" + REDACTED + "$3");
        text = JSON_SECRET_UNQUOTED_PATTERN.matcher(text).replaceAll("$1" + REDACTED);
        text = KV_SECRET_QUOTED_PATTERN.matcher(text).replaceAll("$1$2" + REDACTED + "$4");
        text = KV_SECRET_UNQUOTED_PATTERN.matcher(text).replaceAll("$1" + REDACTED);
        return text;
    }

    /**
     * Formats a raw EasyTier node URL into {@code host:port} only, stripping scheme,
     * any accidental userinfo, path, or query parameters.
     */
    public static String formatNodeHostPort(String rawPeerUrl) {
        if (rawPeerUrl == null) {
            return "";
        }
        String trimmed = rawPeerUrl.trim();
        if (trimmed.isEmpty()) {
            return "";
        }
        try {
            URI uri = new URI(trimmed);
            String host = uri.getHost();
            int port = uri.getPort();
            if (host != null && !host.isEmpty()) {
                if (host.contains(":") && !host.startsWith("[")) {
                    host = "[" + host + "]";
                }
                return port > 0 ? (host + ":" + port) : host;
            }
        } catch (URISyntaxException ignored) {
            // Fall through to best-effort authority stripping.
        }
        int schemeIdx = trimmed.indexOf("://");
        String authority = schemeIdx >= 0 ? trimmed.substring(schemeIdx + 3) : trimmed;
        for (char sep : new char[]{'/', '?', '#'}) {
            int idx = authority.indexOf(sep);
            if (idx >= 0) {
                authority = authority.substring(0, idx);
            }
        }
        int atIdx = authority.lastIndexOf('@');
        if (atIdx >= 0) {
            authority = authority.substring(atIdx + 1);
        }
        return authority.trim();
    }

    /**
     * Prunes older {@code .log} files inside {@code diagnosticsDir}, keeping only the newest
     * {@code maxKeep} files (ordered by lastModified descending, then filename descending).
     *
     * @return number of deleted files.
     */
    public static int pruneOldLogFiles(File diagnosticsDir, int maxKeep) {
        if (diagnosticsDir == null || !diagnosticsDir.isDirectory()) {
            return 0;
        }
        File[] logFiles = diagnosticsDir.listFiles(
                (dir, name) -> name != null && name.endsWith(FILE_SUFFIX));
        if (logFiles == null || logFiles.length <= Math.max(0, maxKeep)) {
            return 0;
        }
        Arrays.sort(logFiles, (a, b) -> {
            int timeCmp = Long.compare(b.lastModified(), a.lastModified());
            if (timeCmp != 0) {
                return timeCmp;
            }
            return b.getName().compareTo(a.getName());
        });
        int keep = Math.max(0, maxKeep);
        int deleted = 0;
        for (int i = keep; i < logFiles.length; i++) {
            if (logFiles[i] != null && logFiles[i].isFile() && logFiles[i].delete()) {
                deleted++;
            }
        }
        return deleted;
    }

    /**
     * Collects header snapshot, cached network/mesh summary, recent {@link LimeLog} ring buffer,
     * and current-process {@code logcat}, scrubs all secrets, writes a UTF-8 {@code .log} file
     * under {@code files/SideLanternTransfers/diagnostics/}, and prunes older exports beyond
     * {@link #MAX_EXPORTED_FILES}. Must be called on a background thread.
     */
    public static File exportLogs(Context context) throws IOException {
        if (context == null) {
            throw new IllegalArgumentException("context must not be null");
        }
        Context appContext = context.getApplicationContext();
        File diagnosticsDir = getDiagnosticsDir(appContext);
        if (!diagnosticsDir.exists() && !diagnosticsDir.mkdirs()) {
            throw new IOException("Failed to create diagnostics directory: " + diagnosticsDir);
        }

        Date now = new Date();
        String fileStamp = new SimpleDateFormat("yyyyMMdd-HHmmss", Locale.US).format(now);
        File outFile = resolveUniqueLogFile(diagnosticsDir, fileStamp);

        StringBuilder report = new StringBuilder(16 * 1024);
        appendHeaderSnapshot(report, appContext, now);
        appendNetworkMeshSummary(report);
        appendLimeLogRingBuffer(report);
        appendCurrentProcessLogcat(report);

        String finalContent = redactLogText(report.toString());
        try (FileOutputStream fos = new FileOutputStream(outFile)) {
            fos.write(finalContent.getBytes(StandardCharsets.UTF_8));
            fos.flush();
        }

        pruneOldLogFiles(diagnosticsDir, MAX_EXPORTED_FILES);
        return outFile;
    }

    /**
     * Launches the Android system share chooser for an exported diagnostic {@code .log} file
     * served through {@link SideLanternFileProvider}, attaching {@link ClipData#newRawUri} and
     * {@link Intent#FLAG_GRANT_READ_URI_PERMISSION} for reliable permission grants on API 21–36.
     */
    public static boolean shareLogFile(Context context, File file, CharSequence chooserTitle) {
        if (context == null || file == null || !file.isFile()) {
            return false;
        }
        Uri uri = SideLanternFileProvider.getUriForFile(context, file);
        if (uri == null) {
            return false;
        }
        Intent sendIntent = new Intent(Intent.ACTION_SEND);
        sendIntent.setType("text/plain");
        sendIntent.putExtra(Intent.EXTRA_STREAM, uri);
        sendIntent.putExtra(Intent.EXTRA_SUBJECT, file.getName());
        sendIntent.setClipData(ClipData.newRawUri(file.getName(), uri));
        sendIntent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);

        Intent chooser = Intent.createChooser(sendIntent, chooserTitle);
        chooser.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        if (!(context instanceof Activity)) {
            chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        }
        try {
            context.startActivity(chooser);
            return true;
        } catch (ActivityNotFoundException | SecurityException e) {
            LimeLog.warning("Failed to launch diagnostics share chooser: " + e.getMessage());
            return false;
        }
    }

    static File getDiagnosticsDir(Context context) {
        return new File(new File(context.getFilesDir(), TRANSFERS_DIR_NAME), DIAGNOSTICS_DIR_NAME);
    }

    private static File resolveUniqueLogFile(File dir, String stamp) {
        File candidate = new File(dir, FILE_PREFIX + stamp + FILE_SUFFIX);
        int suffix = 1;
        while (candidate.exists() && suffix < 100) {
            candidate = new File(dir, FILE_PREFIX + stamp + "-" + suffix + FILE_SUFFIX);
            suffix++;
        }
        return candidate;
    }

    private static void appendHeaderSnapshot(StringBuilder sb, Context context, Date now) {
        String isoTimestamp = new SimpleDateFormat("yyyy-MM-dd HH:mm:ss Z", Locale.US).format(now);
        String versionDisplay = AppLanguageManager.formatVersionDisplay(
                BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE);
        String manufacturer = Build.MANUFACTURER != null ? Build.MANUFACTURER.trim() : "";
        String model = Build.MODEL != null ? Build.MODEL.trim() : "";
        String device = (manufacturer + " " + model).trim();
        if (device.isEmpty()) {
            device = "unknown";
        }

        sb.append("=== SideLantern Android Diagnostics ===\n");
        sb.append("App: SideLantern\n");
        sb.append("Version: ").append(versionDisplay).append('\n');
        sb.append("Git Commit: ").append(nonEmptyOr(BuildConfig.GIT_COMMIT, "unknown")).append('\n');
        sb.append("Android: ").append(nonEmptyOr(Build.VERSION.RELEASE, "unknown"))
                .append(" (SDK ").append(Build.VERSION.SDK_INT).append(")\n");
        sb.append("Device: ").append(device).append('\n');
        sb.append("App Language: ").append(AppLanguageManager.getLanguage(context)).append('\n');
        sb.append("Timestamp: ").append(isoTimestamp).append('\n');
        sb.append("PID: ").append(Process.myPid()).append('\n');
        sb.append('\n');
    }

    private static void appendNetworkMeshSummary(StringBuilder sb) {
        sb.append("=== Network / Mesh Summary ===\n");

        NetworkRouter router = NetworkRouter.getInstanceIfInitialized();
        if (router == null) {
            sb.append("NetworkRouter: not initialized\n");
        } else {
            sb.append("NetworkRouter: activeProviderId=")
                    .append(nonEmptyOr(router.getActiveProviderId(), "none"))
                    .append('\n');
        }

        TailscaleManager ts = TailscaleManager.getInstanceIfInitialized();
        if (ts == null) {
            sb.append("Tailscale: not initialized\n");
        } else {
            TailscaleState state = ts.getState();
            int totalPeers = state != null ? state.peers.size() : 0;
            int onlinePeers = 0;
            if (state != null) {
                for (TailscaleState.Peer p : state.peers) {
                    if (p != null && p.online) {
                        onlinePeers++;
                    }
                }
            }
            sb.append("Tailscale: enabled=").append(ts.isEnabled())
                    .append(", phase=").append(state != null ? state.phase : "unknown")
                    .append(", ip=").append(state != null ? nonEmptyOr(state.ip, "none") : "none")
                    .append(", connectionMode=").append(state != null ? nonEmptyOr(state.connectionMode, "idle") : "idle")
                    .append(", relay=").append(state != null ? nonEmptyOr(state.relay, "none") : "none")
                    .append(", peers=").append(totalPeers).append(" (online=").append(onlinePeers).append(')');
            if (state != null && !state.error.isEmpty()) {
                sb.append(", error=").append(redactLogText(state.error));
            }
            sb.append('\n');
        }

        EasyTierManager et = EasyTierManager.getInstanceIfInitialized();
        if (et == null) {
            sb.append("EasyTier: not initialized\n");
        } else {
            EasyTierState state = et.getState();
            int totalPeers = state != null ? state.peers.size() : 0;
            int onlinePeers = 0;
            if (state != null) {
                for (EasyTierState.Peer p : state.peers) {
                    if (p != null && p.online) {
                        onlinePeers++;
                    }
                }
            }
            List<String> rawNodes = et.getCustomPeers();
            List<String> safeNodes = new ArrayList<>();
            if (rawNodes != null) {
                for (String rawNode : rawNodes) {
                    String hostPort = formatNodeHostPort(rawNode);
                    if (!hostPort.isEmpty()) {
                        safeNodes.add(hostPort);
                    }
                }
            }
            sb.append("EasyTier: enabled=").append(et.isEnabled())
                    .append(", phase=").append(state != null ? state.phase.wireValue() : "unknown")
                    .append(", signalingConnected=").append(state != null && state.signalingConnected)
                    .append(", ip=").append(state != null ? nonEmptyOr(state.ip, "none") : "none")
                    .append(", connectionMode=").append(state != null ? nonEmptyOr(state.connectionMode, "idle") : "idle")
                    .append(", peers=").append(totalPeers).append(" (online=").append(onlinePeers).append(')')
                    .append(", nodes=").append(safeNodes.isEmpty() ? "none" : String.join(", ", safeNodes));
            if (state != null && !state.error.isEmpty()) {
                sb.append(", error=").append(redactLogText(state.error));
            }
            sb.append('\n');
        }
        sb.append('\n');
    }

    private static void appendLimeLogRingBuffer(StringBuilder sb) {
        List<String> recent = LimeLog.getRecentLogs();
        sb.append("=== Recent LimeLog Ring Buffer (").append(recent.size()).append(" entries) ===\n");
        if (recent.isEmpty()) {
            sb.append("(no LimeLog entries recorded)\n");
        } else {
            for (String line : recent) {
                sb.append(redactLogText(line)).append('\n');
            }
        }
        sb.append('\n');
    }

    private static void appendCurrentProcessLogcat(StringBuilder sb) {
        int pid = Process.myPid();
        sb.append("=== Current Process Logcat (pid=").append(pid)
                .append(", last ").append(MAX_LOGCAT_LINES).append(" lines, max 512 KiB) ===\n");
        sb.append(captureCurrentProcessLogcat(pid));
        if (sb.length() > 0 && sb.charAt(sb.length() - 1) != '\n') {
            sb.append('\n');
        }
    }

    private static final class LogcatResult {
        final byte[] output;
        final boolean truncated;
        final boolean timedOut;
        final int exitCode;
        final String errorMessage;

        LogcatResult(byte[] output, boolean truncated, boolean timedOut, int exitCode, String errorMessage) {
            this.output = output;
            this.truncated = truncated;
            this.timedOut = timedOut;
            this.exitCode = exitCode;
            this.errorMessage = errorMessage;
        }
    }

    private static String captureCurrentProcessLogcat(int pid) {
        List<String> fallbackCommand = Arrays.asList(
                "logcat", "-d", "-t", String.valueOf(MAX_LOGCAT_LINES));
        LogcatResult result;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            List<String> pidCommand = Arrays.asList(
                    "logcat", "-d", "-t", String.valueOf(MAX_LOGCAT_LINES), "--pid=" + pid);
            result = runLogcatCommand(pidCommand);
            boolean failedWithNonZeroExit = result.errorMessage == null
                    && !result.timedOut
                    && !result.truncated
                    && result.exitCode != 0;
            if (failedWithNonZeroExit) {
                // Retry once without --pid if logcat rejected the flag.
                result = runLogcatCommand(fallbackCommand);
            }
        } else {
            // API 21-23 logcat does not support --pid=; logd already scopes output to this app UID.
            result = runLogcatCommand(fallbackCommand);
        }

        if (!result.timedOut && !result.truncated && result.errorMessage == null && result.exitCode != 0) {
            return "(logcat unavailable: exited with code " + result.exitCode + ")\n";
        }
        if (result.output.length == 0) {
            if (result.timedOut) {
                return "(logcat timed out after " + LOGCAT_TIMEOUT_MS + " ms)\n";
            }
            if (result.errorMessage != null) {
                return "(logcat unavailable: " + result.errorMessage + ")\n";
            }
            return "(no logcat output captured)\n";
        }

        String text = redactLogText(new String(result.output, StandardCharsets.UTF_8));
        StringBuilder out = new StringBuilder(text.length() + 96);
        out.append(text);
        if (out.length() > 0 && out.charAt(out.length() - 1) != '\n') {
            out.append('\n');
        }
        if (result.truncated) {
            out.append("[logcat output truncated at 512 KiB]\n");
        }
        if (result.timedOut) {
            out.append("[logcat capture timed out after ").append(LOGCAT_TIMEOUT_MS).append(" ms]\n");
        }
        return out.toString();
    }

    private static LogcatResult runLogcatCommand(List<String> command) {
        java.lang.Process process = null;
        boolean timedOut = false;
        try {
            ProcessBuilder pb = new ProcessBuilder(command);
            pb.redirectErrorStream(true);
            process = pb.start();
            final java.lang.Process activeProcess = process;

            final ByteArrayOutputStream buffer = new ByteArrayOutputStream(32 * 1024);
            final AtomicBoolean truncated = new AtomicBoolean(false);
            final AtomicReference<IOException> readError = new AtomicReference<>(null);

            Thread readerThread = new Thread(() -> {
                byte[] chunk = new byte[8192];
                try (InputStream is = activeProcess.getInputStream()) {
                    int remaining = MAX_LOGCAT_BYTES;
                    int n;
                    while ((n = is.read(chunk, 0, Math.min(chunk.length, remaining))) != -1) {
                        if (n > 0) {
                            buffer.write(chunk, 0, n);
                            remaining -= n;
                            if (remaining <= 0) {
                                truncated.set(true);
                                destroyProcess(activeProcess, false);
                                break;
                            }
                        }
                    }
                } catch (IOException e) {
                    readError.set(e);
                }
            }, "DiagnosticsLogcatReader");
            readerThread.setDaemon(true);
            readerThread.start();

            try {
                readerThread.join(LOGCAT_TIMEOUT_MS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
            if (readerThread.isAlive()) {
                timedOut = true;
                destroyProcess(activeProcess, true);
                try {
                    readerThread.join(250L);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                }
            }

            int exitCode = -1;
            if (!timedOut && !truncated.get()) {
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        if (activeProcess.waitFor(250L, TimeUnit.MILLISECONDS)) {
                            exitCode = activeProcess.exitValue();
                        } else {
                            timedOut = true;
                            destroyProcess(activeProcess, true);
                        }
                    } else {
                        exitCode = activeProcess.waitFor();
                    }
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                }
            }

            IOException err = readError.get();
            return new LogcatResult(
                    buffer.toByteArray(),
                    truncated.get(),
                    timedOut,
                    exitCode,
                    err != null ? err.getMessage() : null);
        } catch (IOException | SecurityException e) {
            return new LogcatResult(new byte[0], false, false, -1, e.getMessage());
        } finally {
            destroyProcess(process, timedOut);
        }
    }

    private static void destroyProcess(java.lang.Process process, boolean forcibly) {
        if (process == null) {
            return;
        }
        try {
            if (forcibly && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                process.destroyForcibly();
            } else {
                process.destroy();
            }
        } catch (Throwable ignored) {
        }
    }

    private static String nonEmptyOr(String value, String fallback) {
        if (value == null) {
            return fallback;
        }
        String trimmed = value.trim();
        return trimmed.isEmpty() ? fallback : trimmed;
    }
}
