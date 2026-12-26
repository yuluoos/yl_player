package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.exoplayer.dash.manifest.AdaptationSet
import androidx.media3.exoplayer.dash.manifest.BaseUrl
import androidx.media3.exoplayer.dash.manifest.Period
import androidx.media3.exoplayer.dash.manifest.RangedUri
import androidx.media3.exoplayer.dash.manifest.Representation
import androidx.media3.exoplayer.dash.manifest.SegmentBase
import kotlin.test.*
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.mockito.Mockito.*

class YlDashPairPlanTest {
    private val calls = mock(YlInitCalls::class.java)
    private val root = "https://example.org/p/"

    private fun plan(rate: Int = 350_000, length: Long = -1L, mirrors: Boolean = false) =
        mockStatic(android.text.TextUtils::class.java).use {
            fun track(name: String, bitrate: Int, offset: Long): Representation {
                val time = listOf(SegmentBase.SegmentTimelineElement(0, offset),
                    SegmentBase.SegmentTimelineElement(offset, 1_000))
                val segments = listOf(RangedUri("start", 0, -1), RangedUri(name, 0, length))
                val index = SegmentBase.SegmentList(RangedUri("init", 0, -1), 1_000, 0, 3, 1_000,
                    time, 0, segments, C.TIME_UNSET, C.TIME_UNSET)
                val bases = if (mirrors) listOf(BaseUrl(root), BaseUrl("https://alt.example/")) else listOf(BaseUrl(root))
                return Representation.newInstance(0, Format.Builder().setAverageBitrate(bitrate).build(), bases, index)
            }
            fun group(type: Int, vararg variants: Representation) =
                AdaptationSet(type.toLong(), type, variants.toList(), emptyList(), emptyList(), emptyList())
            val period = Period("p", 0, listOf(
                group(C.TRACK_TYPE_VIDEO, track("high", 700_000, 1_000), track("low", rate, 1_000)),
                group(C.TRACK_TYPE_AUDIO, track("sound", 64_000, 981))))
            YlDashPairPlan.create(period, 2_000_000L, calls)
        }

    @Test fun `overlap uses exact per track segment times and actual low representation URLs`() {
        val prepare = assertNotNull(plan())
        mockStatic(android.text.TextUtils::class.java).use {
            prepare(1_000_000L, 1_000_000L)
            prepare(2_000_000L, 981_000L)
            verifyNoInteractions(calls)
            prepare(1_000_000L, 981_000L)
        }
        verify(calls).prepare(listOf((root + "low").toHttpUrl(), (root + "sound").toHttpUrl()))
    }

    @Test fun `overlap skips byte ranges mirrors and ambiguous ladders`() {
        assertNull(plan(mirrors = true))
        assertNull(plan(rate = 700_000))
        assertNull(plan(rate = -1))
        assertNotNull(plan(length = 128L))(1_000_000L, 981_000L)
        verifyNoInteractions(calls)
    }
}
