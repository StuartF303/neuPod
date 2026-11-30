// SPDX-License-Identifier: MPL-2.0
// JNI wrapper around Apple's ALAC decoder (alac/, Apache-2.0) for AlacDecoder.kt (AlacNative). Decision 0016.
//
// One decoder per handle. A packet is copied from a direct input buffer and decoded into a direct output buffer, as the
// decoder's packed little-endian PCM: 16-bit as 2 bytes a sample, 20-bit and 24-bit as 3 bytes (20-bit left-aligned
// in 24, the low 4 bits zero, as Apple's decoder writes it). Nothing is resampled, dithered or truncated.
#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "alac_dec.h"

#define EXPORT __attribute__((visibility("default")))

// Errors returned by nativeDecode (AlacNative.kt keeps the same values).
#define ERR_BAD_HANDLE (-1)
#define ERR_BUFFER (-2)
#define ERR_DATA (-3)

// A decoder plus the scratch buffer every packet is decoded from.
//
// Apple's bit reader does not check its bounds on every read, and a damaged packet can make it read well past the
// packet's end (the vendored sources are kept as the firmware has them, so the bound is enforced here):
// - the element loop checks only that an element *starts* inside the packet (cur < end, alac_dec.c);
// - in one element, the reads past that start are at most:
//     header: tag 3 + instance 4 + unused 12 + flags 4 + partial-frame count 32 + mixBits/mixRes 16 + per channel
//       (mode, pbFactor/numU 16 + numU <= 31 coefficients x 16) = 71 + 2 x 512 bits < 140 bytes;
//     the shift buffer skip and its later read: bytesShifted (<= 2) x 8 bits x channels x numSamples
//       (numSamples <= frameLength, checked) = 2 x channels x frameLength bytes;
//     an escape (uncompressed) frame: channels x bitDepth (<= 24) bits x numSamples = 3 x channels x frameLength bytes;
//     dyn_decomp: it stops once its bit position reaches the packet's size in bits *counted from where it starts*
//       (maxPos = byteSize x 8 from bitstream->cur, ag_dec.c), so it can read up to one packet length past its start,
//       plus one last code word (9 + 32 bits) and the zero run after it (9 + 16 bits), plus the 5 bytes read32bit
//       and getstreambits load: < inBytes + 16 bytes. A stereo element's second dyn_decomp starts only after the
//       first ended at or before the packet's end (its cur <= end check), so it too ends < 2 x inBytes + 16;
//     a data stream element skips at most 255 + 255 bytes, a fill element 15 + 255 - 1;
//     every BitBufferRead and BitBufferReadSmall loads 3 bytes from cur.
// An element starts before inBytes, so the furthest read is below, from the packet's start:
//   compressed: inBytes + 140 + 2 x channels x frameLength (shift skip) + inBytes + 16 (dyn_decomp);
//   escape:     inBytes + 140 + 3 x channels x frameLength + 3;
//   DSE or FIL: inBytes + 525;
// all below 2 x inBytes + 3 x channels x frameLength + 700. The scratch buffer is 2 x inBytes + 4 x channels x
// frameLength + 1024 bytes, zeroed past the packet, and every packet is copied into it: whatever a damaged packet says,
// the decoder reads only our memory, and zeros where the packet ends.
typedef struct {
    alac_dec_t dec;
    uint8_t *scratch;
    size_t scratchSize;
} decoder_t;

static size_t scratch_needed(const decoder_t *h, uint32_t inBytes) {
    return 2u * (size_t)inBytes + 4u * (size_t)h->dec.cfg.numChannels * h->dec.cfg.frameLength + 1024u;
}

static void close_decoder(decoder_t *h) {
    if (h == NULL) {
        return;
    }
    free(h->dec.mixU);
    free(h->dec.mixV);
    free(h->dec.pred); // shift shares the predictor buffer
    free(h->scratch);
    free(h);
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
    decoder_t *h = calloc(1, sizeof *h);
    int32_t status = h == NULL ? -1 : alac_dec_init(&h->dec, (const uint8_t *)bytes, (uint32_t)len, malloc);
    (*env)->ReleaseByteArrayElements(env, cookie, bytes, JNI_ABORT);
    if (status != 0) {
        close_decoder(h);
        return 0;
    }
    return (jlong)(intptr_t)h;
}

// [sample rate, channels, bit depth, frame length, output bytes per frame].
EXPORT JNIEXPORT jintArray JNICALL Java_net_stuartfraser_neupod_neupod_1audio_AlacNative_nativeConfig(JNIEnv *env,
                                                                                                      jclass clazz,
                                                                                                      jlong handle) {
    (void)clazz;
    const decoder_t *h = (const decoder_t *)(intptr_t)handle;
    if (h == NULL) {
        return NULL;
    }
    const alac_dec_t *d = &h->dec;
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

// Decodes one packet of inSize bytes from the direct buffer input (copied into the scratch buffer first, see
// decoder_t) into the direct buffer output, which is zeroed first: a packet that decodes fewer channels than the stream
// has (one that starts with ID_END, say; the decoder's own zero fill has no 20-bit case) leaves silence, never the
// previous packet's audio. Returns the bytes of PCM written, or a negative error.
EXPORT JNIEXPORT jint JNICALL Java_net_stuartfraser_neupod_neupod_1audio_AlacNative_nativeDecode(
    JNIEnv *env, jclass clazz, jlong handle, jobject input, jint inSize, jobject output) {
    (void)clazz;
    decoder_t *h = (decoder_t *)(intptr_t)handle;
    if (h == NULL) {
        return ERR_BAD_HANDLE;
    }
    alac_dec_t *d = &h->dec;
    const uint8_t *in = (*env)->GetDirectBufferAddress(env, input);
    uint8_t *out = (*env)->GetDirectBufferAddress(env, output);
    jlong inCapacity = (*env)->GetDirectBufferCapacity(env, input);
    jlong outCapacity = (*env)->GetDirectBufferCapacity(env, output);
    uint32_t bytesPerFrame = alac_dec_out_bytes_per_frame(d);
    size_t outBytes = (size_t)d->cfg.frameLength * bytesPerFrame;
    if (in == NULL || out == NULL || inSize <= 0 || inSize > inCapacity || outCapacity < (jlong)outBytes) {
        return ERR_BUFFER;
    }
    size_t needed = scratch_needed(h, (uint32_t)inSize);
    if (h->scratchSize < needed) {
        uint8_t *grown = realloc(h->scratch, needed);
        if (grown == NULL) {
            return ERR_BUFFER;
        }
        h->scratch = grown;
        h->scratchSize = needed;
    }
    memcpy(h->scratch, in, (size_t)inSize);
    memset(h->scratch + inSize, 0, needed - (size_t)inSize);
    memset(out, 0, outBytes);
    uint32_t frames = 0;
    if (alac_dec_decode(d, h->scratch, (uint32_t)inSize, out, &frames) != 0 || frames > d->cfg.frameLength) {
        return ERR_DATA;
    }
    return (jint)(frames * bytesPerFrame);
}

EXPORT JNIEXPORT void JNICALL Java_net_stuartfraser_neupod_neupod_1audio_AlacNative_nativeClose(JNIEnv *env,
                                                                                                jclass clazz,
                                                                                                jlong handle) {
    (void)env;
    (void)clazz;
    close_decoder((decoder_t *)(intptr_t)handle);
}
