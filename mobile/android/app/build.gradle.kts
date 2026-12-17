import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "net.stuartfraser.neupod"
    // Pinned rather than taken from the Flutter Gradle plugin, so a Flutter upgrade does not move them.
    compileSdk = 36
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "net.stuartfraser.neupod"
        // Android 10 (API 29) is the minimum (docs/app/ENVIRONMENT.md, owner answer 2026-11-21).
        minSdk = 29
        targetSdk = 36
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // The integration tests run as an instrumentation test (src/androidTest), the integration_test package's
        // "Android Device Testing" route.
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    // Release signing reads an uncommitted key.properties (storeFile, storePassword, keyAlias, keyPassword):
    // the file named by NEUPOD_KEY_PROPERTIES, else android/key.properties. The keystore and the file live
    // outside the repository (~/.neupod-signing, .claude/skills/neupod-release/reference/setup.md); both names
    // are ignored by the root .gitignore. Without the file a release build is signed with the debug key, so
    // `flutter run --release` and CI work, unless NEUPOD_RELEASE_SIGNING=required (set by
    // scripts/app/release/build), when the build fails instead.
    val keyPropertiesFile = System.getenv("NEUPOD_KEY_PROPERTIES")?.takeIf { it.isNotEmpty() }?.let { file(it) }
        ?: rootProject.file("key.properties")
    val releaseSigningRequired = System.getenv("NEUPOD_RELEASE_SIGNING") == "required"
    if (keyPropertiesFile.exists()) {
        val keyProperties = Properties().apply { keyPropertiesFile.inputStream().use { load(it) } }
        val missing = listOf("storeFile", "storePassword", "keyAlias", "keyPassword")
            .filter { keyProperties.getProperty(it).isNullOrEmpty() }
        if (missing.isNotEmpty()) {
            throw GradleException("${keyPropertiesFile.path} lacks ${missing.joinToString()}")
        }
        signingConfigs.create("release") {
            storeFile = file(keyProperties.getProperty("storeFile"))
            storePassword = keyProperties.getProperty("storePassword")
            keyAlias = keyProperties.getProperty("keyAlias")
            keyPassword = keyProperties.getProperty("keyPassword")
        }
    } else if (releaseSigningRequired) {
        throw GradleException(
            "NEUPOD_RELEASE_SIGNING=required but ${keyPropertiesFile.path} does not exist: " +
                "a store build is never signed with the debug key",
        )
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // JVM unit tests (./gradlew :app:testDebugUnitTest from mobile/android); the version the audio plugin uses.
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit:2.4.20")
    // The versions the integration_test plugin itself depends on, so nothing new is downloaded.
    androidTestImplementation("androidx.test:runner:1.3.0")
    androidTestImplementation("androidx.test:rules:1.2.0")
}

// Custom mode's board pictures are placeholders until the owner supplies real ones, and a store build must not
// ship one. With NEUPOD_STORE_BUILD=1 in the environment, assembleRelease and bundleRelease first run
// tool/check_release_boards.dart and fail while any board is a placeholder. Debug and profile builds, and
// release builds without the variable (the owner's local installs), are not stopped.
val checkBoardPictures by tasks.registering(Exec::class) {
    description = "Fails a store build while a Custom mode board picture is a placeholder"
    workingDir = file("../..")
    commandLine("dart", "run", "tool/check_release_boards.dart")
}

if (System.getenv("NEUPOD_STORE_BUILD") == "1") {
    tasks.matching { it.name == "preReleaseBuild" }.configureEach {
        dependsOn(checkBoardPictures)
    }
}
