package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.exoplayer.audio.AudioOutputProvider
import androidx.media3.exoplayer.audio.AudioTrackAudioOutput
import org.mockito.Mockito.*
import kotlin.test.*

class YlRtmpPcmClockTest {
    // CPH2065. At 48 kHz the mixer requests 1024 frames roughly every 21 ms.
    // Once its initial queue drains, PCM arrives at source rate, while the
    // timestamp continues moving into the future by ~16 ms per second.
    @Test fun `a future audio timestamp cannot build up five seconds of video lag`() {
        val clock = YlRtmpPcmClock()
        var previous = 0L
        for (now in 0L..330_000_000L step 20_000L) {
            val lead = now / 63
            val framesUs = now + minOf(lead, 900_000L)
            val reported = if (lead < 5_000_000L) framesUs - lead else framesUs
            val actual = clock.position(now, reported, framesUs, lead)
            assertTrue(actual in previous..framesUs)
            assertTrue(actual - previous < 60_000L, "clock jump at $now")
            if (now >= 60_000_000L) assertTrue(framesUs - actual < 100_000L, "lag at $now")
            previous = actual
        }
    }

    @Test fun `normal timestamps and isolated spikes preserve Media3 timing`() {
        val clock = YlRtmpPcmClock()
        for (n in 1L..10L) {
            val time = n * 250_000
            assertEquals(time, clock.position(time, time, time + 400_000, if (n == 4L) 400_000 else 0))
        }
    }

    @Test fun `a fast mixer cannot exhaust one second of startup buffer`() {
        val clock = YlRtmpPcmClock()
        var presented = 0.0
        for (now in 0L..1_800_000_000L step 20_000L) {
            val lead = now / 63
            clock.position(now, presented.toLong() - lead.coerceAtMost(5_000_000), presented.toLong(), lead)
            assertTrue(presented - now in -50_000.0..600_000.0, "PCM drift at $now")
            presented += 20_000.0 * 64 / 63 * clock.speed
        }
    }

    @Test fun `switching to the adjusted hardware rate cannot skip video frames`() {
        val clock = YlRtmpPcmClock()
        var previous = 0L
        for (n in 0L..1500L) {
            val now = n * 20_000
            val frames = now + 300_000 + minOf(now / 63, 140_000L)
            // Setting platform parameters makes Media3 briefly report the
            // mixer head instead of the lagging extrapolated timestamp.
            val native = if (clock.correcting) frames + 150_000 else now
            val position = clock.position(now, native, frames, 300_000 + now / 63)
            assertTrue(position - previous in 0..21_000, "jump at $now")
            assertTrue(position <= frames)
            previous = position
        }
        assertTrue(clock.correcting)
        assertEquals(30_440_000L, previous)
    }

    @Test fun `a fixed route latency with jitter cannot change the platform speed`() {
        val clock = YlRtmpPcmClock()
        for (n in 0L..200L) {
            val time = n * 250_000
            val lead = 300_000 + (n % 3) * 20_000
            assertEquals(time, clock.position(time, time, time + lead, lead))
            assertFalse(clock.correcting)
            assertEquals(1f, clock.speed)
        }
    }

    @Test fun `a repeated sample cannot advance the clock and a gap or reset ends correction`() {
        val clock = YlRtmpPcmClock()
        repeat(3) { pass ->
            var last = 0L
            for (n in 0L..40L) {
                last = clock.position(n * 250_000, n * 250_000, 300_000 + n * 254_000, 300_000 + n * 4_000)
            }
            assertTrue(clock.correcting)
            assertTrue(clock.speed in 0.98f..0.99f)
            assertEquals(last, clock.position(10_010_000, 10_000_000, 10_460_000, 460_000))
            clock.missingTimestamp(10_020_000)
            assertEquals(last, clock.current(10_000_000))
            if (pass == 0) clock.reset()
            else if (pass == 1) clock.missingTimestamp(10_200_000)
            else assertEquals(11_000_000L, clock.position(11_000_000, 11_000_000, 11_460_000, 460_000))
            assertFalse(clock.correcting)
            assertEquals(1f, clock.speed)
        }
    }

    @Test fun `tunneled PCM offload and encoded outputs keep the original track`() {
        val delegate = mock(AudioOutputProvider::class.java)
        val original = mock(AudioTrackAudioOutput::class.java)
        val provider = YlRtmpAudioOutputProvider(delegate)
        val pcmConfig = AudioOutputProvider.OutputConfig.Builder().setEncoding(C.ENCODING_PCM_16BIT)
        for (config in listOf(pcmConfig.setIsTunneling(true).build(),
            pcmConfig.setIsTunneling(false).setIsOffload(true).build(),
            pcmConfig.setIsOffload(false).setEncoding(C.ENCODING_AC3).build())) {
            `when`(delegate.getAudioOutput(config)).thenReturn(original)
            assertSame(original, provider.getAudioOutput(config))
        }
        verify(original, never()).audioTrack
    }
}
