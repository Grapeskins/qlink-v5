package com.limelight;

import com.limelight.utils.DiagnosticsLogExporter;

import org.junit.After;
import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;

import java.io.File;
import java.io.IOException;
import java.util.List;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

public class DiagnosticsLogExporterTest {

    @Rule
    public TemporaryFolder tempFolder = new TemporaryFolder();

    @After
    public void tearDown() {
        LimeLog.clearRecentLogs();
    }

    @Test
    public void redactLogTextScrubsAllSensitiveSecrets() {
        String raw = String.join("\n",
                "GET https://192.168.1.10:47984/launch?appid=100&rikey=0123456789abcdef0123456789abcdef&rikeyid=42&mode=1920x1080x60",
                "Stream config riKeyHex=deadbeefcafebabe1122334455667788 fps=60",
                "{\"riKeyHex\":\"aabbccddeeff00112233445566778899\",\"rikey\":\"ffeeddccbbaa9988\"}",
                "EasyTier start networkSecret=superSecretNet123 network_secret=snakeSecret456",
                "{\"networkName\":\"sl-abc\",\"networkSecret\":\"jsonNetSecret789\",\"network_secret\":\"jsonSnakeSecret000\"}",
                "Imported invite token sl-et://v1/eyJ2IjoxLCJuIjoic2wtYWJjIiwicyI6InNlY3JldCJ9 successfully",
                "Auth failed password=myPlainPass123 pin=4829",
                "{\"password\":\"jsonPass!@#\",\"pin\":\"9182\"} and numeric {\"pin\": 7364}",
                "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.secretPayload.signatureXYZ",
                "{\"Authorization\": \"Bearer jsonBearerToken999\"}",
                "Key dump:",
                "-----BEGIN RSA PRIVATE KEY-----",
                "MIIEpAIBAAKCAQEAt0secretkeymaterialLINE1",
                "MIIEpAIBAAKCAQEAt0secretkeymaterialLINE2",
                "-----END RSA PRIVATE KEY-----",
                "-----BEGIN PRIVATE KEY-----",
                "MC4CAQAwBQYDK2VwBCIEINpkSecretPKCS8",
                "-----END PRIVATE KEY-----"
        );

        String redacted = DiagnosticsLogExporter.redactLogText(raw);

        String[] forbiddenValues = new String[]{
                "0123456789abcdef0123456789abcdef",
                "deadbeefcafebabe1122334455667788",
                "aabbccddeeff00112233445566778899",
                "ffeeddccbbaa9988",
                "superSecretNet123",
                "snakeSecret456",
                "jsonNetSecret789",
                "jsonSnakeSecret000",
                "eyJ2IjoxLCJuIjoic2wtYWJjIiwicyI6InNlY3JldCJ9",
                "myPlainPass123",
                "4829",
                "jsonPass!@#",
                "9182",
                "7364",
                "eyJhbGciOiJIUzI1NiJ9.secretPayload.signatureXYZ",
                "jsonBearerToken999",
                "MIIEpAIBAAKCAQEAt0secretkeymaterialLINE1",
                "MIIEpAIBAAKCAQEAt0secretkeymaterialLINE2",
                "MC4CAQAwBQYDK2VwBCIEINpkSecretPKCS8"
        };
        for (String secret : forbiddenValues) {
            assertFalse("Secret should have been redacted: " + secret, redacted.contains(secret));
        }

        // Verify non-sensitive context surrounding secrets is preserved.
        assertTrue(redacted.contains("appid=100&rikey=[REDACTED]&rikeyid=42&mode=1920x1080x60"));
        assertTrue(redacted.contains("riKeyHex=[REDACTED] fps=60"));
        assertTrue(redacted.contains("\"riKeyHex\":\"[REDACTED]\""));
        assertTrue(redacted.contains("\"rikey\":\"[REDACTED]\""));
        assertTrue(redacted.contains("\"networkName\":\"sl-abc\""));
        assertTrue(redacted.contains("\"networkSecret\":\"[REDACTED]\""));
        assertTrue(redacted.contains("\"network_secret\":\"[REDACTED]\""));
        assertTrue(redacted.contains("sl-et://v1/[REDACTED] successfully"));
        assertTrue(redacted.contains("password=[REDACTED] pin=[REDACTED]"));
        assertTrue(redacted.contains("Authorization: Bearer [REDACTED]"));
        assertTrue(redacted.contains("[REDACTED_PRIVATE_KEY]"));

        // Double-pass redaction must be strictly idempotent with zero [REDACTED]] corruption.
        String doubleRedacted = DiagnosticsLogExporter.redactLogText(redacted);
        assertEquals(redacted, doubleRedacted);
        assertFalse("Double-pass redaction must never produce [REDACTED]]",
                doubleRedacted.contains("[REDACTED]]"));
    }

