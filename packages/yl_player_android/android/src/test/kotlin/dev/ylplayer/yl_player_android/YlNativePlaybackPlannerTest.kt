package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy
import kotlin.test.assertTrue
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull

class YlNativePlaybackPlannerTest {
    @Test fun av1FallbackRequiresTheQualifiedSdrConfigurationAndPermissivePolicy() {
        val av1 = YlNativeStreamInfo(0, YlNativeStreamKind.VIDEO, YlNativeCodec.AV1,
            320, 180, 24.0, profile = -99, fpsNumerator = 24, fpsDenominator = 1,
            codecConfig = byteArrayOf(0x81.toByte(), 0, 12, 0))
        assertTrue(YlPlatformAv1.accepts(av1, AndroidDecoderPolicy.SYSTEM_DEFAULT))
        assertTrue(YlPlatformAv1.accepts(av1, AndroidDecoderPolicy.HARDWARE_PREFERRED))
        assertFalse(YlPlatformAv1.accepts(av1, AndroidDecoderPolicy.HARDWARE_REQUIRED))
        val planner = YlNativePlaybackPlanner(admittedPlatformAv1 = {
            YlPlatformAv1.accepts(it, AndroidDecoderPolicy.SYSTEM_DEFAULT)
        }) { false }
        assertEquals(YlNativeVideoPath.PLATFORM_AV1, planner.chooseVideoPath(av1))
        assertEquals(YlNativeVideoPath.UNSUPPORTED, YlNativePlaybackPlanner { true }.chooseVideoPath(av1))
        assertEquals(YlNativeVideoPath.UNSUPPORTED, planner.chooseVideoPath(av1.copy(bitDepth = 10)))
        for (invalid in listOf(av1.copy(width = 640), av1.copy(height = 360),
            av1.copy(fpsNumerator = 60), av1.copy(fpsDenominator = 0), av1.copy(profile = 2),
            av1.copy(codec = YlNativeCodec.DOLBY_VISION), av1.copy(colorTransfer = 16),
            av1.copy(bitDepth = 10), av1.copy(chroma = 444), av1.copy(codecConfig = byteArrayOf()),
            av1.copy(codecConfig = byteArrayOf(0x81.toByte(), 0, 0x4c, 0)))) {
            assertFalse(YlPlatformAv1.accepts(invalid, AndroidDecoderPolicy.SYSTEM_DEFAULT))
        }
    }

    @Test fun av1SdAndHdRequireMeasuredDimensionsRateLevelAndSdrMetadata() {
        val profiles = listOf(
            Triple(640, 360, 30), Triple(854, 480, 30),
            Triple(1280, 720, 24), Triple(1280, 720, 25), Triple(1280, 720, 30),
            Triple(1920, 1080, 24), Triple(1920, 1080, 25), Triple(1920, 1080, 30),
        )
        for ((width, height, fps) in profiles) {
            val (level, color) = when (height) {
                360 -> 1 to 6
                480 -> 4 to 6
                720 -> 5 to 1
                else -> 8 to 1
            }
            val stream = YlNativeStreamInfo(0, YlNativeStreamKind.VIDEO, YlNativeCodec.AV1,
                width, height, fps.toDouble(), fpsNumerator = fps, fpsDenominator = 1, colorTransfer = color,
                colorSpace = color, colorRange = 1, codecConfig = byteArrayOf(0x81.toByte(), level.toByte(), 12, 0))
            fun accepts(s: YlNativeStreamInfo) = YlPlatformAv1.accepts(s, AndroidDecoderPolicy.SYSTEM_DEFAULT)
            assertTrue(accepts(stream))
            assertTrue(YlPlatformAv1.accepts(stream, AndroidDecoderPolicy.HARDWARE_PREFERRED))
            assertFalse(accepts(stream.copy(codecConfig = byteArrayOf(0x81.toByte(), 0, 12, 0))))
            assertFalse(accepts(stream.copy(width = width - 1)))
            assertFalse(accepts(stream.copy(kind = YlNativeStreamKind.AUDIO)))
            assertFalse(accepts(stream.copy(colorTransfer = 2)))
            assertFalse(accepts(stream.copy(colorTransfer = 18)))
            assertFalse(accepts(stream.copy(colorRange = 0)))
            assertFalse(accepts(stream.copy(colorRange = 2)))
            val other = if (color == 1) 6 else 1
            assertFalse(accepts(stream.copy(colorSpace = other)))
            assertFalse(accepts(stream.copy(colorTransfer = other)))
            assertEquals(height == 360 || height == 480, accepts(stream.copy(colorSpace = other, colorTransfer = other)))
            assertFalse(YlPlatformAv1.needsRgbConversion(stream))
            if (height == 1080 && fps == 30) assertEquals(33_333L, YlPlatformAv1.pressureFrameUs(stream))
            else assertNull(YlPlatformAv1.pressureFrameUs(stream))
            assertFalse(accepts(stream.copy(colorSpace = 9)))
            for (rate in listOf(26, 29, 31, 60)) {
                assertFalse(accepts(stream.copy(frameRate = rate.toDouble(), fpsNumerator = rate)))
            }
            assertFalse(accepts(stream.copy(fpsNumerator = fps * 2, fpsDenominator = 2)))
            assertFalse(accepts(stream.copy(frameRate = 60.0)))
            assertFalse(accepts(stream.copy(bitDepth = 10)))
            assertFalse(YlPlatformAv1.accepts(stream, AndroidDecoderPolicy.HARDWARE_REQUIRED))
        }
    }

