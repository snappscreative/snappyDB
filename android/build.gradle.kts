plugins {
    kotlin("jvm") version "2.2.21" apply false
    kotlin("android") version "2.2.21" apply false
    kotlin("plugin.serialization") version "2.2.21" apply false
    id("com.android.library") version "8.13.0" apply false
}

allprojects {
    group = "com.snapps"
    version = "1.2.0"
}
