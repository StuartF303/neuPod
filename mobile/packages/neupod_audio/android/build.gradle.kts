// SPDX-License-Identifier: MPL-2.0

group = "net.stuartfraser.neupod.neupod_audio"
version = "0.1.0"

buildscript {
    val kotlinVersion = "2.4.20"
    repositories {
        google()
        mavenCentral()
    }

    dependencies {
        classpath("com.android.tools.build:gradle:9.3.1")
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:$kotlinVersion")
    }
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

plugins {
    id("com.android.library")
}

android {
    namespace = "net.stuartfraser.neupod.neupod_audio"

    compileSdk = 36
    // The NDK Flutter's Gradle plugin and AGP 9.3 both default to, for the ALAC decoder (decision 0016).
    ndkVersion = "28.2.13676358"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    // Flutter's plugin handler gives a plugin the app's build types (profile among them, made from debug) unless
    // the plugin defines them. Defined here from release, so the app's profile build gets the release DebugTools
    // (no PCM capture, no test hooks).
    buildTypes {
        create("profile") {
            initWith(getByName("release"))
        }
    }

    sourceSets {
        getByName("main") {
            java.srcDirs("src/main/kotlin")
        }
        getByName("test") {
            java.srcDirs("src/test/kotlin")
        }
        // Unit tests of the debug-only code (the PCM capture's trim): compiled with the debug build only, so the
        // release unit tests still compile without it.
        getByName("testDebug") {
            java.srcDirs("src/testDebug/kotlin")
        }
        // The PCM capture and the engine test hooks (DebugTools) are in the debug build only; release and
        // profile get the empty DebugTools, so neither is in an APK a user installs.
        getByName("debug") {
            java.srcDirs("src/debug/kotlin")
        }
        getByName("release") {
            java.srcDirs("src/release/kotlin")
        }
        getByName("profile") {
            java.srcDirs("src/release/kotlin")
        }
        // Instrumented tests (./gradlew :neupod_audio:connectedDebugAndroidTest from mobile/android) decode the
        // app's audio fixtures in place, so nothing is copied.
        getByName("androidTest") {
            java.srcDirs("src/androidTest/kotlin")
            assets.srcDirs("../../../integration_test/assets/audio")
        }
    }

    defaultConfig {
        // The app's minimum (Android 10, docs/app/ENVIRONMENT.md); Media3 itself needs 23.
        minSdk = 29
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        // Keeps AlacNative's JNI names through R8 in the app's release build.
        consumerProguardFiles("consumer-rules.pro")
        // The ABIs Flutter builds for.
        ndk {
            abiFilters += listOf("armeabi-v7a", "arm64-v8a", "x86_64")
        }
    }

    // Apple's ALAC decoder and its JNI wrapper, libneupod_alac.so (src/main/cpp, decision 0016).
    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            // AGP 9.3's default CMake; the SDK manager installs it if missing.
            version = "3.22.1"
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

// Media3 (Apache-2.0): only the player and the session. No HTTP module (media3-datasource-okhttp,
// -cronet) is added. media3-exoplayer's own DefaultHttpDataSource is linked but never reached: the
// engine builds its data sources without it (LocalDataSource.kt).
val media3Version = "1.11.1"
val coroutinesVersion = "1.11.0"

dependencies {
    implementation("androidx.media3:media3-exoplayer:$media3Version")
    implementation("androidx.media3:media3-session:$media3Version")
    // Pigeon's generated host API uses coroutines; the guava artefact awaits Media3's ListenableFutures.
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:$coroutinesVersion")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-guava:$coroutinesVersion")

    // JVM unit tests (./gradlew :neupod_audio:testDebugUnitTest from mobile/android).
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit:2.4.20")
    // Instrumented decoder tests (src/androidTest); the versions the app's own instrumentation tests use.
    androidTestImplementation("androidx.test:runner:1.3.0")
    androidTestImplementation("org.jetbrains.kotlin:kotlin-test-junit:2.4.20")
}