    @Test
    public void redactLogTextHandlesExtendedSecretsAndIsIdempotent() {
        String raw = String.join("\n",
                "Invite with base64 chars sl-et://v1/abc+def/ghi== and encoded sl-et://v1/abc%2Bdef/ghi%3D%3D done",
                "Encoded query rikey%3Ddeadbeef%26foo=1 and password%3DsecretValue99",
                "Node URL tcp://user:secretPass@host:11010 connected",
                "Pair request clientpairingsecret=abcd1234&serverchallengeresp=efgh5678&device=phone",
                "Header Authorization=Bearer tok12345"
        );

        String redacted = DiagnosticsLogExporter.redactLogText(raw);

        String[] forbiddenValues = new String[]{
                "abc+def/ghi==",
                "abc%2Bdef/ghi%3D%3D",
                "deadbeef",
                "secretValue99",
                "secretPass",
                "abcd1234",
                "efgh5678",
                "tok12345"
        };
        for (String secret : forbiddenValues) {
            assertFalse("Secret should have been redacted: " + secret, redacted.contains(secret));
        }

        assertTrue(redacted.contains("sl-et://v1/[REDACTED] and encoded sl-et://v1/[REDACTED] done"));
        assertTrue(redacted.contains("rikey%3D[REDACTED]%26foo=1 and password%3D[REDACTED]"));
        assertTrue(redacted.contains("tcp://user:[REDACTED]@host:11010 connected"));
        assertTrue(redacted.contains("clientpairingsecret=[REDACTED]&serverchallengeresp=[REDACTED]&device=phone"));
        assertTrue(redacted.contains("Authorization=Bearer [REDACTED]"));

        String doubleRedacted = DiagnosticsLogExporter.redactLogText(redacted);
        assertEquals(redacted, doubleRedacted);
        assertFalse("Double-pass redaction must never produce [REDACTED]]",
                doubleRedacted.contains("[REDACTED]]"));
    }

    @Test
    public void redactLogTextPreservesNormalDiagnosticLines() {
        assertEquals("", DiagnosticsLogExporter.redactLogText(null));
        assertEquals("", DiagnosticsLogExporter.redactLogText(""));

        String normal = String.join("\n",
                "2025-12-17 10:30:12.345 [INFO] Stream connected: 1920x1080 60fps bitrate=20000kbps",
                "2025-12-17 10:30:13.001 [WARN] MediaCodec decoder latency=8ms mapping=1 pinning=enabled rikeyid=17",
                "Tailscale: enabled=true, phase=running, ip=100.64.0.12, connectionMode=direct, relay=none, peers=3 (online=2)",
                "EasyTier: enabled=true, phase=running, signalingConnected=true, ip=10.126.126.2, nodes=node.example.com:11010",
                "{\"pin\": null, \"connected\": true}"
        );

        assertEquals(normal, DiagnosticsLogExporter.redactLogText(normal));
    }

    @Test
    public void limeLogRingBufferCapsSizeAndRetainsNewestEntries() {
        LimeLog.clearRecentLogs();

        LimeLog.info("first-info");
        LimeLog.warning("first-warn");
        LimeLog.severe("first-severe");

        List<String> initial = LimeLog.getRecentLogs();
        assertEquals(3, initial.size());
        assertTrue(initial.get(0).contains("[INFO] first-info"));
        assertTrue(initial.get(1).contains("[WARN] first-warn"));
        assertTrue(initial.get(2).contains("[SEVERE] first-severe"));

        LimeLog.clearRecentLogs();
        int totalLogged = LimeLog.MAX_RECENT_LOGS + 250;
        for (int i = 0; i < totalLogged; i++) {
            LimeLog.info("entry-" + i);
        }

        List<String> recent = LimeLog.getRecentLogs();
        assertEquals(LimeLog.MAX_RECENT_LOGS, recent.size());
        assertTrue("Oldest retained entry should be entry-250, got: " + recent.get(0),
                recent.get(0).endsWith("[INFO] entry-250"));
        assertTrue("Newest retained entry should be last logged, got: " + recent.get(recent.size() - 1),
                recent.get(recent.size() - 1).endsWith("[INFO] entry-" + (totalLogged - 1)));
    }

