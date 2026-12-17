package com.limelight;

import java.io.IOException;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.logging.FileHandler;
import java.util.logging.Logger;

public class LimeLog {
    private static final Logger LOGGER = Logger.getLogger(LimeLog.class.getName());

    public static final int MAX_RECENT_LOGS = 1000;
    public static final int MAX_ENTRY_CHARS = 4096;
    private static final String TRUNCATED_SUFFIX = "…[truncated]";

    private static final Object RING_LOCK = new Object();
    private static final String[] RING_BUFFER = new String[MAX_RECENT_LOGS];
    private static int ringHead = 0;
    private static int ringSize = 0;

    private static final ThreadLocal<SimpleDateFormat> TIMESTAMP_FORMAT =
            new ThreadLocal<SimpleDateFormat>() {
                @Override
                protected SimpleDateFormat initialValue() {
                    return new SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.US);
                }
            };

    private static void record(String level, String msg) {
        SimpleDateFormat fmt = TIMESTAMP_FORMAT.get();
        String ts = fmt != null ? fmt.format(new Date()) : "";
        String body = msg != null ? msg : "null";
        if (body.length() > MAX_ENTRY_CHARS) {
            body = body.substring(0, MAX_ENTRY_CHARS) + TRUNCATED_SUFFIX;
        }
        String entry = ts + " [" + level + "] " + body;
        synchronized (RING_LOCK) {
            int insertIndex = (ringHead + ringSize) % MAX_RECENT_LOGS;
            RING_BUFFER[insertIndex] = entry;
            if (ringSize < MAX_RECENT_LOGS) {
                ringSize++;
            } else {
                ringHead = (ringHead + 1) % MAX_RECENT_LOGS;
            }
        }
    }

    public static void info(String msg) {
        record("INFO", msg);
        LOGGER.info(msg);
    }

    public static void warning(String msg) {
        record("WARN", msg);
        LOGGER.warning(msg);
    }

    public static void severe(String msg) {
        record("SEVERE", msg);
        LOGGER.severe(msg);
    }

    /**
     * Returns an immutable chronological snapshot (oldest to newest) of the most recent
     * {@link #MAX_RECENT_LOGS} entries logged through {@link LimeLog}.
     */
    public static List<String> getRecentLogs() {
        synchronized (RING_LOCK) {
            if (ringSize == 0) {
                return Collections.emptyList();
            }
            List<String> snapshot = new ArrayList<>(ringSize);
            for (int i = 0; i < ringSize; i++) {
                snapshot.add(RING_BUFFER[(ringHead + i) % MAX_RECENT_LOGS]);
            }
            return Collections.unmodifiableList(snapshot);
        }
    }

    /**
     * Clears the in-memory ring buffer (intended for unit tests).
     */
    public static void clearRecentLogs() {
        synchronized (RING_LOCK) {
            for (int i = 0; i < MAX_RECENT_LOGS; i++) {
                RING_BUFFER[i] = null;
            }
            ringHead = 0;
            ringSize = 0;
        }
    }

    public static void setFileHandler(String fileName) throws IOException {
        LOGGER.addHandler(new FileHandler(fileName));
    }
}
