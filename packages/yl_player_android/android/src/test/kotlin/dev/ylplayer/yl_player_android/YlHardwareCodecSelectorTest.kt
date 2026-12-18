package dev.ylplayer.yl_player_android

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class YlHardwareCodecSelectorTest {
    @Test fun `only clear platform Opus on API 36 switches to synchronous buffers`() {
        val opus = "c2.android.opus.decoder"
        assertTrue(needsSynchronousOpus(36, opus, encrypted = false))
        assertFalse(needsSynchronousOpus(36, opus, encrypted = true))
        for (api in listOf(28, 31, 35, 37)) {
            assertFalse(needsSynchronousOpus(api, opus, encrypted = false))
        }
        for (other in listOf("c2.vendor.opus.decoder", "c2.android.aac.decoder", "c2.android.avc.decoder")) {
            assertFalse(needsSynchronousOpus(36, other, encrypted = false))
        }
    }

    @Test fun `production inventory reports deduplicated video MIME families excluding software audio and encoders`() {
        fun codec(name: String, types: Array<String>, hardware: Boolean = true, encoder: Boolean = false): android.media.MediaCodecInfo = org.mockito.Mockito.mock(android.media.MediaCodecInfo::class.java).also {
            org.mockito.Mockito.`when`(it.name).thenReturn(name)
            org.mockito.Mockito.`when`(it.canonicalName).thenReturn(name)
            org.mockito.Mockito.`when`(it.supportedTypes).thenReturn(types)
            org.mockito.Mockito.`when`(it.isEncoder).thenReturn(encoder)
            org.mockito.Mockito.`when`(it.isHardwareAccelerated).thenReturn(hardware)
            org.mockito.Mockito.`when`(it.isSoftwareOnly).thenReturn(!hardware)
        }
        val inventory = arrayOf(codec("one", arrayOf("video/hevc", "video/avc", "audio/aac")), codec("alias", arrayOf("video/avc")), codec("audio", arrayOf("audio/aac")), codec("encoder", arrayOf("video/vp9"), encoder = true), codec("software", arrayOf("video/av01"), hardware = false))
        assertEquals(listOf("video/avc", "video/hevc"), YlDecoderEvidenceProvider.collect(29) { inventory }.hardwareCodecs)
        assertTrue(YlDecoderEvidenceProvider.collect(28) { inventory }.hardwareCodecs.isEmpty())
        assertTrue(YlDecoderEvidenceProvider.collect(29) { throw IllegalStateException() }.hardwareCodecs.isEmpty())
    }
    @Test fun `canonical aliases prove only consistent exact initialized codec metadata`() {
        val evidence = YlDecoderEvidenceProvider(29, listOf(YlCodecDescriptor("vendor.alias", true, false, "vendor.canonical")))
        assertEquals(dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.HARDWARE, evidence.mode("vendor.canonical"))
        assertEquals(dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.UNKNOWN, evidence.mode("vendor.unrelated"))
        val conflict = YlDecoderEvidenceProvider(29, listOf(YlCodecDescriptor("alias1", true, false, "same"), YlCodecDescriptor("alias2", false, true, "same")))
        assertEquals(dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.UNKNOWN, conflict.mode("same"))
    }
    @Test fun `strict selector accepts only API29 records and refuses name-only API28 candidates`() {
        val named = androidx.media3.exoplayer.mediacodec.MediaCodecInfo.newInstance("OMX.vendor", "video/avc", "video/avc", null, true, false, true, false, false)
        val delegate = androidx.media3.exoplayer.mediacodec.MediaCodecSelector { _, _, _ -> listOf(named) }
        val records = listOf(YlCodecDescriptor("OMX.vendor", true, false))
        val strict = dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy.HARDWARE_REQUIRED
        assertTrue(YlPolicyCodecSelector(strict, delegate, YlDecoderEvidenceProvider(28, records)).getDecoderInfos("video/avc", false, false).isEmpty())
        assertEquals(listOf(named), YlPolicyCodecSelector(strict, delegate, YlDecoderEvidenceProvider(29, records)).getDecoderInfos("video/avc", false, false))
        assertEquals(listOf(named), YlPolicyCodecSelector(strict, delegate, YlDecoderEvidenceProvider(28, records)).getDecoderInfos("audio/aac", false, false))
    }
    @Test fun `non-strict policies preserve legacy vendor order without claiming hardware evidence`() {
        val vendor = androidx.media3.exoplayer.mediacodec.MediaCodecInfo.newInstance(
            "OMX.MTK.VIDEO.DECODER.AVC", "video/avc", "video/avc", null, true, false, true, false, false)
        val softwareNames = listOf("OMX.google.h264.decoder", "c2.android.avc.decoder",
            "c2.google.avc.decoder", "OMX.qcom.video.decoder.hevcswvdec", "OMX.PV.avc.decoder")
        val software = softwareNames.map { name ->
            androidx.media3.exoplayer.mediacodec.MediaCodecInfo.newInstance(
                name, "video/avc", "video/avc", null, false, true, false, false, false)
        }
        val otherVendor = androidx.media3.exoplayer.mediacodec.MediaCodecInfo.newInstance(
            "OMX.MS.AVC.Decoder", "video/avc", "video/avc", null, true, false, true, false, false)
        val delegate = androidx.media3.exoplayer.mediacodec.MediaCodecSelector { _, _, _ ->
            listOf(otherVendor) + software + vendor
        }
        for (api in 24..28) {
            val evidence = YlDecoderEvidenceProvider(api, emptyList())
            for (policy in dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy.entries) {
                val expected = if (policy == dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy.HARDWARE_REQUIRED) emptyList() else listOf(otherVendor, vendor)
                assertEquals(expected, YlPolicyCodecSelector(policy, delegate, evidence).getDecoderInfos("video/avc", false, false), "API $api / $policy")
            }
            assertEquals(dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.UNKNOWN, evidence.mode(vendor.name))
            assertFalse(evidence.satisfiesRequired(true, vendor.name))
            val preferred = dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy.HARDWARE_PREFERRED
            assertTrue(evidence.allowsPlayback(preferred, vendor.name))
            softwareNames.forEach { assertFalse(evidence.allowsPlayback(preferred, it), it) }
        }
        // Missing metadata on a newer system must not enable the legacy exception.
        val preferred = dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy.HARDWARE_PREFERRED
        assertTrue(YlPolicyCodecSelector(preferred, delegate, YlDecoderEvidenceProvider(29, emptyList())).getDecoderInfos("video/avc", false, false).isEmpty())
    }

    @Test fun `positive evidence belongs to initialized codec and unavailable on API28 names`() {
        val records = listOf(YlCodecDescriptor("OMX.vendor", true, false), YlCodecDescriptor("software", false, true))
        assertEquals(dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.UNKNOWN, YlDecoderEvidenceProvider(28, records).mode("OMX.vendor"))
        val provider = YlDecoderEvidenceProvider(29, records)
        assertEquals(dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.HARDWARE, provider.mode("OMX.vendor"))
        assertEquals(dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.SOFTWARE, provider.mode("software"))
        assertEquals(dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.UNKNOWN, provider.mode("unrelated"))
        assertTrue(provider.satisfiesRequired(hasVideo = false, initializedName = null))
        assertFalse(provider.satisfiesRequired(hasVideo = true, initializedName = "software"))
        assertFalse(provider.satisfiesRequired(hasVideo = true, initializedName = null))
    }

    @Test
    fun `unmeasured Media3 software is never offered for video under any policy`() {
        val software = androidx.media3.exoplayer.mediacodec.MediaCodecInfo.newInstance(
            "c2.android.avc.decoder", "video/avc", "video/avc", null, false, true, false, false, false)
        val hardware = androidx.media3.exoplayer.mediacodec.MediaCodecInfo.newInstance(
            "OMX.vendor.avc.decoder", "video/avc", "video/avc", null, true, false, true, false, false)
        val delegate = androidx.media3.exoplayer.mediacodec.MediaCodecSelector { _, _, _ -> listOf(software, hardware) }
        val evidence = YlDecoderEvidenceProvider(29, listOf(
            YlCodecDescriptor(software.name, false, true), YlCodecDescriptor(hardware.name, true, false)))
        for (policy in dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy.entries) {
            val selector = YlPolicyCodecSelector(policy, delegate, evidence)
            assertEquals(listOf(hardware), selector.getDecoderInfos("video/avc", false, false))
            assertEquals(listOf(software, hardware), selector.getDecoderInfos("audio/aac", false, false))
        }
    }

    @Test fun `strict gate waits for initialized evidence and admits audio without video callback`() = kotlinx.coroutines.test.runTest {
        val gate = YlInitializedDecoderGate(dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy.HARDWARE_REQUIRED)
        val video = dev.ylplayer.yl_player_android.pigeon.AndroidTrackMessage("v", dev.ylplayer.yl_player_android.pigeon.AndroidTrackKind.VIDEO, isSelected = true)
        gate.accept(YlEngineSnapshot(status = dev.ylplayer.yl_player_android.pigeon.AndroidPlaybackStatus.READY, videoTracks = listOf(video)))
        assertFalse(gate.ready.isCompleted)
        gate.accept(YlEngineSnapshot(status = dev.ylplayer.yl_player_android.pigeon.AndroidPlaybackStatus.READY, videoTracks = listOf(video), decoderIdentity = "real-hw", decoderMode = dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.HARDWARE))
        assertTrue(gate.ready.isCompleted)
        gate.reset()
        assertFalse(gate.ready.isCompleted)
        val audio = dev.ylplayer.yl_player_android.pigeon.AndroidTrackMessage("a", dev.ylplayer.yl_player_android.pigeon.AndroidTrackKind.AUDIO, isSelected = true)
        gate.accept(YlEngineSnapshot(status = dev.ylplayer.yl_player_android.pigeon.AndroidPlaybackStatus.READY, audioTracks = listOf(audio)))
        assertTrue(gate.ready.isCompleted)
    }

    @Test
    fun `legacy software codec names are rejected`() {
        listOf(
            "OMX.google.h264.decoder",
            "c2.android.avc.decoder",
            "vendor.software.hevc.decoder",
            "vendor.sw.avc.decoder",
            "avc.decoder",
        ).forEach { assertFalse(isHardwareCodecName(it), it) }
    }

    @Test
    fun `known vendor codec names are accepted`() {
        listOf(
            "OMX.amlogic.avc.decoder.awesome",
            "OMX.MTK.VIDEO.DECODER.AVC",
            "c2.qti.avc.decoder",
            "c2.exynos.hevc.decoder",
        ).forEach { assertTrue(isHardwareCodecName(it), it) }
    }

    @Test
    fun `platform software flag wins over a vendor-looking name`() {
        assertFalse(
            shouldAcceptCodec(
                mimeType = "video/avc",
                name = "OMX.vendor.avc.decoder",
                hardwareAccelerated = true,
                softwareOnly = true,
            ),
        )
    }

    @Test
    fun `audio codecs pass through normal Media3 selection`() {
        assertTrue(
            shouldAcceptCodec(
                mimeType = "audio/mp4a-latm",
                name = "c2.android.aac.decoder",
                hardwareAccelerated = false,
                softwareOnly = true,
            ),
        )
    }

    @Test
    fun `HEVC requires an explicit accepted hardware candidate`() {
        val candidates = listOf(
            YlCodecDescriptor("c2.android.hevc.decoder", false, true),
        )
        assertFalse(hasExplicitHardwareDecoder("video/hevc", candidates))
        assertTrue(
            hasExplicitHardwareDecoder(
                "video/hevc",
                candidates + YlCodecDescriptor("OMX.amlogic.hevc.decoder", true, false), apiLevel = 29,
            ),
        )
    }

    @Test
    fun `constrained envelope is capped at 1080p30`() {
        assertEquals(
            YlVideoEnvelope(1920, 1080, 30.0),
            displayEnvelope(YlDeviceTier.CONSTRAINED, 3840, 2160, 60.0),
        )
    }

    @Test
    fun `32 bit television keeps constrained buffers without rejecting hardware supported 4K`() {
        val signals = YlDeviceSignals(1536L * 1024 * 1024, 256, false, 28)
        val tier = YlPlaybackPolicy.classifyDevice(signals)
        val profile = YlAndroidDeviceProfile(signals, tier, 1920, 1080, 60.0, isTelevision = true)
        assertEquals(YlDeviceTier.CONSTRAINED, profile.tier)
        assertEquals(YlVideoEnvelope(null, null, 60.0), profile.videoEnvelope)
        assertEquals(YlVideoEnvelope(1920, 1080, 60.0),
            profile.videoEnvelope.intersect(1920, 1080))
        assertEquals(YlVideoEnvelope(1920, 1080, 30.0),
            profile.copy(isTelevision = false).videoEnvelope)
    }

    @Test
    fun `portrait display does not reject landscape video by encoded width`() {
        val envelope = displayEnvelope(YlDeviceTier.STANDARD, 1080, 2400, 60.0)
        assertTrue(1920 <= (envelope.maxWidth ?: Int.MAX_VALUE))
        assertTrue(1080 <= (envelope.maxHeight ?: Int.MAX_VALUE))
    }

    @Test
    fun `landscape display does not reject portrait video by encoded height`() {
        val envelope = displayEnvelope(YlDeviceTier.STANDARD, 2400, 1080, 60.0)
        assertTrue(1080 <= (envelope.maxWidth ?: Int.MAX_VALUE))
        assertTrue(1920 <= (envelope.maxHeight ?: Int.MAX_VALUE))
    }

    @Test
    fun `display resolution is a viewport preference and tier limits remain hard`() {
        assertEquals(
            YlVideoEnvelope(1920, 1080, 25.0),
            displayEnvelope(YlDeviceTier.CONSTRAINED, 1280, 720, 25.0),
        )
        assertEquals(
            YlVideoEnvelope(null, null, 60.0),
            displayEnvelope(YlDeviceTier.STANDARD, 1280, 720, 60.0),
        )
        val unknown = displayEnvelope(YlDeviceTier.CAPABLE, null, null, null)
        assertNull(unknown.maxWidth)
        assertNull(unknown.maxHeight)
        assertNull(unknown.maxFrameRate)
    }

    @Test
    fun `host limits can only tighten an envelope`() {
        val constrained = displayEnvelope(YlDeviceTier.CONSTRAINED, 3840, 2160, 60.0)
        assertEquals(
            YlVideoEnvelope(1280, 720, 30.0),
            constrained.intersect(maxWidth = 1280, maxHeight = 720),
        )
    }

    private fun displayEnvelope(
        tier: YlDeviceTier,
        width: Int?,
        height: Int?,
        refreshRate: Double?,
    ): YlVideoEnvelope = YlAndroidDeviceProfile(
        signals = YlDeviceSignals(null, 256, true, 31),
        tier = tier,
        displayWidth = width,
        displayHeight = height,
        displayRefreshRate = refreshRate,
    ).videoEnvelope

}
