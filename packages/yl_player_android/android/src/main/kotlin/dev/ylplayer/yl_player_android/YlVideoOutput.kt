package dev.ylplayer.yl_player_android

import android.view.Surface
import io.flutter.view.TextureRegistry

internal class YlVideoOutput(
    private val texture: TextureRegistry.SurfaceTextureEntry,
    private val ownsTexture: Boolean = true,
    val nativeView: YlNativeViewBinding? = null,
    val acquireSessionView: (() -> YlNativeViewBinding)? = null,
    private val releaseNativeView: () -> Unit = {},
) : YlSessionVideoOutput {
    private val tracker = YlSurfaceGeneration()
    private var surface: Surface? = null
    private val replacedSurfaces = mutableMapOf<Surface, Surface>()
    private var bufferWidth = 0
    private var bufferHeight = 0
    private var disposed = false

    override val identity: YlOutputIdentity get() = YlOutputIdentity(tracker.generation, true)

    fun advanceNativeGeneration(): YlOutputIdentity {
        tracker.rebuild()
        return identity
    }

    /** The Surface receives Media3's rendered dimensions, before logical PAR/View transforms. */
    fun updateGeometry(geometry: dev.ylplayer.yl_player_android.pigeon.AndroidVideoGeometryMessage?) {
        geometry?.displaySize?.let { resize(it.width.toInt(), it.height.toInt()) }
    }

    // Main looper only. SurfaceTextureEntry remains registry-owned in the v2 path.
    private fun wrapTexture() = Surface(texture.surfaceTexture()).also {
        YlVideoSurfaceSize.update(it, bufferWidth, bufferHeight)
    }

    fun borrowSurface(): Surface = surface ?: wrapTexture().also { surface = it }
    // A foreground callback may reattach the retained old output before worker installation.
    // Keep its wrapper alive until installation acknowledges the ownership handoff.
    fun recreateBorrowedSurface(): Surface {
        val replacement = wrapTexture()
        surface?.let { replacedSurfaces[replacement] = it }
        surface = replacement
        tracker.rebuild()
        return replacement
    }

    fun acknowledgeReplacement(replacement: Surface) {
        replacedSurfaces.remove(replacement)?.release()
    }
    override fun release() { dispose {} }

    val surfaceRebuildCount: Int
        get() = tracker.rebuildCount

    val generation: Long
        get() = tracker.generation

    fun attach(
        expectedSourceGeneration: Long,
        currentSourceGeneration: Long,
        consumer: (Surface) -> Unit,
    ): Boolean {
        val expectedSurfaceGeneration = if (surface == null) tracker.rebuild() else tracker.generation
        if (!tracker.canAttach(expectedSurfaceGeneration, expectedSourceGeneration, currentSourceGeneration)) {
            return false
        }
        val output = surface ?: wrapTexture().also { surface = it }
        consumer(output)
        return true
    }

    fun detach(clear: (Surface) -> Unit) {
        val output = surface ?: return
        clear(output)
        output.release()
        surface = null
        tracker.invalidate()
    }

    fun rebuild(
        expectedSourceGeneration: Long,
        currentSourceGeneration: Long,
        clear: (Surface) -> Unit,
        consumer: (Surface) -> Unit,
    ): Boolean {
        surface?.let {
            clear(it)
            it.release()
            surface = null
        }
        val expectedSurfaceGeneration = tracker.rebuild()
        if (!tracker.canAttach(expectedSurfaceGeneration, expectedSourceGeneration, currentSourceGeneration)) {
            return false
        }
        val output = wrapTexture()
        surface = output
        consumer(output)
        return true
    }

    fun resize(width: Int, height: Int) {
        if (disposed || width <= 0 || height <= 0) return
        texture.surfaceTexture().setDefaultBufferSize(width, height)
        bufferWidth = width
        bufferHeight = height
        surface?.let { YlVideoSurfaceSize.update(it, width, height) }
    }

    fun dispose(clear: (Surface) -> Unit) {
        if (disposed || !tracker.dispose()) return
        disposed = true
        surface?.let {
            clear(it)
            it.release()
        }
        surface = null
        // Unacknowledged replacements remain retained until the session has safely closed.
        replacedSurfaces.values.forEach { it.release() }
        replacedSurfaces.clear()
        releaseNativeView()
        if (ownsTexture) texture.release()
    }
}

/** Main-owned detach/recreate/install orchestration; native steps acknowledge through suspend ports. */
internal suspend fun replacePublicVideoOutput(
    output: YlVideoOutput,
    canRebuild: suspend () -> Boolean,
    detach: suspend () -> Unit,
    install: suspend (Surface, YlOutputIdentity) -> Unit,
) {
    if (!canRebuild()) return
    detach()
    val surface = output.recreateBorrowedSurface()
    install(surface, output.identity)
    output.acknowledgeReplacement(surface)
}
