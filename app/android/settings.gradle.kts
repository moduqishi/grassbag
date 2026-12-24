pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        val useCn = System.getenv("CI") != "true" && System.getenv("GITHUB_ACTIONS") != "true"
        if (useCn) {
            maven { url = uri("https://maven.aliyun.com/repository/google") }
            maven { url = uri("https://maven.aliyun.com/repository/public") }
            maven { url = uri("https://maven.aliyun.com/repository/gradle-plugin") }
        }
        google()
        if (!useCn) {
            maven { url = uri("https://maven-central.storage-download.googleapis.com/maven2/") }
        }
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "8.11.1" apply false
    id("org.jetbrains.kotlin.android") version "2.2.20" apply false
}

include(":app")

val useCnMirrorsInSettings = System.getenv("CI") != "true" && System.getenv("GITHUB_ACTIONS") != "true"
if (useCnMirrorsInSettings) {
    gradle.beforeProject {
        buildscript {
            repositories {
                maven { url = uri("https://maven.aliyun.com/repository/google") }
                maven { url = uri("https://maven.aliyun.com/repository/public") }
            }
        }
        repositories {
            maven { url = uri("https://maven.aliyun.com/repository/google") }
            maven { url = uri("https://maven.aliyun.com/repository/public") }
        }
    }
} else {
    gradle.beforeProject {
        buildscript {
            repositories {
                google()
                maven { url = uri("https://maven-central.storage-download.googleapis.com/maven2/") }
            }
        }
        repositories {
            google()
            maven { url = uri("https://maven-central.storage-download.googleapis.com/maven2/") }
        }
    }
}
