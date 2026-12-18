import com.android.build.api.artifact.SingleArtifact
import com.android.bundle.Commands.BuildApksResult
import com.android.tools.build.bundletool.androidtools.Aapt2Command
import com.android.tools.build.bundletool.commands.BuildApksCommand
import com.google.protobuf.util.JsonFormat
import java.util.zip.ZipFile

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "dev.ylplayer.consumer"
    compileSdk = 36

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "dev.ylplayer.consumer"
        minSdk = 24
        targetSdk = 36
        versionCode = 1
        versionName = "1.0"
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

// Exercise the device splits produced from the bundle without signing or installing them.
androidComponents.onVariants(androidComponents.selector().withBuildType("release")) { variant ->
    val bundle = variant.artifacts.get(SingleArtifact.BUNDLE)
    val aapt2 = androidComponents.sdkComponents.aapt2.flatMap { it.executable }
    val splits = layout.buildDirectory.file("outputs/bundle/release/consumer.apks")
    val toc = layout.buildDirectory.file("outputs/bundle/release/toc.json")
    tasks.register("buildReleaseSplits") {
        inputs.file(bundle)
        inputs.file(aapt2)
        outputs.file(splits)
        outputs.file(toc)
        doLast {
            BuildApksCommand.builder()
                .setBundlePath(bundle.get().asFile.toPath())
                .setOutputFile(splits.get().asFile.toPath())
                .setOverwriteOutput(true)
                .setAapt2Command(Aapt2Command.createFromExecutablePath(aapt2.get().asFile.toPath()))
                .build()
                .execute()
            // Use bundletool's targeting metadata, not filename suffixes, to group splits.
            ZipFile(splits.get().asFile).use { archive ->
                val result = archive.getInputStream(archive.getEntry("toc.pb")).use {
                    BuildApksResult.parseFrom(it)
                }
                toc.get().asFile.writeText(JsonFormat.printer().print(result))
            }
        }
    }
}
