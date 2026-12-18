package dev.ylplayer.yl_player_android

import androidx.test.platform.app.InstrumentationRegistry
import dev.ylplayer.yl_player_android.pigeon.*
import java.net.InetAddress
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.*
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.Assert.*
import org.junit.Test

class YlFallbackCancellationInstrumentedTest {
    @Test fun cancellingPreparationAbortsNativeOpen() = withHeldHeaders { _, preparing ->
        preparing.cancelAndJoin()
    }

    @Test fun stopAbortsNativeOpen() = withHeldHeaders { engine, _ ->
        engine.stop()
    }

    @Test fun disposalAbortsNativeOpenAndSharesCompletion() = withHeldHeaders { engine, _ ->
        val closing = engine.dispose()
        closing.await()
        assertSame(closing, engine.dispose())
    }

    private fun withHeldHeaders(cancel: suspend (YlNativeFallbackEngine, Job) -> Unit) {
        val release = CountDownLatch(1)
        MockWebServer().use { server ->
            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    release.await(10, TimeUnit.SECONDS)
                    return MockResponse().setResponseCode(404)
                }
            }
            server.start(InetAddress.getByName("127.0.0.1"), 0)
            val engine = YlNativeFallbackEngine(
                InstrumentationRegistry.getInstrumentation().targetContext,
                YlSessionIdentity("held", "load-held"),
                AndroidSourceMessage(AndroidSourceKind.NETWORK, "http://127.0.0.1:${server.port}/held.avi",
                    AndroidStreamIntent.ON_DEMAND, AndroidMediaFormat.AUTOMATIC),
                AndroidLoadOptionsMessage(false, bufferStrategy = AndroidBufferStrategyMessage(AndroidBufferKind.AUTOMATIC),
                    videoConstraints = AndroidVideoConstraintsMessage()),
                AndroidPlayerOptionsMessage(AndroidDecoderPolicy.HARDWARE_PREFERRED, AndroidAudioPolicy.APP_MANAGED, 100),
            )
            runBlocking {
                val preparing = async(Dispatchers.Default) { runCatching { engine.prepare() } }
                try {
                    assertNotNull(server.takeRequest(5, TimeUnit.SECONDS))
                    withTimeout(1500) {
                        cancel(engine, preparing)
                        preparing.join()
                        if (!preparing.isCancelled) assertTrue(preparing.await().isFailure)
                    }
                } finally {
                    release.countDown()
                    withTimeout(5000) { engine.dispose().await() }
                }
            }
        }
    }
}
