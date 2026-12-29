package dev.ylplayer.yl_player_android

import androidx.media3.common.PlaybackException
import dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse

class YlHlsManifestFailureTest {
    private val policy = AndroidDecoderPolicy.SYSTEM_DEFAULT
    private val malformed = PlaybackException.ERROR_CODE_PARSING_MANIFEST_MALFORMED

    @Test
    fun malformedHlsIsNotADecoderFallbackCandidate() {
        val kind = mediaFailure(malformed, null, policy, isHls = true)
        assertEquals(YlFailureKind.SOURCE_INVALID, kind)
        assertFalse(YlFallbackRoutingPolicy.shouldFallback(kind, false))
        assertFalse(kind.retryable)
    }

    @Test
    fun explicitFailuresAndOtherParsingErrorsKeepTheirClassification() {
        val denied = YlBoundaryException(YlFailureKind.NETWORK_HTTP_FORBIDDEN)
        assertEquals(YlFailureKind.NETWORK_HTTP_FORBIDDEN, mediaFailure(malformed, denied, policy, isHls = true))
        assertEquals(YlFailureKind.CONTAINER_UNSUPPORTED, mediaFailure(malformed, null, policy))
        for (code in listOf(PlaybackException.ERROR_CODE_PARSING_CONTAINER_MALFORMED,
            PlaybackException.ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED)) {
            assertEquals(YlFailureKind.CONTAINER_UNSUPPORTED, mediaFailure(code, null, policy, isHls = true))
        }
    }
}
