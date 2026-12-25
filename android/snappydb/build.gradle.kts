// Everything except what needs a phone, so it's tested on any computer. An app uses :snappydb-android, which brings this along
plugins {
    kotlin("jvm")
    kotlin("plugin.serialization")
}

kotlin {
    jvmToolchain(17)
}

dependencies {
    api("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.10.2")
    api("org.jetbrains.kotlinx:kotlinx-serialization-json:1.9.0")
    // The same SQLite on every phone, and in the tests
    implementation("androidx.sqlite:sqlite-bundled:2.6.0")
    testImplementation("junit:junit:4.13.2")
}
