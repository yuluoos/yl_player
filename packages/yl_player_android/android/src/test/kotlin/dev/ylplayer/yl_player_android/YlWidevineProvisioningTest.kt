package dev.ylplayer.yl_player_android

import android.media.MediaDrm
import android.media.NotProvisionedException
import dev.ylplayer.yl_player_android.YlWidevineProvisioning.Result
import org.mockito.Mockito.*
import java.io.IOException
import kotlin.test.*

class YlWidevineProvisioningTest {
    private val level = MediaDrm.SECURITY_LEVEL_HW_SECURE_ALL
    private val id = byteArrayOf(1)
    private val endpoint = "https://www.googleapis.com/certificateprovisioning/v1/devicecertificates/create?key=test"
    private val drm = mock(MediaDrm::class.java)
    private val request = mock(MediaDrm.ProvisionRequest::class.java)
    private val data = "opaque".toByteArray()
    private fun required() {
        `when`(drm.openSession(level)).thenThrow(NotProvisionedException("private")).thenReturn(id)
        `when`(drm.getSecurityLevel(id)).thenReturn(level)
        `when`(drm.provisionRequest).thenReturn(request)
        `when`(request.defaultUrl).thenReturn(endpoint)
        `when`(request.data).thenReturn(data)
    }

    @Test fun existingHardwareSessionDoesNotSendAnything() {
        `when`(drm.openSession(level)).thenReturn(id)
        `when`(drm.getSecurityLevel(id)).thenReturn(level)
        assertEquals(Result.ALREADY_READY, YlWidevineProvisioning.provision(drm) { _, _ -> fail() })
        verify(drm, never()).provisionRequest
        verify(drm).closeSession(id)
    }

    @Test fun explicitExchangeReopensHardwareSessionAndClearsBuffers() {
        required()
        val response = byteArrayOf(5)
        lateinit var sent: ByteArray
        val result = YlWidevineProvisioning.provision(drm) { url, body ->
            assertEquals(endpoint, url.toString())
            assertEquals("""{"signedRequest":"opaque"}""", body.decodeToString())
            sent = body
            response
        }
        assertEquals(Result.PROVISIONED, result)
        verify(drm).provideProvisionResponse(response)
        verify(drm, times(2)).openSession(level)
        verify(drm).closeSession(id)
        assertTrue(listOf(response, data, sent).all { it.all { b -> b == 0.toByte() } })
    }

    @Test fun lowerSecurityAfterExchangeIsRejected() {
        required()
        `when`(drm.getSecurityLevel(id)).thenReturn(MediaDrm.SECURITY_LEVEL_SW_SECURE_CRYPTO)
        assertEquals(Result.UNSUPPORTED, YlWidevineProvisioning.provision(drm) { _, _ -> byteArrayOf(9) })
        verify(drm).closeSession(id)
    }

    @Test fun endpointCannotBeReplacedByContentServerOrCleartext() {
        required()
        // Each URL represents an independent unprovisioned device.
        doThrow(NotProvisionedException("private")).`when`(drm).openSession(level)
        for (url in listOf(endpoint.replace("https", "http"), endpoint.replace(".com/", ".com.invalid/"),
            endpoint.replace(".com/", ".com:444/"), endpoint.replace("www.", "user@www."), endpoint + "#frag",
            endpoint.replace("create", "other"))) {
            `when`(request.defaultUrl).thenReturn(url)
            assertEquals(Result.ENDPOINT_REJECTED, YlWidevineProvisioning.provision(drm) { _, _ -> fail() })
        }
    }

    @Test fun responseBoundEnforcedBeforeSystemInstall() {
        required()
        assertEquals(Result.INVALID_RESPONSE, YlWidevineProvisioning.provision(drm) { _, _ -> ByteArray(1048577) })
        verify(drm, never()).provideProvisionResponse(any(ByteArray::class.java))
    }

    @Test fun transportFailureDoesNotLeakOrRetry() {
        required()
        var calls = 0
        assertEquals(Result.NETWORK_FAILED, YlWidevineProvisioning.provision(drm) { _, _ ->
            calls++
            throw IOException("private")
        })
        assertEquals(1, calls)
        assertTrue(data.all { it == 0.toByte() })
        verify(drm, never()).provideProvisionResponse(any(ByteArray::class.java))
    }
}
