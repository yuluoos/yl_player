package dev.ylplayer.yl_player_android

import android.content.Context
import android.hardware.display.DisplayManager
import android.view.Display
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.widget.FrameLayout
import dev.ylplayer.yl_player_android.pigeon.AndroidProtectedViewCommand
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.test.*
import org.mockito.ArgumentCaptor
import org.mockito.Mockito.*
import kotlin.test.*

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class YlProtectedDisplayTest {
    private class Route(scope: TestScope) : YlProtectedOutputPort {
        val registry = YlProtectedViewRegistry(StandardTestDispatcher(scope.testScheduler), {})
        val id = registry.nextIdentity(1, "display")
        val command = AndroidProtectedViewCommand(id.wire(), 7)
        val failures = mutableListOf<YlFailureKind>()
        val binding = registry.register(id, this) { failures += it }.apply { commit() }
        val surface = mock(Surface::class.java)
        val attachments = mutableListOf<YlOutputIdentity>()
        var hold: CompletableDeferred<Unit>? = null
        var detaches = 0
        override suspend fun attach(surface: Surface, identity: YlOutputIdentity, isCurrent: () -> Boolean) {
            hold?.await()
            if (isCurrent()) attachments += identity
        }
        override suspend fun park() {}
        override fun detachBeforeDestroy() { detaches++ }
    }

    @Test fun displayHandoffBeforeFirstAckOnlyPublishesTheReplacementFrame() = runTest {
        val route = Route(this)
        val claim = route.registry.claim(route.id, 7)!!
        val shown = mutableListOf<YlOutputIdentity>()
        claim.onFrame = { shown += it }
        route.hold = CompletableDeferred()
        val ack = async { route.registry.acknowledge(route.command) }
        claim.updateDisplay(route.surface, true, 3)
        runCurrent()
        val first = route.binding.outputIdentity
        route.binding.frame(first) { fail("pending frame survived a display switch") }
        claim.updateDisplay(route.surface, true, 4)
        val second = route.binding.outputIdentity
        route.binding.frame(second)
        route.binding.frame(first) { fail("late old frame displaced the pending frame") }
        assertFalse(ack.isCompleted)
        assertTrue(shown.isEmpty())
        route.hold!!.complete(Unit)
        runCurrent()
        assertEquals(second.generation, ack.await().revision)
        assertEquals(listOf(second), route.attachments)
        assertEquals(listOf(second), shown)
        assertEquals(1, route.detaches)
        assertTrue(route.failures.isEmpty())
        route.binding.retire()
    }

    @Test fun secureHolderMovingBetweenDisplaysFencesTheOldFrame() = runTest {
        val route = Route(this)
        val claim = route.registry.claim(route.id, 7)!!
        val shown = mutableListOf<YlOutputIdentity>()
        claim.onFrame = { shown += it }
        claim.updateDisplay(route.surface, true, 3)
        runCurrent()
        val first = route.attachments.single()
        assertEquals(first.generation, route.registry.acknowledge(route.command).revision)
        claim.updateDisplay(route.surface, true, 3)
        runCurrent()
        assertEquals(1, route.attachments.size)

        claim.updateDisplay(route.surface, true, 9)
        assertEquals(1, route.detaches)
        assertEquals(9, claim.displayId)
        runCurrent()
        val second = route.attachments.last()
        assertNotEquals(first, second)
        route.binding.frame(first) { fail("The old display must not uncover the replacement") }
        assertTrue(shown.isEmpty())
        route.binding.frame(second)
        assertEquals(listOf(second), shown)
        assertTrue(route.failures.isEmpty())
        claim.destroyed()
        assertNull(claim.displayId)
        route.binding.retire()
    }

    @Test fun `display negotiation needs both flags and revocation hides and detaches once`() = runTest {
        val route = Route(this)
        val context = mock(Context::class.java)
        val manager = mock(DisplayManager::class.java)
        `when`(context.getSystemService(DisplayManager::class.java)).thenReturn(manager)
        val display = mock(Display::class.java)
        `when`(display.isValid).thenReturn(true)
        val holder = mock(SurfaceHolder::class.java)
        `when`(holder.surface).thenReturn(route.surface)
        mockConstruction(FrameLayout::class.java).use {
            mockConstruction(android.view.View::class.java).use { covers ->
                mockConstruction(SurfaceView::class.java) { view, _ ->
                    `when`(view.holder).thenReturn(holder)
                    `when`(view.display).thenReturn(display)
                }.use {
                    val view = YlProtectedViewFactory(route.registry).create(context, 7, mapOf(
                        "playerId" to 1L, "surfaceId" to route.id.surfaceId,
                        "sessionId" to "display", "generation" to route.id.generation))
                    val callback = ArgumentCaptor.forClass(SurfaceHolder.Callback::class.java)
                    verify(holder).addCallback(callback.capture())
                    val ack = async { route.registry.acknowledge(route.command) }
                    callback.value.surfaceCreated(holder)
                    val listener = ArgumentCaptor.forClass(DisplayManager.DisplayListener::class.java)
                    verify(manager).registerDisplayListener(listener.capture(), isNull())
                    val secure = Display.FLAG_SECURE
                    val buffers = Display.FLAG_SUPPORTS_PROTECTED_BUFFERS
                    for (flags in listOf(secure, buffers)) {
                        `when`(display.flags).thenReturn(flags)
                        listener.value.onDisplayChanged(3)
                        runCurrent()
                        assertTrue(route.attachments.isEmpty())
                        assertFalse(ack.isCompleted)
                    }
                    `when`(display.flags).thenReturn(secure or buffers)
                    listener.value.onDisplayChanged(3)
                    callback.value.surfaceChanged(holder, 1, 640, 360)
                    runCurrent()
                    val output = route.attachments.single()
                    assertEquals(output.generation, ack.await().revision)
                    route.binding.frame(output)
                    val cover = covers.constructed().single()
                    verify(cover).visibility = android.view.View.INVISIBLE
                    `when`(display.flags).thenReturn(secure)
                    listener.value.onDisplayChanged(3)
                    assertEquals(1, route.detaches)
                    verify(cover, atLeastOnce()).visibility = android.view.View.VISIBLE
                    assertEquals(listOf(YlFailureKind.DRM_PROTECTION_INSUFFICIENT), route.failures)
                    `when`(display.flags).thenReturn(secure or buffers)
                    listener.value.onDisplayChanged(3)
                    route.binding.frame(output) { fail("stale frame") }
                    callback.value.surfaceDestroyed(holder)
                    view.dispose()
                    verify(manager).unregisterDisplayListener(listener.value)
                    runCurrent()
                    assertEquals(1, route.attachments.size)
                    assertEquals(1, route.detaches)
                }
            }
        }
        route.binding.retire()
    }

    @Test fun `unqualified display times out and cannot attach on a late signal`() = runTest {
        val route = Route(this)
        val claim = route.registry.claim(route.id, 7)!!
        claim.updateDisplay(route.surface, false)
        val error = assertFailsWith<YlBoundaryException> { route.registry.acknowledge(route.command) }
        assertEquals(YlFailureKind.DRM_PROTECTION_INSUFFICIENT, error.kind)
        assertEquals(5000L, currentTime)
        claim.updateDisplay(route.surface, true)
        runCurrent()
        assertTrue(route.attachments.isEmpty())
        assertEquals(0, route.detaches)
        route.binding.retire()
    }

    @Test fun `loss during worker attach fences old revision until protection returns`() = runTest {
        val route = Route(this)
        val claim = route.registry.claim(route.id, 7)!!
        val ack = async { route.registry.acknowledge(route.command) }
        route.hold = CompletableDeferred()
        claim.updateDisplay(route.surface, true)
        runCurrent()
        val old = route.binding.outputIdentity
        claim.updateDisplay(route.surface, false)
        assertEquals(1, route.detaches)
        route.hold!!.complete(Unit)
        runCurrent()
        assertTrue(route.attachments.isEmpty())
        assertFalse(ack.isCompleted)
        claim.updateDisplay(route.surface, true)
        runCurrent()
        assertEquals(route.attachments.single().generation, ack.await().revision)
        assertNotEquals(old, route.binding.outputIdentity)
        assertTrue(route.failures.isEmpty())
        route.binding.retire()
    }

    @Test fun `old timeout cannot dispose a replacement with the same view id`() = runTest {
        val route = Route(this)
        val old = route.registry.claim(route.id, 7)!!
        old.updateDisplay(route.surface, false)
        val pending = async { assertFailsWith<YlBoundaryException> { route.registry.acknowledge(route.command) } }
        runCurrent()
        old.dispose()
        val replacement = route.registry.claim(route.id, 7)!!
        assertEquals(YlFailureKind.SESSION_STALE, pending.await().kind)
        replacement.updateDisplay(route.surface, true)
        assertTrue(route.registry.acknowledge(route.command).attached)
        assertEquals(1, route.attachments.size)
        route.binding.retire()
    }

    @Test fun `display removal while suspended prevents a resume from using the old holder`() = runTest {
        val route = Route(this)
        val claim = route.registry.claim(route.id, 7)!!
        claim.updateDisplay(route.surface, true)
        assertTrue(route.registry.acknowledge(route.command).attached)
        route.binding.suspendPresentation()
        runCurrent()
        claim.updateDisplay(route.surface, false)
        route.binding.resumePresentation()
        runCurrent()
        assertEquals(1, route.detaches)
        assertEquals(1, route.attachments.size)
        assertEquals(listOf(YlFailureKind.DRM_PROTECTION_INSUFFICIENT), route.failures)
        route.binding.retire()
    }
}
