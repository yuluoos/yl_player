package dev.ylplayer.yl_player_android

import android.content.Context
import android.os.Handler
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.audio.AudioTrackAudioOutputProvider
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.AudioRendererEventListener
import androidx.media3.exoplayer.audio.MediaCodecAudioRenderer
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.drm.DrmSessionManager
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import dev.ylplayer.yl_player_android.pigeon.AndroidMediaFormat
import dev.ylplayer.yl_player_android.pigeon.AndroidStreamIntent
import org.mockito.Mockito.*
import kotlin.test.*

@Suppress("DEPRECATION")
class YlTvAudioSinkTest {
    @Test fun `production TV factory installs bounded provider and preserves audio flags`() {
        checkFactory(enabled = true)
    }

    @Test fun `ordinary factory still uses the upstream audio sink configuration`() {
        checkFactory(enabled = false)
    }

    @Test fun `core enables PCM cushion only for constrained clear non DASH televisions`() {
        for ((tv, tier) in listOf(true to YlDeviceTier.CONSTRAINED, false to YlDeviceTier.CONSTRAINED,
            true to YlDeviceTier.STANDARD)) {
            val profile = device(tv, tier)
            withCore(coreDeviceProfile = profile, factoryObserver = { factory ->
                verify(factory).useConstrainedTvAudioBuffer = tv && tier == YlDeviceTier.CONSTRAINED
            }) { _, _, _ -> }
        }
        val dash = source().copy(format = AndroidMediaFormat.DASH)
        for (drm in listOf(null, mock(DrmSessionManager::class.java))) {
            withCore(coreSource = dash, protectedDrm = drm, coreDeviceProfile = device(true, YlDeviceTier.CONSTRAINED),
                factoryObserver = { factory -> verify(factory).useConstrainedTvAudioBuffer = false }) { _, _, _ -> }
        }
    }

    @Test fun `only RTMP and RTMPS use the guarded PCM sink`() {
        for (scheme in listOf("rtmp", "rtmps", "https")) {
            val live = source().copy(locator = "$scheme://example.test/live/key",
                intent = AndroidStreamIntent.LIVE, format = AndroidMediaFormat.AUTOMATIC)
            withCore(coreSource = live, factoryObserver = { factory ->
                verify(factory).guardRtmpAudioClock = scheme != "https"
            }) { _, _, _ -> }
        }
        for (tv in listOf(false, true)) {
            val delegate = mock(AudioTrackAudioOutputProvider::class.java)
            mockConstruction(AudioTrackAudioOutputProvider.Builder::class.java, withSettings().defaultAnswer(RETURNS_SELF)) { builder, _ ->
                `when`(builder.build()).thenReturn(delegate)
            }.use { outputs ->
                checkFactory(enabled = tv, rtmp = true)
                verify(outputs.constructed().single(), times(if (tv) 1 else 0))
                    .setAudioTrackBufferSizeProvider(isA(YlTvAudioBufferSizeProvider::class.java))
            }
        }
    }

    @Test fun `Mi TV uses platform playback parameters for the bounded PCM sink`() {
        val delegate = mock(AudioTrackAudioOutputProvider::class.java)
        mockConstruction(AudioTrackAudioOutputProvider.Builder::class.java, withSettings().defaultAnswer(RETURNS_SELF)) { builder, _ ->
            `when`(builder.build()).thenReturn(delegate)
        }.use { outputBuilders ->
            checkFactory(enabled = true, platformRate = true)
            verify(outputBuilders.constructed().single()).setAudioTrackBufferSizeProvider(isA(YlTvAudioBufferSizeProvider::class.java))
        }
    }

    @Test fun `Mi TV feeds audio before video while preserving software fallback order`() {
        val context = mock(Context::class.java)
        val video = mock(Renderer::class.java)
        val factory = TestFactory(context)
        factory.allowEac3SoftwareAudio = true
        for (prioritizeAudio in listOf(false, true)) {
            factory.useMiTvPlatformRate = prioritizeAudio
            mockConstruction(MediaCodecAudioRenderer::class.java).use { codecs ->
                mockConstruction(YlEac3AudioRenderer::class.java).use { fallbacks ->
                    val renderers = arrayListOf(video)
                    factory.addAudio(context, renderers)
                    val audio = listOf(codecs.constructed().single(), fallbacks.constructed().single())
                    assertEquals(if (prioritizeAudio) audio + video else listOf(video) + audio, renderers)
                }
            }
        }
    }

    private fun checkFactory(enabled: Boolean, platformRate: Boolean = false, rtmp: Boolean = false) {
        val sink = mock(DefaultAudioSink::class.java)
        mockConstruction(DefaultAudioSink.Builder::class.java, withSettings().defaultAnswer(RETURNS_SELF)) { builder, _ ->
            `when`(builder.build()).thenReturn(sink)
        }.use { construction ->
            val context = mock(Context::class.java)
            val factory = TestFactory(context)
            factory.useConstrainedTvAudioBuffer = enabled
            factory.useMiTvPlatformRate = platformRate
            factory.guardRtmpAudioClock = rtmp
            val actual = factory.audio(context)
            if (platformRate || rtmp) assertNotNull(actual) else assertSame(sink, actual)
            val builder = construction.constructed().single()
            verify(builder).setEnableFloatOutput(false)
            verify(builder).setEnableAudioOutputPlaybackParameters(platformRate)
            if (rtmp) verify(builder).setAudioOutputProvider(isA(YlRtmpAudioOutputProvider::class.java))
            else if (platformRate) verify(builder).setAudioOutputProvider(isA(YlMiTvAudioOutputProvider::class.java))
            else if (enabled) verify(builder).setAudioTrackBufferSizeProvider(isA(YlTvAudioBufferSizeProvider::class.java))
            else verify(builder, never()).setAudioTrackBufferSizeProvider(any())
        }
    }

    private fun device(tv: Boolean, tier: YlDeviceTier) = YlAndroidDeviceProfile(
        YlDeviceSignals(2L * 1024 * 1024 * 1024, 128, false, 24), tier, 1920, 1080, 60.0, tv)

    private class TestFactory(context: Context) : YlOutputRenderersFactory(context,
        YlVideoOutputObserver({ it() }, { _, _, _ -> })) {
        fun audio(context: Context): AudioSink? = buildAudioSink(context, false, false)
        fun addAudio(context: Context, renderers: ArrayList<Renderer>) = buildAudioRenderers(
            context, EXTENSION_RENDERER_MODE_OFF, MediaCodecSelector.DEFAULT, true, mock(AudioSink::class.java),
            mock(Handler::class.java), mock(AudioRendererEventListener::class.java), renderers,
        )
    }
}
