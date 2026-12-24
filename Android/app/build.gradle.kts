plugins { id("com.android.application"); id("org.jetbrains.kotlin.android") }
android {
    namespace = "com.macmirroring.android"
    compileSdk = 36
    defaultConfig { applicationId = "com.macmirroring.app"; minSdk = 30; targetSdk = 36; versionCode = 5; versionName = "0.1" }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
    kotlinOptions { jvmTarget = "17" }
    packaging { resources.merges += setOf("META-INF/LICENSE.md", "META-INF/NOTICE.md"); resources.excludes += setOf("META-INF/versions/**/OSGI-INF/MANIFEST.MF", "META-INF/*.SF", "META-INF/*.RSA", "META-INF/*.DSA") }
    buildTypes { release { isMinifyEnabled = false } }
}
dependencies {
    implementation("androidx.core:core:1.16.0")
    implementation("androidx.window:window-java:1.2.0")
    implementation("com.journeyapps:zxing-android-embedded:4.3.0")
    implementation("com.google.zxing:core:3.5.4")
    implementation("org.bouncycastle:bctls-jdk18on:1.87")
    implementation("org.bouncycastle:bcprov-jdk18on:1.87")
    implementation("org.bouncycastle:bcutil-jdk18on:1.87")
    testImplementation("junit:junit:4.13.2")
}
