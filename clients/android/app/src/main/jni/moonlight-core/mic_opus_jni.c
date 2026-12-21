#include <jni.h>
#include <android/log.h>
#include <stdint.h>

#include <opus.h>

#define MIC_LOG_TAG "SideLanternMicOpus"

JNIEXPORT jlong JNICALL
Java_com_limelight_nvstream_jni_MoonBridge_nativeCreateMicOpusEncoder(
        JNIEnv *env, jclass clazz, jint sampleRate, jint channels, jint bitrate) {
    (void) env;
    (void) clazz;

    int err = OPUS_OK;
    OpusEncoder *enc = opus_encoder_create((opus_int32) sampleRate, (int) channels, OPUS_APPLICATION_VOIP, &err);
    if (enc == NULL || err != OPUS_OK) {
        __android_log_print(ANDROID_LOG_ERROR, MIC_LOG_TAG,
                            "opus_encoder_create failed (sr=%d, ch=%d, err=%d)",
                            (int) sampleRate, (int) channels, err);
        if (enc != NULL) {
            opus_encoder_destroy(enc);
        }
        return 0;
    }

    opus_encoder_ctl(enc, OPUS_SET_BITRATE((opus_int32) bitrate));
    opus_encoder_ctl(enc, OPUS_SET_VBR(1));
    opus_encoder_ctl(enc, OPUS_SET_VBR_CONSTRAINT(1));
    opus_encoder_ctl(enc, OPUS_SET_INBAND_FEC(1));
    opus_encoder_ctl(enc, OPUS_SET_DTX(1));
    opus_encoder_ctl(enc, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));

    return (jlong) (intptr_t) enc;
}

JNIEXPORT jint JNICALL
Java_com_limelight_nvstream_jni_MoonBridge_nativeEncodeMicOpusFrame(
        JNIEnv *env, jclass clazz, jlong handle,
        jshortArray pcm, jint pcmOffset, jint frameSamples, jbyteArray outBuffer) {
    (void) clazz;

    OpusEncoder *enc = (OpusEncoder *) (intptr_t) handle;
    if (enc == NULL || pcm == NULL || outBuffer == NULL || pcmOffset < 0 || frameSamples <= 0) {
        return OPUS_BAD_ARG;
    }

    jsize pcmLen = (*env)->GetArrayLength(env, pcm);
    jsize outLen = (*env)->GetArrayLength(env, outBuffer);
    if (outLen <= 0 || pcmOffset > pcmLen || frameSamples > (pcmLen - pcmOffset)) {
        return OPUS_BAD_ARG;
    }

    jshort *pcmPtr = (*env)->GetShortArrayElements(env, pcm, NULL);
    if (pcmPtr == NULL) {
        return OPUS_ALLOC_FAIL;
    }

    jbyte *outPtr = (*env)->GetByteArrayElements(env, outBuffer, NULL);
    if (outPtr == NULL) {
        (*env)->ReleaseShortArrayElements(env, pcm, pcmPtr, JNI_ABORT);
        return OPUS_ALLOC_FAIL;
    }

    opus_int32 encoded = opus_encode(
            enc,
            (const opus_int16 *) (pcmPtr + pcmOffset),
            (int) frameSamples,
            (unsigned char *) outPtr,
            (opus_int32) outLen);

    (*env)->ReleaseShortArrayElements(env, pcm, pcmPtr, JNI_ABORT);
    (*env)->ReleaseByteArrayElements(env, outBuffer, outPtr, encoded > 0 ? 0 : JNI_ABORT);

    return (jint) encoded;
}

JNIEXPORT void JNICALL
Java_com_limelight_nvstream_jni_MoonBridge_nativeResetMicOpusEncoder(
        JNIEnv *env, jclass clazz, jlong handle) {
    (void) env;
    (void) clazz;

    OpusEncoder *enc = (OpusEncoder *) (intptr_t) handle;
    if (enc != NULL) {
        opus_encoder_ctl(enc, OPUS_RESET_STATE);
    }
}

JNIEXPORT void JNICALL
Java_com_limelight_nvstream_jni_MoonBridge_nativeDestroyMicOpusEncoder(
        JNIEnv *env, jclass clazz, jlong handle) {
    (void) env;
    (void) clazz;

    OpusEncoder *enc = (OpusEncoder *) (intptr_t) handle;
    if (enc != NULL) {
        opus_encoder_destroy(enc);
    }
}
