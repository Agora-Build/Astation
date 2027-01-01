plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    buildFeatures { resValues = true }
    namespace = "build.agora.astation_mobile"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion
    lint { lintConfig = file("../lint.xml") }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "build.agora.astation.android"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        manifestPlaceholders["appAuthRedirectScheme"] = "build.agora.astation.android"
        resValue("string", "astation_enrollment_test_station", "")
    }

    buildTypes {
        debug {
            val station = providers.environmentVariable("ASTATION_ENROLLMENT_TEST_STATION").orNull.orEmpty()
            require(station.isEmpty() || station.matches(Regex("https://[a-z0-9.-]+(:[0-9]{1,5})?")))
            resValue("string", "astation_enrollment_test_station", station)
        }
        release {
            // Distribution signing is configured separately; never ship a debug-signed release.
        }
    }
}

val atemSdk = file("../../../build/atem-client/a9b8eab16335993564eec3bafb50afe1a2235634/atem-client-android")
check(atemSdk.resolve("README.txt").isFile) {
    "Run python3 scripts/check-atem-client-android.py --install from the repository root."
}
android.sourceSets.getByName("main") {
    java.srcDir(atemSdk.resolve("kotlin"))
    jniLibs.srcDir(atemSdk.resolve("jniLibs"))
}
android.sourceSets.getByName("test").resources.srcDirs("../../../native-remote/Tests/AstationRemoteTests/Fixtures",
    "../../../Tests/AstationTests/Fixtures")
android.sourceSets.getByName("androidTest").assets.srcDir("../../../native-remote/Tests/AstationRemoteTests/Fixtures")
android.sourceSets.getByName("androidTest").assets.srcDir(atemSdk.resolve("../test-assets"))
android.sourceSets.getByName("androidTest").assets.srcDir("src/test/resources")
dependencies {
    implementation("net.java.dev.jna:jna:5.19.1@aar")
    implementation("net.openid:appauth:0.11.1")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.squareup.moshi:moshi:1.15.2")
    implementation("com.google.crypto.tink:tink-android:1.24.0")
    implementation("com.google.zxing:core:3.5.3")
    implementation("com.journeyapps:zxing-android-embedded:4.3.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
    // The smallest set of this version that Agora names for sharing a screen.
    implementation("io.agora.rtc:full-rtc-basic:4.6.4")
    implementation("io.agora.rtc:full-screen-sharing:4.6.4")
    implementation("io.agora.rtc:screen-capture:4.6.4")
    // Signaling, with the aosl of the voice library. `rtm-sdk` is only a shell around it that has the same namespace, which
    // the build refuses, and io.agora:agora-rtm brings another aosl.
    implementation("io.agora.rtm:rtm-sdk-lite:2.3.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20250517")
    // Keep Flutter's integration_test runtime aligned with the device-test runner.
    debugImplementation("androidx.test:core:1.6.1")
    debugImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test:core:1.6.1")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
