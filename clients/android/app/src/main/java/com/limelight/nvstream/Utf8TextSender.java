package com.limelight.nvstream;

import com.limelight.binding.input.KeyboardShortcut;
import com.limelight.nvstream.input.KeyboardPacket;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;

/**
 * UTF-8 safe chunked text sender for Moonlight / Sunshine input streams.
 *
 * <p>Moonlight's {@code NV_UNICODE_PACKET} has a hard 32-byte wire buffer
 * ({@code UTF8_TEXT_EVENT_MAX_COUNT = 32}), and direct {@code \n} Unicode injection is
 * ignored by most Windows and macOS apps. This sender normalizes line endings, chunks each
 * line to at most {@value #MAX_UTF8_CHUNK_BYTES} UTF-8 bytes strictly on Unicode codepoint
 * boundaries (never splitting multi-byte CJK sequences or UTF-16 surrogate pairs), emits
 * {@code Shift+Return} between lines, optionally emits a trailing plain {@code Return},
 * and paces packets serially on a dedicated background thread.
 *
 * <p>Privacy: user text is never logged.
 */
public class Utf8TextSender {
    public static final int MAX_UTF8_CHUNK_BYTES = 28;
    public static final long DEFAULT_PACING_MS = 8L;

    public static final int VK_BACK = 0x08;
    public static final int VK_RETURN = 0x0D;
    public static final short KEY_BACK = (short) (VK_BACK | 0x8000);
    public static final short KEY_RETURN = (short) (VK_RETURN | 0x8000);
    public static final short KEY_SHIFT = (short) (KeyboardShortcut.VK_SHIFT | 0x8000);

    public interface Transport {
        void sendUtf8Text(String chunk);
        void sendKeyboardInput(short keyCode, byte keyDirection, byte modifiers, byte flags);
    }

    public enum StepType {
        UTF8_TEXT,
        KEY_EVENT
    }

    public static final class Step {
        public final StepType type;
        public final String text;
        public final short keyCode;
        public final byte keyDirection;
        public final byte modifiers;

        private Step(StepType type, String text, short keyCode, byte keyDirection, byte modifiers) {
            this.type = type;
            this.text = text;
            this.keyCode = keyCode;
            this.keyDirection = keyDirection;
            this.modifiers = modifiers;
        }

        public static Step utf8Text(String chunk) {
            return new Step(StepType.UTF8_TEXT, chunk, (short) 0, (byte) 0, (byte) 0);
        }

        public static Step keyEvent(short keyCode, byte keyDirection, byte modifiers) {
            return new Step(StepType.KEY_EVENT, null, keyCode, keyDirection, modifiers);
        }
    }

    private final Transport transport;
    private final long pacingMs;
    private final ExecutorService executor;
    private final AtomicLong generation = new AtomicLong(0);
    private final Object pendingLock = new Object();
    private final List<Future<?>> pendingFutures = new ArrayList<>();
    private volatile boolean isShutdown = false;

    public Utf8TextSender(final NvConnection connection) {
        this(new Transport() {
            @Override
            public void sendUtf8Text(String chunk) {
                if (connection != null) {
                    connection.sendUtf8Text(chunk);
                }
            }

            @Override
            public void sendKeyboardInput(short keyCode, byte keyDirection, byte modifiers, byte flags) {
                if (connection != null) {
                    connection.sendKeyboardInput(keyCode, keyDirection, modifiers, flags);
                }
            }
        }, DEFAULT_PACING_MS);
    }

    public Utf8TextSender(Transport transport) {
        this(transport, DEFAULT_PACING_MS);
    }

    public Utf8TextSender(Transport transport, long pacingMs) {
        if (transport == null) {
            throw new IllegalArgumentException("transport must not be null");
        }
        this.transport = transport;
        this.pacingMs = Math.max(0L, pacingMs);
        this.executor = Executors.newSingleThreadExecutor(r -> {
            Thread t = new Thread(r, "SideLantern-Utf8TextSender");
            t.setDaemon(true);
            return t;
        });
    }

    /**
     * Normalizes {@code \r\n} and standalone {@code \r} line endings to {@code \n}.
     */
    public static String normalizeLineEndings(String text) {
        if (text == null || text.isEmpty()) {
            return "";
        }
        if (text.indexOf('\r') < 0) {
            return text;
        }
        StringBuilder sb = new StringBuilder(text.length());
        int len = text.length();
        for (int i = 0; i < len; i++) {
            char c = text.charAt(i);
            if (c == '\r') {
                sb.append('\n');
                if (i + 1 < len && text.charAt(i + 1) == '\n') {
                    i++;
                }
            } else {
                sb.append(c);
            }
        }
        return sb.toString();
    }