    @Test fun av1SdBt709StillRequiresTheMeasuredLevelRangeAndPolicy() {
        for ((width, height, level) in listOf(Triple(640, 360, 1), Triple(854, 480, 4))) {
            val sd = YlNativeStreamInfo(0, YlNativeStreamKind.VIDEO, YlNativeCodec.AV1,
                width, height, 24.0, fpsNumerator = 24, fpsDenominator = 1,
                colorSpace = 1, colorTransfer = 1, colorRange = 1,
                codecConfig = byteArrayOf(0x81.toByte(), level.toByte(), 12, 0))
            fun accepts(s: YlNativeStreamInfo) = YlPlatformAv1.accepts(s, AndroidDecoderPolicy.SYSTEM_DEFAULT)
            val thirty = sd.copy(frameRate = 30.0, fpsNumerator = 30)
            assertTrue(accepts(thirty))
            assertTrue(YlPlatformAv1.needsNativeSurface(thirty))
            assertFalse(YlPlatformAv1.needsNativeSurface(sd))
            assertFalse(YlPlatformAv1.needsNativeSurface(thirty.copy(colorSpace = 6, colorTransfer = 6)))
            assertFalse(accepts(thirty.copy(colorSpace = 6)))
            assertFalse(accepts(thirty.copy(colorTransfer = 6)))
            assertFalse(accepts(thirty.copy(colorRange = 2)))
            assertFalse(YlPlatformAv1.accepts(thirty, AndroidDecoderPolicy.HARDWARE_REQUIRED))
            assertEquals(33_333L, YlPlatformAv1.pressureFrameUs(thirty))
            assertFalse(accepts(sd.copy(colorSpace = 6, colorTransfer = 6)))
            assertFalse(accepts(sd.copy(colorSpace = 6)))
            assertFalse(accepts(sd.copy(colorTransfer = 6)))
            assertFalse(accepts(sd.copy(fpsNumerator = 48, fpsDenominator = 2)))
            assertTrue(accepts(sd))
            assertTrue(YlPlatformAv1.needsRgbConversion(sd))
            assertEquals(41_666L, YlPlatformAv1.pressureFrameUs(sd))
            assertNull(YlPlatformAv1.pressureFrameUs(sd.copy(colorSpace = 6, colorTransfer = 6)))
            assertTrue(width * height * 3 / 2 <= YlPlatformAv1.MAX_PACKET)
            assertTrue(YlPlatformAv1.accepts(sd, AndroidDecoderPolicy.HARDWARE_PREFERRED))
            assertFalse(YlPlatformAv1.accepts(sd, AndroidDecoderPolicy.HARDWARE_REQUIRED))
            assertFalse(accepts(sd.copy(colorRange = 2)))
            assertFalse(accepts(sd.copy(colorRange = 0)))
            assertFalse(accepts(sd.copy(colorSpace = 2, colorTransfer = 2)))
            assertFalse(accepts(sd.copy(colorSpace = 9, colorTransfer = 16)))
            assertFalse(accepts(sd.copy(bitDepth = 10)))
            assertFalse(accepts(sd.copy(codecConfig = byteArrayOf(0x81.toByte(), 5, 12, 0))))
        }
    }

