# SPDX-License-Identifier: MPL-2.0
# Applied to the app that uses this plugin. The JNI functions in src/main/cpp/alac_jni.c are found by the class's and
# methods' names, so R8 must not rename them.
-keepclasseswithmembernames,includedescriptorclasses class net.stuartfraser.neupod.neupod_audio.AlacNative {
    native <methods>;
}