    /**
     * Splits a single line (no line breaks) into UTF-8 chunks of at most {@code maxBytes}
     * bytes strictly on Unicode codepoint boundaries.
     */
    public static List<String> chunkLineUtf8(String line, int maxBytes) {
        if (line == null || line.isEmpty()) {
            return Collections.emptyList();
        }
        int limit = Math.max(4, maxBytes);
        List<String> chunks = new ArrayList<>();
        int len = line.length();
        int chunkStart = 0;
        int chunkBytes = 0;
        int i = 0;

        while (i < len) {
            int cp = line.codePointAt(i);
            int charCount = Character.charCount(cp);
            int cpBytes = utf8ByteLength(cp, charCount);

            if (chunkBytes + cpBytes > limit && i > chunkStart) {
                chunks.add(line.substring(chunkStart, i));
                chunkStart = i;
                chunkBytes = 0;
            }
            chunkBytes += cpBytes;
            i += charCount;
        }

        if (chunkStart < len) {
            chunks.add(line.substring(chunkStart, len));
        }
        return chunks;
    }

    private static int utf8ByteLength(int codePoint, int charCount) {
        if (charCount == 1 && Character.isSurrogate((char) codePoint)) {
            // Unpaired UTF-16 surrogate encodes to U+FFFD (3 bytes in UTF-8).
            return 3;
        }
        if (codePoint <= 0x7F) {
            return 1;
        }
        if (codePoint <= 0x7FF) {
            return 2;
        }
        if (codePoint <= 0xFFFF) {
            return 3;
        }
        return 4;
    }

    /**
     * Builds the ordered wire-event plan for sending {@code text} with optional trailing
     * plain {@code Return}.
     */
    public static List<Step> buildPlan(String text, boolean submitEnter) {
        List<Step> steps = new ArrayList<>();
        if (text != null && !text.isEmpty()) {
            String normalized = normalizeLineEndings(text);
            String[] lines = normalized.split("\n", -1);
            for (int lineIdx = 0; lineIdx < lines.length; lineIdx++) {
                List<String> chunks = chunkLineUtf8(lines[lineIdx], MAX_UTF8_CHUNK_BYTES);
                for (String chunk : chunks) {
                    steps.add(Step.utf8Text(chunk));
                }
                if (lineIdx + 1 < lines.length) {
                    appendShiftReturn(steps);
                }
            }
        }
        if (submitEnter) {
            appendPlainReturn(steps);
        }
        return steps;
    }

    private static void appendShiftReturn(List<Step> steps) {
        steps.add(Step.keyEvent(KEY_SHIFT, KeyboardPacket.KEY_DOWN, KeyboardPacket.MODIFIER_SHIFT));
        steps.add(Step.keyEvent(KEY_RETURN, KeyboardPacket.KEY_DOWN, KeyboardPacket.MODIFIER_SHIFT));
        steps.add(Step.keyEvent(KEY_RETURN, KeyboardPacket.KEY_UP, KeyboardPacket.MODIFIER_SHIFT));
        steps.add(Step.keyEvent(KEY_SHIFT, KeyboardPacket.KEY_UP, (byte) 0));
    }

    private static void appendPlainReturn(List<Step> steps) {
        steps.add(Step.keyEvent(KEY_RETURN, KeyboardPacket.KEY_DOWN, (byte) 0));
        steps.add(Step.keyEvent(KEY_RETURN, KeyboardPacket.KEY_UP, (byte) 0));
    }

    /**
     * Builds the ordered wire-event plan for sending {@code count} virtual Backspace taps.
     */
    public static List<Step> buildBackspacePlan(int count, byte modifiers) {
        if (count <= 0) {
            return Collections.emptyList();
        }
        List<Step> steps = new ArrayList<>(count * 2);
        for (int i = 0; i < count; i++) {
            steps.add(Step.keyEvent(KEY_BACK, KeyboardPacket.KEY_DOWN, modifiers));
            steps.add(Step.keyEvent(KEY_BACK, KeyboardPacket.KEY_UP, modifiers));
        }
        return steps;
    }

