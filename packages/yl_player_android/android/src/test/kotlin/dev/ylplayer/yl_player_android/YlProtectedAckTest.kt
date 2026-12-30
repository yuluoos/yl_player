package dev.ylplayer.yl_player_android

import android.view.Surface
import dev.ylplayer.yl_player_android.pigeon.AndroidProtectedViewCommand
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.*
import org.mockito.Mockito.mock
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class YlProtectedAckTest {
    private class Route(scope: TestScope) : YlProtectedOutputPort {
        val registry = YlProtectedViewRegistry(StandardTestDispatcher(scope.testScheduler), {})
        val id = registry.nextIdentity(5, "protected")
        val command = AndroidProtectedViewCommand(id.wire(), 8)
        val failures = mutableListOf<YlFailureKind>()
        var afterFailure: () -> Unit = {}
        val binding = registry.register(id, this) { failures += it; afterFailure() }.apply { commit() }
        val claim = registry.claim(id, 8)!!
        val surface = mock(Surface::class.java)
        var error: YlFailureKind? = null
        var attempts = 0

        override suspend fun attach(surface: Surface, identity: YlOutputIdentity, isCurrent: () -> Boolean) {
            attempts++
            error?.let { throw YlBoundaryException(it) }
        }
        override suspend fun park() {}
        override fun detachBeforeDestroy() {}
        suspend fun awaitFailure() = assertFailsWith<YlBoundaryException> { registry.acknowledge(command) }.kind
    }

    @Test fun rejectionBeforeHostRequestPreservesCauseWithoutWaiting() = runTest {
        val route = Route(this)
        route.error = YlFailureKind.DOLBY_VISION_UNSUPPORTED
        route.claim.available(route.surface)
        runCurrent()
        assertEquals(route.error, route.awaitFailure())
        assertEquals(0L, currentTime)
        route.claim.destroyed()
        route.claim.available(route.surface)
        runCurrent()
        assertEquals(1, route.attempts)
        assertEquals(listOf(route.error), route.failures)
        route.binding.retire()
    }

    @Test fun workerFailureSurvivesImmediateSessionRetirement() = runTest {
        val route = Route(this)
        val failure = async { route.awaitFailure() }
        runCurrent()
        route.afterFailure = route.binding::retire
        route.error = YlFailureKind.RESOURCE_EXHAUSTED
        route.claim.available(route.surface)
        assertEquals(route.error, failure.await())
        assertEquals(0L, currentTime)
    }

    @Test fun retiredWaiterSettlesBeforeFlutterDeadlineEvenWithoutReplacement() = runTest {
        val route = Route(this)
        val failure = async { route.awaitFailure() }
        runCurrent()
        route.binding.retire()
        assertEquals(YlFailureKind.SESSION_STALE, failure.await())
        assertEquals(0L, currentTime)
        assertTrue(route.failures.isEmpty())
    }
}
