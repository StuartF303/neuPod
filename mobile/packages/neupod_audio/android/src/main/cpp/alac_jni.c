// SPDX-License-Identifier: MPL-2.0
// JNI wrapper around Apple's ALAC decoder (alac/, Apache-2.0) for AlacDecoder.kt (AlacNative). Decision 0016.
//
// One decoder per handle. A packet is decoded from a direct input buffer into a direct output buffer, as the
// decoder's packed little-endian PCM: 16-bit as 2 bytes a sample, 20-bit and 24-bit as 3 bytes (20-bit left-aligned
// in 24, the low 4 bits zero, as Apple's decoder writes it). Nothing is resampled, dithered or truncated.
#include <jni.h>
#include <stdint.h>
#include <stdlib.h>

#include "alac_dec.h"

#define EXPORT __attribute__((visibility("default")))

// Errors returned by nativeDecode (AlacNative.kt keeps the same values).
#define ERR_BAD_HANDLE (-1)
#define ERR_BUFFER (-2)
#define ERR_DATA (-3)

static void close_decoder(alac_dec_t *d) {
    if (d == NULL) {
        return;
    }
    free(d->mixU);
    free(d->mixV);
    free(d->pred); // shift shares the predictor buffer
    free(d);
}

// Returns a handle, or 0 when the cookie is not one the decoder takes (1 or 2 channels; 16, 20 or 24 bits).
EXPORT JNIEXPORT jlong JNICALL Java_net_stuartfraser_neupod_neupod_1audio_AlacNative_nativeOpen(JNIEnv *env,
                                                                                                 jclass clazz,
                                                                                                 jbyteArray cookie) {
    (void)clazz;
    if (cookie == NULL) {
        return 0;
    }
    jsize len = (*env)->GetArrayLength(env, cookie);
    if (len <= 0) {
        return 0;
    }
    jbyte *bytes = (*env)->GetByteArrayElements(env, cookie, NULL);
    if (bytes == NULL) {
        return 0;
    }
    alac_dec_t *d = calloc(1, sizeof *d);
    int32_t status = d == NULL ? -1 : alac_dec_init(d, (const uint8_t *)bytes, (uint32_t)len, malloc);
    (*env)->ReleaseByteArrayElements(env, cookie, bytes, JNI_ABORT);
    if (status != 0) {
        close_decoder(d);
        return 0;
    }
    return (jlong)(intptr_t)d;
}

// [sample rate, channels, bit depth, frame length, output bytes per frame].
EXPORT JNIEXPORT jintArray JNICALL Java_net_stuartfraser_neupod_neupod_1audio_AlacNative_nativeConfig(JNIEnv *env,
                                                                                                      jclass clazz,
                                                                                                      jlong handle) {
    (void)clazz;
    const alac_dec_t *d = (const alac_dec_t *)(intptr_t)handle;
    if (d == NULL) {
        return NULL;
    }
    jint values[5] = {
        (jint)d->cfg.sampleRate, (jint)d->cfg.numChannels, (jint)d->cfg.bitDepth, (jint)d->cfg.frameLength,
        (jint)alac_dec_out_bytes_per_frame(d),
    };
    jintArray out = (*env)->NewIntArray(env, 5);
    if (out != NULL) {
        (*env)->SetIntArrayRegion(env, out, 0, 5, values);
    }
    return out;
}

// Decodes one packet of inSize bytes. The input buffer must have readable padding past inSize (the bit reader may
// read a few bytes ahead; DecoderInputBuffer adds it). Returns the bytes of PCM written, or a negative error.
EXPORT JNIEXPORT jint JNICALL Java_net_stuartfraser_neupod_neupod_1audio_AlacNative_nativeDecode(
    JNIEnv *env, jclass clazz, jlong handle, jobject input, jint inSize, jobject output) {
    (void)clazz;
    alac_dec_t *d = (alac_dec_t *)(intptr_t)handle;
    if (d == NULL) {
        return ERR_BAD_HANDLE;
    }
    const uint8_t *in = (*env)->GetDirectBufferAddress(env, input);
    uint8_t *out = (*env)->GetDirectBufferAddress(env, output);
    jlong inCapacity = (*env)->GetDirectBufferCapacity(env, input);
    jlong outCapacity = (*env)->GetDirectBufferCapacity(env, output);
    uint32_t bytesPerFrame = alac_dec_out_bytes_per_frame(d);
    if (in == NULL || out == NULL || inSize <= 0 || inSize > inCapacity ||
        outCapacity < (jlong)d->cfg.frameLength * bytesPerFrame) {
        return ERR_BUFFER;
    }
    uint32_t frames = 0;
    if (alac_dec_decode(d, in, (uint32_t)inSize, out, &frames) != 0 || frames > d->cfg.frameLength) {
        return ERR_DATA;
    }
    return (jint)(frames * bytesPerFrame);
}

EXPORT JNIEXPORT void JNICALL Java_net_stuartfraser_neupod_neupod_1audio_AlacNative_nativeClose(JNIEnv *env,
                                                                                                jclass clazz,
                                                                                                jlong handle) {
    (void)env;
    (void)clazz;
    close_decoder((alac_dec_t *)(intptr_t)handle);
}