    @Test fun av1SdRejectsUnmeasuredSizesAndRates() {
        for ((width, height) in listOf(640 to 360, 854 to 480)) {
            assertNull(YlAndroidDecodeProfiles.av1Level(width, height + 2, 30, 1))
            assertNull(YlAndroidDecodeProfiles.av1Level(width - 2, height, 30, 1))
            assertNull(YlAndroidDecodeProfiles.av1Level(width, height, 30000, 1001))
            for (fps in listOf(25, 50, 60)) {
                assertNull(YlAndroidDecodeProfiles.av1Level(width, height, fps, 1))
            }
        }
    }

    @Test fun av1FractionalRateRequiresExactMeasuredRatioAndHdSdr() {
        checkFractionalAv1(1280, 720, 24000, 5)
        checkFractionalAv1(1280, 720, 30000, 5)
        checkFractionalAv1(1920, 1080, 24000, 8)
        checkFractionalAv1(1920, 1080, 30000, 8)
    }

    @Test fun av1UnmeasuredFractionalProfilesRemainRejected() {
        assertNull(YlAndroidDecodeProfiles.av1Level(1920, 1080, 60000, 1001))
        assertNull(YlAndroidDecodeProfiles.av1Level(320, 180, 24000, 1001))
        assertNull(YlAndroidDecodeProfiles.av1Level(1280, 720, 60000, 1001))
        assertNull(YlAndroidDecodeProfiles.av1Level(1280, 720, 30000, 1000))
    }

    private fun checkFractionalAv1(width: Int, height: Int, numerator: Int, level: Int) {
        val stream = YlNativeStreamInfo(0, YlNativeStreamKind.VIDEO, YlNativeCodec.AV1,
            width, height, numerator.toDouble() / 1001, fpsNumerator = numerator, fpsDenominator = 1001,
            colorTransfer = 1, colorSpace = 1, colorRange = 1,
            codecConfig = byteArrayOf(0x81.toByte(), level.toByte(), 12, 0))
        fun accepts(s: YlNativeStreamInfo) = YlPlatformAv1.accepts(s, AndroidDecoderPolicy.SYSTEM_DEFAULT)
        assertTrue(accepts(stream))
        assertTrue(YlPlatformAv1.accepts(stream, AndroidDecoderPolicy.HARDWARE_PREFERRED))
        assertFalse(YlPlatformAv1.accepts(stream, AndroidDecoderPolicy.HARDWARE_REQUIRED))
        assertFalse(accepts(stream.copy(width = width - 1)))
        assertFalse(accepts(stream.copy(height = height - 1)))
        val wrongLevel: Byte = if (level == 5) 8 else 5
        assertFalse(accepts(stream.copy(codecConfig = byteArrayOf(0x81.toByte(), wrongLevel, 12, 0))))
        assertFalse(accepts(stream.copy(colorTransfer = 16)))
        assertFalse(accepts(stream.copy(bitDepth = 10)))
        assertFalse(accepts(stream.copy(frameRate = numerator / 1000.0)))
        assertFalse(accepts(stream.copy(frameRate = 23.976, fpsNumerator = 2997, fpsDenominator = 125)))
        assertFalse(accepts(stream.copy(frameRate = 29.97, fpsNumerator = 2997, fpsDenominator = 100)))
        assertFalse(accepts(stream.copy(fpsNumerator = numerator * 2, fpsDenominator = 2002)))
        assertFalse(accepts(stream.copy(frameRate = numerator / 1000.0, fpsDenominator = 1000)))
        assertFalse(accepts(stream.copy(fpsDenominator = 0)))
    }

    @Test fun av1PressureDelayChargesWorkAndNeverAddsCatchUpDebt() {
        assertEquals(16L, YlPlatformAv1.pressureDelayMs(33_366L, null, 0L))
        assertEquals(33L, YlPlatformAv1.pressureDelayMs(33_366L, 0L, 0L))
        assertEquals(24L, YlPlatformAv1.pressureDelayMs(33_366L, 1_000_000L, 10_000_000L))
        assertEquals(0L, YlPlatformAv1.pressureDelayMs(33_333L, 0L, 33_333_000L))
        assertEquals(0L, YlPlatformAv1.pressureDelayMs(33_366L, 0L, 200_000_000L))
    }

