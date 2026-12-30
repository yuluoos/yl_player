package dev.ylplayer.yl_player_android

import android.media.MediaCodec
import android.media.MediaDrm
import androidx.media3.common.PlaybackException
import dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy
import org.mockito.Mockito.*
import kotlin.test.*

class YlMedia3CryptoFailureTest {
    private val policy = AndroidDecoderPolicy.HARDWARE_REQUIRED
    private val disallowed = PlaybackException.ERROR_CODE_DRM_DISALLOWED_OPERATION

    private fun crypto(code: Int): MediaCodec.CryptoException =
        mock(MediaCodec.CryptoException::class.java).also {
            `when`(it.errorCode).thenReturn(code)
        }

    @Test fun rendererRestrictionKeepsSpecificSystemCause() {
        for ((code, expected) in listOf(
            MediaDrm.ErrorCodes.ERROR_INSUFFICIENT_OUTPUT_PROTECTION to YlFailureKind.DRM_PROTECTION_INSUFFICIENT,
            MediaDrm.ErrorCodes.ERROR_INSUFFICIENT_SECURITY to YlFailureKind.DRM_PROTECTION_INSUFFICIENT,
            MediaDrm.ErrorCodes.ERROR_KEY_EXPIRED to YlFailureKind.DRM_LICENSE_EXPIRED,
            MediaDrm.ErrorCodes.ERROR_KEY_NOT_LOADED to YlFailureKind.DRM_SESSION_FAILED,
            MediaDrm.ErrorCodes.ERROR_LICENSE_POLICY to YlFailureKind.DRM_SESSION_FAILED,
        )) {
            val error = crypto(code)
            val kind = mediaFailure(disallowed, IllegalStateException("wrapper", error), policy)
            assertEquals(expected, kind)
            assertEquals(expected, YlFailureDescriptions.describe(IllegalStateException("wrapper", error)).kind)
            assertFalse(kind.retryable)
            assertFalse(YlFallbackRoutingPolicy.shouldFallback(kind, false))
            verify(error, never()).message
        }
    }

    @Test fun policyErrorWithNoSystemEvidenceDoesNotAssertHdcpOrExpiry() {
        assertEquals(YlFailureKind.DRM_SESSION_FAILED, mediaFailure(disallowed,
            IllegalStateException("HDCP expired"), policy))
        assertEquals(YlFailureKind.DRM_LICENSE_EXPIRED, mediaFailure(
            PlaybackException.ERROR_CODE_DRM_LICENSE_EXPIRED, null, policy))
    }

    @Test fun decoderWrapperCannotTurnAProtectionFailureIntoFallback() {
        val error = crypto(MediaDrm.ErrorCodes.ERROR_INSUFFICIENT_OUTPUT_PROTECTION)
        for (code in listOf(PlaybackException.ERROR_CODE_DECODING_FAILED, PlaybackException.ERROR_CODE_DECODER_INIT_FAILED)) {
            val kind = mediaFailure(code, error, policy)
            assertEquals(YlFailureKind.DRM_PROTECTION_INSUFFICIENT, kind)
            assertFalse(canRetryDecoderInit(code, kind))
            assertFalse(YlFallbackRoutingPolicy.shouldFallback(kind, false))
        }
    }

    @Test fun decoderInitWithoutDrmEvidenceStillAllowsRecovery() {
        val code = PlaybackException.ERROR_CODE_DECODER_INIT_FAILED
        assertTrue(canRetryDecoderInit(code, mediaFailure(code, null, policy)))
        assertFalse(canRetryDecoderInit(PlaybackException.ERROR_CODE_DECODING_FAILED, YlFailureKind.DECODER_UNAVAILABLE))
    }

    @Test fun typedSessionErrorWinsEvenWhenMedia3OnlyReportsPolicyFailure() {
        val error = YlBoundaryException(YlFailureKind.DRM_LICENSE_DENIED,
            crypto(MediaDrm.ErrorCodes.ERROR_INSUFFICIENT_SECURITY))
        assertEquals(YlFailureKind.DRM_LICENSE_DENIED, mediaFailure(disallowed, error, policy))
    }
}
