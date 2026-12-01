# SPDX-License-Identifier: MPL-2.0
# Applied to the app that uses this plugin. The JNI functions in src/main/cpp/alac_jni.c are found by the class's and
# methods' names, so R8 must not rename them.
-keepclasseswithmembernames,includedescriptorclasses class net.stuartfraser.neupod.neupod_audio.AlacNative {
    native <methods>;
}

# NeupodPlayer wraps each Player.Listener in a java.lang.reflect.Proxy that gives
# onAvailableCommandsChanged the engine's own command set. It finds that method by its parameter type, and this keeps
# its name too, so a release build's listener can never silently lose the override (a car's or a watch's Next on the
# last entry would be refused by the session).
-keepclassmembernames interface androidx.media3.common.Player$Listener {
    void onAvailableCommandsChanged(androidx.media3.common.Player$Commands);
}
