package com.limelight.nvstream.mic;

import android.annotation.SuppressLint;
import android.media.AudioFormat;
import android.media.AudioRecord;
import android.media.MediaRecorder;
import android.media.audiofx.AcousticEchoCanceler;
import android.media.audiofx.NoiseSuppressor;
import android.os.Process;

import com.limelight.LimeLog;

/**
 * Android {@link AudioRecord} microphone capturer using {@code VOICE_COMMUNICATION} at 48 kHz mono
 * 16-bit PCM with hardware {@link AcousticEchoCanceler} and {@link NoiseSuppressor} attached when
 * supported by the device.
 */
public class AndroidMicCapturer implements MicForwarder.AudioCapturer {
    private static final long STOP_JOIN_TIMEOUT_MS = 500L;
    private static final long ZERO_READ_SLEEP_MS = 5L;
    private static final int MAX_CONSECUTIVE_ZERO_READS = 100;

    private final Object lifecycleLock = new Object();
    private volatile boolean running = false;
    private AudioRecord audioRecord;
    private AcousticEchoCanceler aec;
    private NoiseSuppressor ns;
    private Thread captureThread;

    @SuppressLint("MissingPermission")
    @Override
    public boolean start(final MicForwarder.FrameCallback callback) {
        if (callback == null) {
            return false;
        }
        synchronized (lifecycleLock) {
            if (running) {
                return true;
            }
            int minBufBytes = AudioRecord.getMinBufferSize(
                    MicProtocol.SAMPLE_RATE_HZ,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT);
            if (minBufBytes <= 0) {
                LimeLog.warning("AudioRecord.getMinBufferSize failed: " + minBufBytes);
                return false;
            }

            int frameBytes = MicProtocol.FRAME_SAMPLES * 2;
            int bufferBytes = Math.max(minBufBytes, frameBytes * 4);
            // Align to whole 20 ms frames.
            bufferBytes = ((bufferBytes + frameBytes - 1) / frameBytes) * frameBytes;

            AudioRecord record = null;
            AcousticEchoCanceler createdAec = null;
            NoiseSuppressor createdNs = null;
            try {
                record = new AudioRecord(
                        MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                        MicProtocol.SAMPLE_RATE_HZ,
                        AudioFormat.CHANNEL_IN_MONO,
                        AudioFormat.ENCODING_PCM_16BIT,
                        bufferBytes);
                if (record.getState() != AudioRecord.STATE_INITIALIZED) {
                    LimeLog.warning("AudioRecord failed to initialize (state=" + record.getState() + ")");
                    record.release();
                    return false;
                }

                int sessionId = record.getAudioSessionId();
                try {
                    if (AcousticEchoCanceler.isAvailable()) {
                        createdAec = AcousticEchoCanceler.create(sessionId);
                        if (createdAec != null) {
                            createdAec.setEnabled(true);
                        }
                    }
                } catch (Throwable t) {
                    LimeLog.warning("AcousticEchoCanceler init failed: " + t.getMessage());
                }

                try {
                    if (NoiseSuppressor.isAvailable()) {
                        createdNs = NoiseSuppressor.create(sessionId);
                        if (createdNs != null) {
                            createdNs.setEnabled(true);
                        }
                    }
                } catch (Throwable t) {
                    LimeLog.warning("NoiseSuppressor init failed: " + t.getMessage());
                }

                record.startRecording();
                if (record.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) {
                    LimeLog.warning("AudioRecord failed to enter RECORDSTATE_RECORDING");
                    releaseEffects(createdAec, createdNs);
                    record.release();
                    return false;
                }

                this.audioRecord = record;
                this.aec = createdAec;
                this.ns = createdNs;
                this.running = true;

                final AudioRecord activeRecord = record;
                this.captureThread = new Thread(() -> runCaptureLoop(activeRecord, callback), "SideLantern-MicCapture");
                this.captureThread.start();
                return true;
            } catch (RuntimeException e) {
                LimeLog.warning("AudioRecord start failed: " + e.getMessage());
                releaseEffects(createdAec, createdNs);
                if (record != null) {
                    try {
                        record.release();
                    } catch (Throwable ignored) {
                    }
                }
                return false;
            }
        }
    }

    private void runCaptureLoop(AudioRecord record, MicForwarder.FrameCallback callback) {
        try {
            Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO);
        } catch (Throwable ignored) {
        }

        short[] frame = new short[MicProtocol.FRAME_SAMPLES];
        int filled = 0;
        int consecutiveZeroReads = 0;

        while (running) {
            int read;
            try {
                read = record.read(frame, filled, MicProtocol.FRAME_SAMPLES - filled);
            } catch (Throwable t) {
                if (running) {
                    LimeLog.warning("AudioRecord read failed: " + t.getMessage());
                    callback.onCaptureError();
                }
                break;
            }
            if (!running) {
                break;
            }
            if (read < 0) {
                LimeLog.warning("AudioRecord read returned error: " + read);
                callback.onCaptureError();
                break;
            }
            if (read == 0) {
                consecutiveZeroReads++;
                if (consecutiveZeroReads >= MAX_CONSECUTIVE_ZERO_READS) {
                    LimeLog.warning("AudioRecord stalled (" + consecutiveZeroReads + " consecutive zero reads)");
                    callback.onCaptureError();
                    break;
                }
                try {
                    Thread.sleep(ZERO_READ_SLEEP_MS);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    break;
                }
                continue;
            }
            consecutiveZeroReads = 0;
            filled += read;
            if (filled == MicProtocol.FRAME_SAMPLES) {
                filled = 0;
                callback.onPcmFrame(frame, MicProtocol.FRAME_SAMPLES);
            }
        }
    }

    @Override
    public void stop() {
        Thread threadToJoin;
        AudioRecord recordToRelease;
        AcousticEchoCanceler aecToRelease;
        NoiseSuppressor nsToRelease;

        synchronized (lifecycleLock) {
            if (!running && audioRecord == null && captureThread == null) {
                return;
            }
            running = false;
            threadToJoin = captureThread;
            captureThread = null;
            recordToRelease = audioRecord;
            audioRecord = null;
            aecToRelease = aec;
            aec = null;
            nsToRelease = ns;
            ns = null;

            if (recordToRelease != null) {
                try {
                    if (recordToRelease.getRecordingState() == AudioRecord.RECORDSTATE_RECORDING) {
                        recordToRelease.stop();
                    }
                } catch (IllegalStateException ignored) {
                }
            }
        }

        if (threadToJoin != null && threadToJoin != Thread.currentThread()) {
            try {
                threadToJoin.join(STOP_JOIN_TIMEOUT_MS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }

        releaseEffects(aecToRelease, nsToRelease);
        if (recordToRelease != null) {
            try {
                recordToRelease.release();
            } catch (Throwable ignored) {
            }
        }
    }

    private static void releaseEffects(AcousticEchoCanceler aec, NoiseSuppressor ns) {
        if (aec != null) {
            try {
                aec.setEnabled(false);
            } catch (Throwable ignored) {
            }
            try {
                aec.release();
            } catch (Throwable ignored) {
            }
        }
        if (ns != null) {
            try {
                ns.setEnabled(false);
            } catch (Throwable ignored) {
            }
            try {
                ns.release();
            } catch (Throwable ignored) {
            }
        }
    }
}