    @Test fun av1PressureRestoresDecoderInputLeadWithoutSpendingNetworkBackoff() {
        val frame = 33_366L
        fun waitMs(lead: Long?, elapsedMs: Long = 5L) =
            YlPlatformAv1.pressureDelayMs(frame, 0L, elapsedMs * 1_000_000L, lead)
        assertEquals(28L, waitMs(null))
        assertEquals(28L, waitMs(-1L)) // Preroll before the audio origin.
        assertEquals(28L, waitMs(frame * 6 + 1))
        assertEquals(24L, waitMs(frame * 6))
        assertEquals(24L, waitMs(frame * 4))
        assertEquals(20L, waitMs(frame * 4 - 1))
        assertEquals(20L, waitMs(73_333L))
        assertEquals(20L, waitMs(0L))
        assertEquals(0L, waitMs(0L, 32L))
        assertEquals(16L, YlPlatformAv1.pressureDelayMs(frame, null, 0L, 0L))
    }

    @Test fun av1NetworkBackoffUsesCurrentWindowAndKeepsTheHardLimit() {
        val limits = YlSoftwareDecodeLimits(100, 2, 50, 5_000_000_000L, 3_000_000_000L, 100)
        val budget = YlSoftwareDecodeBudget(limits, YlSoftwareDecodePool())
        fun sample(ms: Long, cpuMs: Long): Long {
            budget.observe { YlSoftwareDecodeObservation(ms * 1_000_000, cpuMs * 1_000_000, 0, true) }
            return YlPlatformAv1.networkBackoffMs(budget.pressureHeadroomNs)
        }
        assertEquals(0L, sample(0, 0))
        assertEquals(0L, sample(4000, 2640))
        assertTrue(budget.cpuPressure)
        assertEquals(1L, sample(4100, 2656))
        assertEquals(10L, sample(4300, 2800))
        assertEquals(22L, sample(4900, 3000))
        assertEquals(0L, sample(9000, 3040))
        assertFailsWith<YlBoundaryException> { sample(13_000, 6041) }
        budget.close()
    }

    @Test fun av1ClockInterpolatesAtMostOneFrameAtTheActualRate() {
        val stream = YlNativeStreamInfo(0, YlNativeStreamKind.VIDEO, YlNativeCodec.AV1,
            1920, 1080, 24000.0 / 1001, fpsNumerator = 24000, fpsDenominator = 1001)
        val clock = YlVideoPresentationClock(YlPlatformAv1.frameDurationUs(stream))
        clock.dueUs(0, 0, 1.0, false)
        clock.dueUs(40_000, 40_000_000, 1.0, false)
        assertEquals(81_708L, clock.dueUs(40_000, 90_000_000, 1.0, false))
        assertEquals(33_366L, YlPlatformAv1.frameDurationUs(stream.copy(
            width = 1280, height = 720, frameRate = 30000.0 / 1001, fpsNumerator = 30000)))
        for (rate in listOf(24, 25, 30)) {
            val integer = stream.copy(frameRate = rate.toDouble(), fpsNumerator = rate, fpsDenominator = 1)
            assertEquals(1_000_000L / rate, YlPlatformAv1.frameDurationUs(integer))
        }
    }

    private val h264 = YlNativeStreamInfo(0, YlNativeStreamKind.VIDEO, YlNativeCodec.H264, 1280, 720, 30.0)
    private val hevcMain10 = YlNativeStreamInfo(0, YlNativeStreamKind.VIDEO, YlNativeCodec.HEVC, 1280, 720, 30.0, profile = 2)

    @Test
    fun `Dolby stream cannot enter the FFmpeg base layer path`() {
        val planner = YlNativePlaybackPlanner(admittedSoftware = { true }) { true }
        val failure = assertFailsWith<YlBoundaryException> {
            planner.chooseVideoPath(hevcMain10.copy(codec = YlNativeCodec.DOLBY_VISION))
        }
        assertEquals(YlFailureKind.DOLBY_VISION_UNSUPPORTED, failure.kind)
        assertFalse(YlFallbackRoutingPolicy.shouldFallback(failure.kind, false))
    }

    @Test
    fun `unmeasured software is not admitted by the historical resolution envelope`() {
        assertEquals(YlNativeVideoPath.UNSUPPORTED, YlNativePlaybackPlanner { false }.chooseVideoPath(h264))
    }

