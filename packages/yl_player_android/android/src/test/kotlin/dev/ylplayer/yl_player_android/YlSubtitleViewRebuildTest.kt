package dev.ylplayer.yl_player_android

import android.view.Surface
import androidx.media3.common.Player
import dev.ylplayer.yl_player_android.pigeon.AndroidSourceKind
import kotlinx.coroutines.test.*
import org.mockito.Mockito.*
import kotlin.test.*

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class YlSubtitleViewRebuildTest {
    @Test fun `same frame replacement waits for detach and never reveals old surface`() = runTest {
        val binding = YlNativeViewBinding(StandardTestDispatcher(testScheduler))
        val order = mutableListOf<String>()
        val guards = mutableListOf<() -> Boolean>()
        val port = object : YlNativeOutputPort {
            override suspend fun attach(surface: Surface, current: () -> Boolean) {
                guards += current
                order += "attach"
            }
            override fun detachBeforeDestroy() { order += "detach" }
        }
        binding.bind(port)
        fun mount(id: Int) = binding.claimWhenAvailable(id) {
            order += "mount$id"
            binding.onFrame = { order += "frame$id" }
            binding.available(id, mock(Surface::class.java))
        }
        mount(1); runCurrent()
        mount(2); mount(3)
        binding.disposeView(2)
        assertEquals(listOf("mount1", "attach"), order)
        binding.disposeView(1)
        assertFalse(guards.single()())
        runCurrent()
        binding.destroyed(1)
        binding.frame(port)
        assertEquals(listOf("mount1", "attach", "detach", "mount3", "attach", "frame3"), order)
        mount(4)
        binding.release()
        binding.disposeView(3)
        assertFalse("mount4" in order)
        assertFalse(guards.last()())
    }

    @Test fun `paused local preview resets queued video only on seekable native handoff`() {
        for (scenario in listOf("paused", "playing", "network", "live", "unseekable", "initial", "texture", "ended")) {
            val input = if (scenario == "network") source() else source().copy(
                kind = AndroidSourceKind.FILE, locator = "/test.mp4")
            withCore(coreSource = input) { core, player, _ ->
                core.field("active", true)
                core.field("firstFrameRendered", scenario != "initial")
                `when`(player.playWhenReady).thenReturn(scenario == "playing")
                `when`(player.isCurrentMediaItemSeekable).thenReturn(scenario != "unseekable")
                `when`(player.isCurrentMediaItemLive).thenReturn(scenario == "live")
                `when`(player.playbackState).thenReturn(if (scenario == "ended") Player.STATE_ENDED else Player.STATE_READY)
                val holder = mock(Surface::class.java)
                val output = YlOutputIdentity(5, true)
                if (scenario == "texture") core.switchOutput(holder, output)
                else core.switchNativeOutput(holder, output)
                if (scenario == "paused") {
                    val ordered = inOrder(player)
                    ordered.verify(player).stop()
                    ordered.verify(player).setVideoSurface(holder)
                    ordered.verify(player).prepare()
                } else {
                    verify(player, never()).stop()
                    verify(player, never()).prepare()
                }
                verify(player, never()).play()
            }
        }
    }
}
