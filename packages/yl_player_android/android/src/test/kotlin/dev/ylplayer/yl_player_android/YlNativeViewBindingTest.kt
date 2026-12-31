package dev.ylplayer.yl_player_android

import android.view.Surface
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import org.mockito.Mockito.*
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class YlNativeViewBindingTest {
    private class Port : YlNativeOutputPort {
        var attaches = 0
        var detaches = 0
        var guard: (() -> Boolean)? = null
        override suspend fun attach(surface: Surface, current: () -> Boolean) { attaches++; guard = current }
        override fun detachBeforeDestroy() { detaches++ }
    }
    @Test fun sameHolderDisplayChangeFencesPendingAttachFailure() = runTest {
        val binding = YlNativeViewBinding(StandardTestDispatcher(testScheduler))
        val surface = mock(Surface::class.java)
        val pending = CompletableDeferred<Unit>()
        var oldCurrent: Boolean? = null
        val displays = mutableListOf<Int?>()
        val failures = mutableListOf<Throwable>()
        val port = object : YlNativeOutputPort {
            override suspend fun attach(surface: Surface, current: () -> Boolean) {
                val display = binding.displayId
                if (display == 3) {
                    pending.await()
                    oldCurrent = current()
                    throw YlBoundaryException(YlFailureKind.DOLBY_VISION_UNSUPPORTED)
                }
                if (current()) displays += display
            }
            override fun failed(error: Throwable) { failures += error }
            override fun detachBeforeDestroy() {}
        }
        assertTrue(binding.claim(1))
        binding.bind(port)
        binding.available(1, surface, 3)
        runCurrent()
        binding.available(1, surface, 4)
        pending.complete(Unit)
        runCurrent()
        assertEquals(false, oldCurrent)
        assertEquals(listOf<Int?>(4), displays)
        assertTrue(failures.isEmpty())
        binding.release()
        assertNull(binding.displayId)
    }

    @Test fun `direct binding needs an available holder and never steals another owner`() = runTest {
        val binding = YlNativeViewBinding(StandardTestDispatcher(testScheduler))
        val port = Port()
        assertTrue(binding.claim(1))
        assertFalse(binding.bindAvailable(port))
        binding.available(1, mock(Surface::class.java))
        assertTrue(binding.bindAvailable(port))
        assertFalse(binding.bindAvailable(Port()))
        runCurrent()
        assertEquals(1, port.attaches)
        binding.release()
        assertFalse(port.guard!!.invoke())
        assertEquals(1, port.detaches)
    }

    @Test fun `destroy during direct attach falls back without a stale owner`() = runTest {
        val binding = YlNativeViewBinding(StandardTestDispatcher(testScheduler))
        val pending = CompletableDeferred<Unit>()
        val port = object : YlNativeOutputPort {
            override suspend fun attach(surface: Surface, current: () -> Boolean) {
                pending.await()
                assertFalse(current())
            }
            override fun detachBeforeDestroy() { pending.complete(Unit) }
        }
        assertTrue(binding.claim(1))
        binding.available(1, mock(Surface::class.java))
        val attached = async { binding.bindAvailable(port) }
        runCurrent()
        binding.destroyed(1)
        assertFalse(attached.await())
        binding.available(1, mock(Surface::class.java))
        assertTrue(binding.bindAvailable(Port()))
        binding.release()
    }

    @Test fun `destroy fences late attachment and acknowledges detach before returning`() = runTest {
        val binding = YlNativeViewBinding(StandardTestDispatcher(testScheduler))
        val port = Port(); binding.bind(port)
        assertTrue(binding.claim(1))
        binding.available(1, mock(Surface::class.java)); runCurrent()
        assertEquals(1, port.attaches); assertTrue(port.guard?.invoke() == true)
        binding.destroyed(1)
        assertEquals(1, port.detaches); assertFalse(port.guard?.invoke() == true)
        binding.available(1, mock(Surface::class.java)); runCurrent()
        assertEquals(2, port.attaches)
        binding.release(); assertEquals(2, port.detaches)
    }
    @Test fun `stale owner and view cannot detach replacement or reveal an old frame`() = runTest {
        val binding = YlNativeViewBinding(StandardTestDispatcher(testScheduler))
        val old = Port(); val next = Port()
        binding.bind(old); assertTrue(binding.claim(4)); assertFalse(binding.claim(5))
        binding.available(4, mock(Surface::class.java)); runCurrent()
        var shown = 0; binding.onFrame = { shown++ }
        binding.bind(next); runCurrent()
        binding.unbind(old); binding.frame(old); assertEquals(0, shown)
        binding.frame(next); assertEquals(1, shown)
        binding.destroyed(3); assertEquals(0, next.detaches)
        binding.disposeView(4); assertEquals(1, next.detaches)
        assertTrue(binding.claim(5)); binding.release()
    }
}