    @Test
    public void limeLogRingBufferTruncatesMessagesExceeding4096Chars() {
        LimeLog.clearRecentLogs();

        StringBuilder exactSb = new StringBuilder(LimeLog.MAX_ENTRY_CHARS);
        for (int i = 0; i < LimeLog.MAX_ENTRY_CHARS; i++) {
            exactSb.append('a');
        }
        String exactMsg = exactSb.toString();
        LimeLog.info(exactMsg);

        StringBuilder hugeSb = new StringBuilder(LimeLog.MAX_ENTRY_CHARS + 1000);
        for (int i = 0; i < LimeLog.MAX_ENTRY_CHARS + 1000; i++) {
            hugeSb.append('b');
        }
        LimeLog.warning(hugeSb.toString());

        List<String> recent = LimeLog.getRecentLogs();
        assertEquals(2, recent.size());

        String exactEntry = recent.get(0);
        assertTrue(exactEntry.endsWith("[INFO] " + exactMsg));
        assertFalse(exactEntry.endsWith("…[truncated]"));

        String truncatedEntry = recent.get(1);
        int markerIdx = truncatedEntry.indexOf("[WARN] ");
        assertTrue(markerIdx >= 0);
        String body = truncatedEntry.substring(markerIdx + "[WARN] ".length());
        assertEquals(LimeLog.MAX_ENTRY_CHARS + "…[truncated]".length(), body.length());
        assertTrue(body.endsWith("…[truncated]"));
        assertEquals(hugeSb.substring(0, LimeLog.MAX_ENTRY_CHARS),
                body.substring(0, LimeLog.MAX_ENTRY_CHARS));
    }

    @Test
    public void pruneOldLogFilesKeepsOnlyNewestThreeFiles() throws IOException {
        File dir = tempFolder.newFolder("diagnostics");
        long baseTime = 1_700_000_000_000L;

        File f1 = createLogFile(dir, "sidelantern-android-20250101-100001.log", baseTime + 1000L);
        File f2 = createLogFile(dir, "sidelantern-android-20250101-100002.log", baseTime + 2000L);
        File f3 = createLogFile(dir, "sidelantern-android-20250101-100003.log", baseTime + 3000L);
        File f4 = createLogFile(dir, "sidelantern-android-20250101-100004.log", baseTime + 4000L);
        File f5 = createLogFile(dir, "sidelantern-android-20250101-100005.log", baseTime + 5000L);
        File unrelated = createLogFile(dir, "notes.txt", baseTime);

        int deleted = DiagnosticsLogExporter.pruneOldLogFiles(dir, 3);
        assertEquals(2, deleted);

        assertFalse(f1.exists());
        assertFalse(f2.exists());
        assertTrue(f3.exists());
        assertTrue(f4.exists());
        assertTrue(f5.exists());
        assertTrue("Non-.log files must not be deleted", unrelated.exists());

        // Second pass when already <= 3 should delete nothing.
        assertEquals(0, DiagnosticsLogExporter.pruneOldLogFiles(dir, 3));
    }

    @Test
    public void formatNodeHostPortStripsSchemeUserinfoPathAndQuery() {
        assertEquals("node.example.com:11010",
                DiagnosticsLogExporter.formatNodeHostPort("tcp://node.example.com:11010"));
        assertEquals("[240e:1234::1]:11010",
                DiagnosticsLogExporter.formatNodeHostPort("udp://[240e:1234::1]:11010"));
        assertEquals("1.2.3.4:11010",
                DiagnosticsLogExporter.formatNodeHostPort("tcp://user:secret@1.2.3.4:11010/path?networkSecret=leak"));
        assertEquals("node.example.com:11010",
                DiagnosticsLogExporter.formatNodeHostPort("tcp://node.example.com:11010/path/@anchor?email=a@b.com bad"));
        assertEquals("node.example.com:11010",
                DiagnosticsLogExporter.formatNodeHostPort("tcp://user:secret@node.example.com:11010/path?email=a@b.com bad"));
        assertEquals("node.example.com:11010",
                DiagnosticsLogExporter.formatNodeHostPort("tcp://node.example.com:11010?q=foo@bar baz"));
        assertEquals("", DiagnosticsLogExporter.formatNodeHostPort(""));
        assertEquals("", DiagnosticsLogExporter.formatNodeHostPort(null));
    }

    private static File createLogFile(File dir, String name, long lastModifiedMs) throws IOException {
        File file = new File(dir, name);
        assertTrue(file.createNewFile());
        //noinspection ResultOfMethodCallIgnored
        file.setLastModified(lastModifiedMs);
        return file;
    }
}
