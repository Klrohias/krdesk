plugins {
    id("com.android.application") version "9.1.1"
    id("org.jetbrains.kotlin.plugin.compose") version "2.2.10"
}

android {
    namespace = "com.klrotech.krdesk"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.klrotech.krdesk"
        minSdk = 34
        targetSdk = 36
        versionCode = 1
        versionName = "0.1.0"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    buildFeatures { compose = true }
    packaging { resources.excludes += "META-INF/versions/**" }
}

dependencies {
    implementation(project(":protocol"))
    implementation(platform("androidx.compose:compose-bom:2026.02.01"))
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.activity:activity-compose:1.8.2")
    implementation("top.yukonga.miuix.kmp:miuix-android:0.7.1") {
        exclude(group = "org.jetbrains.compose.material3")
        exclude(group = "androidx.compose.material3")
        exclude(group = "com.materialkolor")
    }
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
    implementation("tech.kwik:kwik:0.12.4")
    testImplementation("junit:junit:4.13.2")
}