    @Test
    fun `unknown fps never enters software decoding`() {
        assertEquals(YlNativeVideoPath.UNSUPPORTED,
            YlNativePlaybackPlanner { false }.chooseVideoPath(h264.copy(frameRate = 0.0)))
    }

    @Test
    fun `uses hardware after FFmpeg demux when codec configuration is supported`() {
        val planner = YlNativePlaybackPlanner { true }

        assertEquals(YlNativeVideoPath.HARDWARE, planner.chooseVideoPath(h264))
    }

    @Test
    fun `uses software for unsupported h264 or hevc configuration within bounded envelope`() {
        val planner = YlNativePlaybackPlanner(admittedSoftware = { true }) { false }

        assertEquals(YlNativeVideoPath.SOFTWARE, planner.chooseVideoPath(hevcMain10))
    }

    @Test
    fun `uses software for 1080p HEVC when device decoders reject its profile level`() {
        val planner = YlNativePlaybackPlanner(admittedSoftware = { true }) { false }

        assertEquals(
            YlNativeVideoPath.SOFTWARE,
            planner.chooseVideoPath(
                hevcMain10.copy(width = 1920, height = 1080, profile = 1, level = 186),
            ),
        )
    }

    @Test
    fun `rejects software video above 1080p or 30fps`() {
        val planner = YlNativePlaybackPlanner(admittedSoftware = { true }) { false }

        assertEquals(
            YlNativeVideoPath.UNSUPPORTED,
            planner.chooseVideoPath(hevcMain10.copy(width = 2560, height = 1440)),
        )
        assertEquals(
            YlNativeVideoPath.UNSUPPORTED,
            planner.chooseVideoPath(hevcMain10.copy(frameRate = 60.0)),
        )
    }

    @Test
    fun `rejects software codecs outside approved h264 and hevc scope`() {
        val planner = YlNativePlaybackPlanner(admittedSoftware = { true }) { false }

        assertEquals(
            YlNativeVideoPath.UNSUPPORTED,
            planner.chooseVideoPath(h264.copy(codec = YlNativeCodec.VP9)),
        )
    }

    @Test
    fun `main10 level 62 remains software when hardware configuration probe rejects its level`() {
        val planner = YlNativePlaybackPlanner(admittedSoftware = { true }) { stream -> stream.level < 186 }

        assertEquals(
            YlNativeVideoPath.SOFTWARE,
            planner.chooseVideoPath(hevcMain10.copy(level = 186)),
        )
    }

    @Test
    fun `full video queue waits for presentation time instead of rendering a burst`() {
        assertEquals(
            YlVideoPacingAction.WAIT,
            YlVideoPacingPolicy.action(
                presentationTimeUs = 1_500_000,
                clockUs = 1_000_000,
            ),
        )
        assertEquals(
            YlVideoPacingAction.PRESENT,
            YlVideoPacingPolicy.action(
                presentationTimeUs = 1_010_000,
                clockUs = 1_000_000,
            ),
        )
    }

    @Test fun softwareTailUsesLastPresentationTimeOnlyOnce() {
        val seek = YlSoftwareSeekTail(3_999_000)
        val last = YlNativePacket(0, byteArrayOf(), 3_981_356, 3_900_000, 41_667, false)
        seek.observe(last)
        seek.observe(last.copy(presentationTimeUs = 3_939_689))
        assertFalse(seek.readingVideoOnly)
        assertEquals(last.presentationTimeUs, seek.takeAtEnd(presented = false, pending = 0))
        assertTrue(seek.readingVideoOnly)
        seek.observe(last)
        assertNull(seek.takeAtEnd(presented = false, pending = 0))
    }

    @Test fun softwareTailDoesNotReplaceDelayedOutputOrBridgeGaps() {
        fun candidate(pts: Long, duration: Long = 41_667, pending: Int = 0, presented: Boolean = false): Long? {
            val seek = YlSoftwareSeekTail(1_000_000)
            seek.observe(YlNativePacket(0, byteArrayOf(), pts, 900_000, duration, false))
            return seek.takeAtEnd(presented, pending)
        }
        assertNull(candidate(980_000, pending = 1))
        assertNull(candidate(980_000, presented = true))
        assertNull(candidate(980_000, duration = 0))
        assertNull(candidate(Long.MIN_VALUE))
        assertNull(candidate(1_000_000))
        assertNull(candidate(1_020_000))
        assertNull(candidate(958_332))
        assertEquals(958_333L, candidate(958_333))
    }