    /**
     * Builds the ordered wire-event plan for a single virtual key tap (key down + key up).
     */
    public static List<Step> buildVirtualKeyTapPlan(int vk, byte modifiers) {
        if (vk == 0) {
            return Collections.emptyList();
        }
        short keyCode = (short) (vk | 0x8000);
        List<Step> steps = new ArrayList<>(2);
        steps.add(Step.keyEvent(keyCode, KeyboardPacket.KEY_DOWN, modifiers));
        steps.add(Step.keyEvent(keyCode, KeyboardPacket.KEY_UP, modifiers));
        return steps;
    }

    /**
     * Queues {@code text} for serial paced delivery on the background thread.
     *
     * @return {@code true} if steps were queued, {@code false} if shut down or nothing to send.
     */
    public boolean send(String text, boolean submitEnter) {
        return enqueueSteps(buildPlan(text, submitEnter));
    }

    /**
     * Queues {@code count} virtual Backspace taps on the same single serial executor as
     * {@link #send(String, boolean)} so voice/IME revisions execute in strict FIFO order.
     */
    public boolean sendBackspaces(int count) {
        return sendBackspaces(count, 0);
    }

    /**
     * Queues {@code count} virtual Backspace taps with the given modifier flags on the same
     * single serial executor as {@link #send(String, boolean)}.
     */
    public boolean sendBackspaces(int count, int modifiers) {
        return enqueueSteps(buildBackspacePlan(count, (byte) modifiers));
    }

    /**
     * Queues a single virtual key tap on the same single serial executor as
     * {@link #send(String, boolean)} so Return / locked-modifier hotkeys stay strictly ordered
     * with surrounding UTF-8 text and backspaces.
     */
    public boolean sendVirtualKeyTap(int vk, int modifiers) {
        return enqueueSteps(buildVirtualKeyTapPlan(vk, (byte) modifiers));
    }

    private boolean enqueueSteps(final List<Step> steps) {
        if (isShutdown || steps == null || steps.isEmpty()) {
            return false;
        }
        final long taskGen = generation.get();
        synchronized (pendingLock) {
            if (isShutdown) {
                return false;
            }
            final Future<?>[] holder = new Future<?>[1];
            Future<?> future = executor.submit(() -> {
                try {
                    // Clear any leftover interrupt from a previously cancelled task if this
                    // task belongs to the current active generation.
                    if (generation.get() == taskGen && !isShutdown) {
                        Thread.interrupted();
                    }
                    for (int i = 0; i < steps.size(); i++) {
                        if (isShutdown || generation.get() != taskGen || Thread.currentThread().isInterrupted()) {
                            return;
                        }
                        Step step = steps.get(i);
                        if (step.type == StepType.UTF8_TEXT) {
                            transport.sendUtf8Text(step.text);
                        } else {
                            transport.sendKeyboardInput(step.keyCode, step.keyDirection, step.modifiers, (byte) 0);
                        }
                        if (pacingMs > 0L && i + 1 < steps.size()) {
                            try {
                                Thread.sleep(pacingMs);
                            } catch (InterruptedException e) {
                                return;
                            }
                        }
                    }
                } finally {
                    synchronized (pendingLock) {
                        if (holder[0] != null) {
                            pendingFutures.remove(holder[0]);
                        }
                    }
                }
            });
            holder[0] = future;
            pendingFutures.add(future);
            return true;
        }
    }

    /**
     * Cancels all queued and in-flight packets without shutting down the executor so future
     * sessions after reconnect can continue using this sender.
     */
    public void cancelPending() {
        generation.incrementAndGet();
        synchronized (pendingLock) {
            for (Future<?> f : pendingFutures) {
                f.cancel(true);
            }
            pendingFutures.clear();
        }
    }

    /**
     * Cancels pending work and permanently terminates the background executor.
     */
    public void shutdown() {
        isShutdown = true;
        cancelPending();
        executor.shutdownNow();
    }

    /**
     * Blocks until all previously queued tasks finish or the timeout expires.
     * Intended for deterministic JVM tests.
     */
    public boolean awaitIdle(long timeoutMs) throws InterruptedException {
        if (isShutdown) {
            return true;
        }
        try {
            Future<?> barrier = executor.submit(() -> {
            });
            barrier.get(timeoutMs, TimeUnit.MILLISECONDS);
            return true;
        } catch (InterruptedException e) {
            throw e;
        } catch (Exception e) {
            return false;
        }
    }
}
