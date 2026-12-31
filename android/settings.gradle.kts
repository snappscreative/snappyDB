pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }
dependencyResolutionManagement { repositories { google(); mavenCentral() } }
rootProject.name = "snappydb-android"
include(":snappydb", ":snappydb-android", ":snappydb-test")
