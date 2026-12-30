package dev.ylplayer.yl_player_android

import android.media.DeniedByServerException
import android.media.MediaDrm
import android.media.NotProvisionedException
import android.os.Build
import android.os.Looper
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.IOException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** Host-initiated device initialization. Never called by load, license or retry code. */
object YlWidevineProvisioning {
    enum class Result {
        ALREADY_READY, PROVISIONED, BUSY, UNSUPPORTED, WRONG_THREAD, ENDPOINT_REJECTED,
        NETWORK_FAILED, SERVER_REJECTED, INVALID_RESPONSE, DEVICE_FAILED, STILL_REQUIRED
    }

    private val busy = AtomicBoolean()

    /**
     * Call on a worker after obtaining device provisioning consent. The system may
     * persist a certificate. Success only proves a hardware-secure session can open.
     */
    @JvmStatic
    fun provisionIfRequired(): Result {
        if (Build.VERSION.SDK_INT < 28) return Result.UNSUPPORTED
        if (Looper.myLooper() == Looper.getMainLooper()) return Result.WRONG_THREAD
        if (!busy.compareAndSet(false, true)) return Result.BUSY
        return try {
            MediaDrm(YL_WIDEVINE_UUID).use { provision(it, ::post) }
        } catch (_: Exception) {
            Result.DEVICE_FAILED
        } finally {
            busy.set(false)
        }
    }

    private const val LIMIT = 1024 * 1024
    private class Failure(val result: Result) : Exception()

    @androidx.annotation.RequiresApi(28)
    private fun ready(drm: MediaDrm): Boolean {
        val level = MediaDrm.SECURITY_LEVEL_HW_SECURE_ALL
        val session = try {
            drm.openSession(level)
        } catch (_: NotProvisionedException) {
            return false
        }
        try {
            if (session.isEmpty() || drm.getSecurityLevel(session) != level) throw Failure(Result.UNSUPPORTED)
            return true
        } finally {
            drm.closeSession(session)
        }
    }

    @androidx.annotation.RequiresApi(28)
    internal fun provision(drm: MediaDrm, exchange: (HttpUrl, ByteArray) -> ByteArray): Result {
        try {
            if (ready(drm)) return Result.ALREADY_READY
            val request = drm.provisionRequest
            val url = request.defaultUrl.toHttpUrlOrNull() ?: return Result.ENDPOINT_REJECTED
            if (!url.isHttps || url.host != "www.googleapis.com" || url.port != 443 ||
                url.encodedPath != "/certificateprovisioning/v1/devicecertificates/create" ||
                url.username.isNotEmpty() || url.password.isNotEmpty() || url.fragment != null) {
                return Result.ENDPOINT_REJECTED
            }
            val data = request.data
            val response = try {
                if (data.size !in 1..LIMIT || data.any { it.toInt() !in 32..126 || it == 34.toByte() || it == 92.toByte() }) {
                    return Result.DEVICE_FAILED
                }
                // Media3's JSON envelope. Never place the signed request in the URL.
                val body = "{\"signedRequest\":\"".toByteArray() + data + "\"}".toByteArray()
                try { exchange(url, body) } finally { body.fill(0) }
            } finally {
                data.fill(0)
            }
            try {
                if (response.size !in 1..LIMIT) return Result.INVALID_RESPONSE
                drm.provideProvisionResponse(response)
            } finally {
                response.fill(0)
            }
            return if (ready(drm)) Result.PROVISIONED else Result.STILL_REQUIRED
        } catch (failure: Failure) {
            return failure.result
        } catch (_: DeniedByServerException) {
            return Result.SERVER_REJECTED
        } catch (_: IOException) {
            return Result.NETWORK_FAILED
        } catch (_: Exception) {
            return Result.DEVICE_FAILED
        }
    }

    private fun post(url: HttpUrl, body: ByteArray): ByteArray {
        val client = OkHttpClient.Builder()
            .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
            .callTimeout(20, TimeUnit.SECONDS).build()
        val request = Request.Builder().url(url)
            .post(body.toRequestBody("application/json; charset=utf-8".toMediaType())).build()
        client.newCall(request).execute().use { response ->
            if (response.code != 200) throw Failure(Result.SERVER_REJECTED)
            val source = response.body?.source() ?: throw Failure(Result.INVALID_RESPONSE)
            if (source.request(LIMIT + 1L)) throw Failure(Result.INVALID_RESPONSE)
            return source.readByteArray()
        }
    }
}
