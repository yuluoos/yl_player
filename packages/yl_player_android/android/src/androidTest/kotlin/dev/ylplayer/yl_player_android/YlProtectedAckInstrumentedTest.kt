package dev.ylplayer.yl_player_android

import android.graphics.SurfaceTexture
import android.view.Surface
import androidx.test.filters.SdkSuppress
import dev.ylplayer.yl_player_android.pigeon.AndroidProtectedViewCommand
import dev.ylplayer.yl_player_android.pigeon.FlutterError
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

/** Exercise the Android main looper and the Pigeon host, without a CDM or decoded content. */
@SdkSuppress(minSdkVersion = 29)
class YlProtectedAckInstrumentedTest {
    @Test fun rejectedAttachSettlesBeforeTimeoutAndDropsPendingFrame() {
        runBlocking {
            withContext(Dispatchers.Main) {
                val views = YlProtectedViewRegistry()
                val id = views.nextIdentity(1, "display")
                val frames = mutableListOf<Long>()
                val bridge = YlDrmBridge(1, views, { error("Unexpected license") }, {}, { frames += it.revision })
                val entered = CompletableDeferred<YlOutputIdentity>()
                val release = CompletableDeferred<Unit>()
                val texture = SurfaceTexture(false)
                val output = Surface(texture)
                val errors = mutableListOf<YlFailureKind>()
                val binding = views.register(id, object : YlProtectedOutputPort {
                    override suspend fun attach(surface: Surface, identity: YlOutputIdentity, isCurrent: () -> Boolean) {
                        entered.complete(identity)
                        release.await()
                        throw YlBoundaryException(YlFailureKind.DOLBY_VISION_UNSUPPORTED)
                    }
                    override suspend fun park() {}
                    override fun detachBeforeDestroy() {}
                }) { kind ->
                    errors += kind
                    views.detach()
                }
                try {
                    binding.commit()
                    val claim = checkNotNull(views.claim(id, 8))
                    val command = AndroidProtectedViewCommand(id.wire(), 8)
                    var accepted = false
                    val result = withTimeout(2000) {
                        val pending = async(start = CoroutineStart.UNDISPATCHED) {
                            try {
                                bridge.attachProtectedView(command)
                                error("Unexpected successful attach")
                            } catch (error: FlutterError) {
                                error.code
                            }
                        }
                        claim.available(output)
                        val identity = entered.await()
                        binding.frame(identity) { accepted = true }
                        assertFalse(pending.isCompleted)
                        release.complete(Unit)
                        pending.await()
                    }
                    yield()
                    assertEquals("decoder.dolby_vision_unsupported", result)
                    assertEquals(listOf(YlFailureKind.DOLBY_VISION_UNSUPPORTED), errors)
                    assertFalse(accepted)
                    assertTrue(frames.isEmpty())
                } finally {
                    release.complete(Unit)
                    views.detach()
                    bridge.close()
                    output.release()
                    texture.release()
                }
            }
        }
    }
}