    @Test
    fun `software video pacing uses decoded frame time instead of reordered packet time`() {
        val rendered = mutableListOf<Long>()
        val frames = YlSoftwareVideoFrames(
            decodeFrameTimestamps = { longArrayOf(56_000) },
            renderNextFrame = {
                rendered += it
                true
            },
        )

        frames.decode(
            YlNativePacket(
                streamIndex = 0,
                data = byteArrayOf(1),
                presentationTimeUs = 156_000,
                decodeTimeUs = 56_000,
                durationUs = 33_000,
                keyFrame = false,
            ),
        )
        frames.renderDue(clockUs = 100_000)

        assertEquals(listOf(56_000L), rendered)
    }

    @Test
    fun `normal speed does not install muting playback parameters`() {
        assertEquals(
            false,
            YlAudioPlaybackRatePolicy.shouldApply(speed = 1f, parametersWereApplied = false),
        )
        assertEquals(
            true,
            YlAudioPlaybackRatePolicy.shouldApply(speed = 1.25f, parametersWereApplied = false),
        )
        assertEquals(
            true,
            YlAudioPlaybackRatePolicy.shouldApply(speed = 1f, parametersWereApplied = true),
        )
    }

    @Test
    fun `non blocking pcm write retains partial data for a later scheduler turn`() {
        val calls = mutableListOf<Pair<Int, Int>>()
        val pending = YlPendingPcmWrite()
        pending.enqueue(byteArrayOf(1, 2, 3, 4))

        val blockedBytes = pending.writeAvailable { _, offset, length ->
            calls += offset to length
            0
        }
        val partialBytes = pending.writeAvailable { _, offset, length ->
            calls += offset to length
            2
        }
        val completedBytes = pending.writeAvailable { _, offset, length ->
            calls += offset to length
            length
        }

        assertEquals(0, blockedBytes)
        assertEquals(2, partialBytes)
        assertEquals(2, completedBytes)
        assertEquals(listOf(0 to 4, 0 to 4, 2 to 2), calls)
        assertFalse(pending.hasData)
    }

    @Test
    fun `pcm flush discards bytes that were not accepted by audio track`() {
        val pending = YlPendingPcmWrite()
        pending.enqueue(byteArrayOf(1, 2, 3))
        pending.writeAvailable { _, _, _ -> 1 }

        pending.clear()

        assertFalse(pending.hasData)
    }

    @Test
    fun `queued PCM cannot advance the clock before AudioTrack starts consuming it`() {
        // The A2DP mixer can keep a full half-second queue at head zero.
        for (origin in listOf(0L, 8_000_000L)) {
            assertEquals(origin, YlAudioClockEstimator.positionUs(
                firstPresentationUs = origin, sampleRate = 48_000,
                hardwareFramePosition = 0L, hardwareTimestampNs = 1_000_000_000L,
                nowNs = 1_420_000_000L, speed = 1.0, writtenFrames = 24_000L,
            ))
        }
    }

    @Test
    fun `audio clock interpolates between coarse hardware timestamps`() {
        assertEquals(
            115_000L,
            YlAudioClockEstimator.positionUs(
                firstPresentationUs = 0,
                sampleRate = 48_000,
                hardwareFramePosition = 4_800,
                hardwareTimestampNs = 1_000_000_000,
                nowNs = 1_015_000_000,
                speed = 1.0,
                writtenFrames = 24_000,
            ),
        )
    }

    @Test
    fun `audio clock interpolation never advances beyond written pcm`() {
        assertEquals(
            500_000L,
            YlAudioClockEstimator.positionUs(
                firstPresentationUs = 0,
                sampleRate = 48_000,
                hardwareFramePosition = 23_900,
                hardwareTimestampNs = 1_000_000_000,
                nowNs = 1_100_000_000,
                speed = 1.0,
                writtenFrames = 24_000,
            ),
        )
    }

