package dev.ylplayer.yl_player_android

import android.app.Presentation
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.media.ImageReader
import android.os.Handler
import android.os.Looper
import android.view.Display
import android.view.Surface
import androidx.test.platform.app.InstrumentationRegistry
import io.flutter.plugin.platform.PlatformView
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.FutureTask

class YlDolbyDisplayInstrumentedTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()

    private fun <T> main(block: () -> T): T {
        val task = FutureTask { block() }
        instrumentation.runOnMainSync(task)
        return task.get()
    }

    @Test fun privatePresentationUsesItsOwnDisplayForDolbyAdmission() {
        val context = instrumentation.targetContext
        val displays = context.getSystemService(DisplayManager::class.java)
        val registry = YlNativeViewRegistry()
        val binding = registry.register(31L)
        val received = CompletableFuture<Pair<Int?, YlFailureKind?>>()
        // This app's own empty view only. No mirroring or pixel readback.
        val sink = ImageReader.newInstance(640, 360, PixelFormat.RGBA_8888, 2)
        val virtual = checkNotNull(displays.createVirtualDisplay("Dolby admission", 640, 360,
            160, sink.surface, DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY or
                DisplayManager.VIRTUAL_DISPLAY_FLAG_PRESENTATION))
        var window: Presentation? = null
        var view: PlatformView? = null
        try {
            val id = virtual.display.displayId
            assertNotEquals(Display.DEFAULT_DISPLAY, id)
            assertTrue(virtual.display.flags and Display.FLAG_PRIVATE != 0)
            assertFalse(supportsDolbyDisplay(virtual.display))
            main {
                val gate = YlDolbyDisplay(displays, Handler(Looper.getMainLooper())) {
                    received.completeExceptionally(AssertionError("Unexpected live route"))
                }
                binding.bind(object : YlNativeOutputPort {
                    override suspend fun attach(surface: Surface, current: () -> Boolean) {
                        if (!current()) return
                        check(surface.isValid)
                        val target = binding.displayId
                        val result = try {
                            gate.attach(target, true)
                            null
                        } catch (error: YlBoundaryException) {
                            error.kind
                        } finally {
                            gate.detach()
                        }
                        received.complete(target to result)
                    }
                    override fun failed(error: Throwable) { received.completeExceptionally(error) }
                    override fun detachBeforeDestroy() = gate.detach()
                })
                val panel = Presentation(context, virtual.display).also { window = it }
                val mounted = YlNativeViewFactory(registry).create(panel.context, 7, mapOf("textureId" to 31L))
                view = mounted
                panel.setContentView(checkNotNull(mounted.view))
                panel.show()
            }
            val (target, failure) = received.get(5, TimeUnit.SECONDS)
            assertEquals(id, target)
            assertEquals(YlFailureKind.DOLBY_VISION_UNSUPPORTED, failure)
        } finally {
            try {
                main {
                    window?.dismiss()
                    view?.dispose()
                    registry.remove(31L)
                    assertNull(binding.displayId)
                }
            } finally {
                virtual.release()
                sink.close()
            }
        }
    }
}
