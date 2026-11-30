# SPDX-License-Identifier: MPL-2.0
# libneupod_alac.so: Apple's ALAC decoder (alac/, Apache-2.0) behind a small JNI wrapper (alac_jni.c), loaded by
# AlacDecoder.kt. Built by the package's android/build.gradle.kts (externalNativeBuild). Decision 0016.
cmake_minimum_required(VERSION 3.22.1)
project(neupod_alac C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

add_library(neupod_alac SHARED
    alac_jni.c
    alac/ag_dec.c
    alac/alac_dec.c
    alac/ALACBitUtilities.c
    alac/dp_dec.c
    alac/EndianPortable.c
    alac/matrix_dec.c
)
target_include_directories(neupod_alac PRIVATE alac)
# Only the JNI entry points are exported. -O2 in every build type: the decoder runs on the playback thread.
target_compile_options(neupod_alac PRIVATE -O2 -fvisibility=hidden -Wall -Wno-unused-function -Wno-unused-variable)
# 16 KB page alignment (Google Play's requirement for Android 15+ devices); NDK r28 already defaults to it.
target_link_options(neupod_alac PRIVATE "-Wl,-z,max-page-size=16384")
