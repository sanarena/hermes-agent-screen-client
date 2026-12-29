plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "dev.hermesscreens.hermes_screens"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "dev.hermesscreens.hermes_screens"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = maxOf(24, flutter.minSdkVersion)
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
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

// Compile only Flutter's selected architectures for a single-device debug run.
val rdpTargets = mapOf("android-arm" to "armeabi-v7a", "android-arm64" to "arm64-v8a", "android-x64" to "x86_64")
val rdpAbis = providers.gradleProperty("target-platform").orNull?.split(",")
    ?.map { rdpTargets.getValue(it) } ?: rdpTargets.values.toList()
val rdpRoot = rootProject.file("../native/rdp")
val rdpJni = rootProject.file("../build/rdp/android/jni")
val rdpNdk = androidComponents.sdkComponents.ndkDirectory
val rdpBridge = tasks.register<Exec>("buildRdpBridge") {
    inputs.files(fileTree(rdpRoot) { include("*.cmake", "client.c", "android.sh") })
    inputs.property("ndkVersion", android.ndkVersion!!)
    inputs.property("abis", rdpAbis)
    outputs.files(rdpAbis.map { rdpJni.resolve("$it/libscreenrobin_rdp.so") })
    commandLine("bash", rdpRoot.resolve("android.sh"), rdpNdk.get().asFile, *rdpAbis.toTypedArray())
}
android.sourceSets["main"].jniLibs.srcDir(rdpJni)
tasks.named("preBuild").configure { dependsOn(rdpBridge) }
