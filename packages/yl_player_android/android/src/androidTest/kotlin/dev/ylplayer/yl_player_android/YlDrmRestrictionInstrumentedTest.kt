package dev.ylplayer.yl_player_android

import android.media.MediaCodec
import android.media.MediaDrm
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.exoplayer.ExoPlaybackException
import dev.ylplayer.yl_player_android.pigeon.*
import org.junit.Assert.*
import org.junit.Test

/** Inject structured exceptions at the renderer boundary. No license, keys or protected pixels. */
@OptIn(UnstableApi::class)
class YlDrmRestrictionInstrumentedTest {
    @Test fun rendererFailureBeforeKeyCallbackKeepsItsCauseAndOneDiagnostic() {
        for ((code, expected) in listOf(
            MediaDrm.ErrorCodes.ERROR_INSUFFICIENT_OUTPUT_PROTECTION to YlFailureKind.DRM_PROTECTION_INSUFFICIENT,
            MediaDrm.ErrorCodes.ERROR_INSUFFICIENT_SECURITY to YlFailureKind.DRM_PROTECTION_INSUFFICIENT,
            MediaDrm.ErrorCodes.ERROR_KEY_EXPIRED to YlFailureKind.DRM_LICENSE_EXPIRED,
            MediaDrm.ErrorCodes.ERROR_KEY_NOT_LOADED to YlFailureKind.DRM_SESSION_FAILED,
            MediaDrm.ErrorCodes.ERROR_LICENSE_POLICY to YlFailureKind.DRM_SESSION_FAILED,
        )) {
            val cause = MediaCodec.CryptoException(code, "private-vendor-detail")
            val mediaCode = Util.getErrorCodeForMediaDrmErrorCode(cause.errorCode)
            assertEquals(PlaybackException.ERROR_CODE_DRM_DISALLOWED_OPERATION, mediaCode)
            val renderer = ExoPlaybackException.createForRenderer(
                cause, "video", 0, null, C.FORMAT_HANDLED, false, mediaCode)
            val kind = mediaFailure(renderer, AndroidDecoderPolicy.HARDWARE_REQUIRED)
            val logs = mutableListOf<String>()
            val reducer = YlStateReducer(failures = YlFailureMapper(YlSafeDiagnostics { logs.add(it) }))
            reducer.commit(YlSessionIdentity("s", "load"), YlOutputIdentity(1, true))
            reducer.fail(kind, renderer)
            reducer.fail(YlFailureKind.DRM_SESSION_FAILED)
            val failure = checkNotNull(reducer.state.failure)
            assertEquals(AndroidPlaybackStatus.FAILED, reducer.state.status)
            assertEquals(AndroidFailureScope.SESSION, failure.scope)
            assertEquals(expected.code, failure.code)
            assertFalse(failure.retryable)
            assertFalse(YlFallbackRoutingPolicy.shouldFallback(kind, false))
            val line = logs.single()
            assertTrue(line.contains("diagnosticId=${failure.diagnosticId} "))
            assertTrue(line.contains("code=${expected.code} "))
            assertFalse((line + failure.message).contains("private-vendor-detail"))
        }
    }
}
