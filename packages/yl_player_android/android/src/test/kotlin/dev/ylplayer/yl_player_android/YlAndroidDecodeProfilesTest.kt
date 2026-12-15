package dev.ylplayer.yl_player_android

import java.nio.file.Files
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlin.test.*

class YlAndroidDecodeProfilesTest {
    private val stream = YlNativeStreamInfo(
        0, YlNativeStreamKind.VIDEO, YlNativeCodec.H264, 320, 180, 24.0,
        profile = 578, bitDepth = 8, chroma = 420, fpsNumerator = 24, fpsDenominator = 1,
    )
    private val identity = YlSoftwareDecodeIdentity(
        "OPPO/CPH2065", "OPPO/CPH2065T2/OP4BDCL1:12/SP1A.210812.016/Q.202206292303:user/release-keys",
        "5452fe25d232a95e633471e9507d9f6cc92590d2e4b142a9526e5c4fbf300c3c",
    )

    private fun services(device: YlSoftwareDecodeIdentity?, threads: Int = 2) =
        YlSoftwareDecodeServices(device, YlAndroidDecodeProfiles.fallback, YlSoftwareDecodePool(), threads) {
            YlSoftwareDecodeObservation(100, 5, 0, true)
        }

    @Test fun avcAdmissionIsExactAndKeepsHardwareFirst() {
        val services = services(identity)
        assertTrue(services.isAdmitted(stream))
        assertEquals(YlNativeVideoPath.HARDWARE,
            YlNativePlaybackPlanner(services::isAdmitted) { true }.chooseVideoPath(stream))
        assertEquals(YlNativeVideoPath.SOFTWARE,
            YlNativePlaybackPlanner(services::isAdmitted) { false }.chooseVideoPath(stream))
        services.acquire(stream).use {
            assertEquals(YlSoftwareDecodeLimits(32L shl 20, 64, 1 shl 20, 1_000_000_000, 600_000_000, 1_000_000_000), it.limits)
        }
        assertFalse(services(identity, 1).isAdmitted(stream))
        for (other in listOf(null, identity.copy(model = "OPPO/other"), identity.copy(osBuild = "next"),
            identity.copy(decoderBuild = "replacement"))) {
            assertFalse(services(other).isAdmitted(stream))
        }
        for (other in listOf(stream.copy(codec = YlNativeCodec.HEVC), stream.copy(profile = 66),
            stream.copy(bitDepth = 10), stream.copy(chroma = 444), stream.copy(colorRange = 2),
            stream.copy(colorTransfer = 16), stream.copy(width = 640), stream.copy(height = 360),
            stream.copy(fpsNumerator = 30), stream.copy(fpsDenominator = 2))) {
            assertFalse(services.isAdmitted(other))
        }
    }

    @Test fun packagedAndExtractedBuildsHashOnlyTheLoadedDecoderBytes() {
        val dir = Files.createTempDirectory("yl-decoder").toFile()
        try {
            val library = System.mapLibraryName("yl_player_ffmpeg")
            val extracted = dir.resolve(library).apply { writeText("abc") }
            val hash = YlSoftwareDecodeIdentity.libraryHash(extracted.path)
            assertEquals("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", hash)
            val apk = dir.resolve("split.apk")
            val entry = "lib/arm64-v8a/$library"
            fun packageWith(other: String) {
                ZipOutputStream(apk.outputStream()).use {
                    it.putNextEntry(ZipEntry("unrelated"))
                    it.write(other.toByteArray())
                    it.putNextEntry(ZipEntry(entry))
                    it.write(extracted.readBytes())
                }
            }
            for (resource in listOf("one", "two")) {
                packageWith(resource)
                assertEquals(hash, YlSoftwareDecodeIdentity.libraryHash("$apk!/$entry"))
            }
            extracted.writeText("changed")
            packageWith("two")
            assertNotEquals(hash, YlSoftwareDecodeIdentity.libraryHash("$apk!/$entry"))
            assertFails { YlSoftwareDecodeIdentity.libraryHash("$apk!/unrelated") }
            assertFails { YlSoftwareDecodeIdentity.libraryHash("$apk!/lib/x86_64/$library") }
            assertFails { YlSoftwareDecodeIdentity.libraryHash(apk.path) }
        } finally {
            dir.deleteRecursively()
        }
    }
}
