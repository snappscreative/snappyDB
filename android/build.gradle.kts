plugins {
    kotlin("jvm") version "2.5.0" apply false
    kotlin("plugin.serialization") version "2.5.0" apply false
    id("com.android.library") version "9.5.0" apply false
}

allprojects {
    group = "com.snapps"
    version = "1.3.0"
}

group = "com.snapps.snappydb-android-root"
