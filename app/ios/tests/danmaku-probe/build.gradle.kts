plugins {
    kotlin("multiplatform") version "2.5.0"
    kotlin("plugin.compose") version "2.5.0"
}

kotlin {
    iosArm64 {
        binaries.framework {
            baseName = "DanmakuProbeUI"
            isStatic = true
        }
    }

    sourceSets.iosArm64Main {
        kotlin.srcDir("src/iosMain/kotlin")
        dependencies {
            implementation("org.jetbrains.compose.foundation:foundation:1.13.0")
        }
    }
}