    @Test fun `queued software pictures at EOF advance only on presentation after PCM drains`() {
        val clock = YlVideoPresentationClock(0)
        val frames = YlSoftwareVideoFrames(
            decodeFrameTimestamps = { longArrayOf() },
            finishDecoding = { longArrayOf(4_100_000, 4_200_000) },
            renderNextFrame = { pts -> clock.presented(pts); true },
        )
        frames.finish()
        val head = 4_032_000L
        assertEquals(0, frames.renderDue(clock.dueUs(head, 0, 1.0, true)))
        val due = clock.dueUs(head, 70_000_000, 1.0, true)
        assertEquals(head, clock.positionUs(head))
        assertEquals(1, frames.renderDue(due))
        assertEquals(4_100_000L, clock.positionUs(head))
        clock.reanchor()
        assertEquals(0, frames.renderDue(clock.dueUs(head, 1_070_000_000, 2.0, true)))
        assertEquals(1, frames.renderDue(clock.dueUs(head, 1_120_000_000, 2.0, true)))
        assertEquals(4_200_000L, clock.positionUs(head))
        clock.reset()
        assertEquals(2_000_000L, clock.positionUs(2_000_000))
    }

    @Test fun `AV1 interpolation starts on real consumption and stops after one frame`() {
        val clock = YlVideoPresentationClock(33_333)
        assertEquals(0L, clock.dueUs(0, 0, 1.0, false))
        assertEquals(0L, clock.dueUs(0, 500_000_000, 1.0, false))
        assertEquals(42_000L, clock.dueUs(42_000, 542_000_000, 1.0, false))
        assertEquals(62_000L, clock.dueUs(42_000, 562_000_000, 1.0, false))
        assertEquals(75_333L, clock.dueUs(42_000, 942_000_000, 1.0, false))
        assertEquals(85_000L, clock.dueUs(85_000, 985_000_000, 1.0, false))
        assertEquals(105_000L, clock.dueUs(85_000, 995_000_000, 2.0, false))
        clock.reset()
        assertEquals(10_000L, clock.dueUs(10_000, 2_000_000_000, 1.0, false))
        assertEquals(10_000L, clock.dueUs(10_000, 2_050_000_000, 1.0, false))
    }

    @Test fun `AV1 video tail advances only from the time audio drained and resets on seek`() {
        val clock = YlVideoPresentationClock(41_666)
        clock.dueUs(950_000, 0, 1.0, false)
        assertEquals(950_000L, clock.dueUs(950_000, 1_000_000_000, 1.0, true))
        assertEquals(1_250_000L, clock.dueUs(950_000, 1_300_000_000, 1.0, true))
        clock.reset()
        assertEquals(100_000L, clock.dueUs(100_000, 2_000_000_000, 1.0, false))
    }

    @Test fun `AV1 public tail follows submitted frames and preserves the last frame across pause and rate changes`() {
        val clock = YlVideoPresentationClock(33_333)
        val head = 5_006_500L
        clock.dueUs(head, 0, 1.0, false)
        clock.presented(5_033_000)
        assertEquals(head, clock.positionUs(head))
        clock.dueUs(head, 50_000_000, 1.0, true)
        clock.dueUs(head, 2_050_000_000, 1.0, true)
        assertEquals(head, clock.positionUs(head))
        clock.presented(7_000_000)
        assertEquals(7_000_000L, clock.positionUs(head))
        clock.reanchor()
        assertEquals(7_000_000L, clock.positionUs(head))
        assertEquals(7_000_000L, clock.dueUs(head, 12_000_000_000, 1.0, true))
        assertEquals(7_100_000L, clock.dueUs(head, 12_100_000_000, 1.0, true))
        clock.presented(7_100_000)
        clock.reanchor()
        assertEquals(7_100_000L, clock.dueUs(head, 12_100_000_000, 2.0, true))
        assertEquals(7_300_000L, clock.dueUs(head, 12_200_000_000, 2.0, true))
        clock.reset()
        assertEquals(100_000L, clock.positionUs(100_000))
    }

    @Test fun `AV1 return to queued audio ends the video tail clock`() {
        val clock = YlVideoPresentationClock(33_333)
        clock.dueUs(500_000, 0, 1.0, true)
        clock.presented(550_000)
        assertEquals(550_000L, clock.positionUs(500_000))
        assertEquals(580_000L, clock.dueUs(580_000, 80_000_000, 1.0, false))
        clock.presented(590_000)
        assertEquals(580_000L, clock.positionUs(580_000))
    }
}
