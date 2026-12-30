@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package dev.ylplayer.yl_player_android

import android.graphics.ImageFormat
import android.media.Image
import android.media.MediaCodec
import android.opengl.EGL14
import android.opengl.GLES30.*
import android.view.Surface
import androidx.media3.common.C
import androidx.media3.common.util.GlProgram
import androidx.media3.common.util.GlUtil

/**
 * The qualified dav1d decoder reports BT.709 but its direct SD Surface path
 * produces BT.601 RGB. Upload the decoder's planar samples before that conversion.
 * EGL stays on the video worker. Holder destruction on main fences only a
 * draw or attach already in progress. Both output surfaces are borrowed.
 */
internal class YlAv1Bt709Renderer(private val width: Int, private val height: Int, private var surface: Surface) :
    AutoCloseable {
    private var output: Output? = null

    private var holder: Surface? = null
    private var onShown: (() -> Unit)? = null
    private var windowDirty = false
    private var hasFrame = false

    @Synchronized fun replaceSurface(next: Surface) {
        surface = next
        if (holder == null) {
            windowDirty = true
            redraw()
        }
    }

    @Synchronized fun attach(next: Surface, current: () -> Boolean, shown: () -> Unit) {
        if (!current()) return
        holder = next
        onShown = shown
        windowDirty = true
        redraw()
    }

    @Synchronized fun detach() {
        holder = null
        onShown = null
        // The same Java Surface may wrap a different window on re-creation.
        windowDirty = true
    }

    fun invalidateFrame() { hasFrame = false }

    private fun redraw() {
        if (hasFrame) draw(null)
    }

    @Synchronized private fun draw(planes: Array<Image.Plane>?) {
        val target = output ?: Output().also { output = it }
        if (windowDirty) target.bindWindow()
        if (planes != null) target.upload(planes)
        target.swap()
        hasFrame = true
        onShown?.invoke()
        onShown = null
    }

    fun present(codec: MediaCodec, index: Int) {
        try {
            val image = codec.getOutputImage(index) ?: unsupported()
            image.use {
                val crop = it.cropRect
                if (it.format != ImageFormat.YUV_420_888 || crop.left != 0 || crop.top != 0 ||
                    crop.right != width || crop.bottom != height) unsupported()
                val planes = it.planes
                if (planes.size != 3) unsupported()
                draw(planes)
            }
        } finally {
            codec.releaseOutputBuffer(index, false)
        }
    }

    @Synchronized override fun close() {
        detach()
        hasFrame = false
        output?.close()
        output = null
    }

    private inner class Output : AutoCloseable {
        private val display = GlUtil.getDefaultEglDisplay()
        private var context = EGL14.EGL_NO_CONTEXT
        private var window = EGL14.EGL_NO_SURFACE
        private val textures = IntArray(3)

        init {
            try {
                context = GlUtil.createEglContext(EGL14.EGL_NO_CONTEXT, display, 3, GlUtil.EGL_CONFIG_ATTRIBUTES_RGBA_8888)
                bindWindow()
                val program = GlProgram(VERTEX, FRAGMENT)
                program.use()
                glPixelStorei(GL_UNPACK_ALIGNMENT, 1)
                glGenTextures(3, textures, 0)
                for (i in textures.indices) {
                    val divisor = if (i == 0) 1 else 2
                    glActiveTexture(GL_TEXTURE0 + i)
                    GlUtil.bindTexture(GL_TEXTURE_2D, textures[i], GL_LINEAR)
                    glTexStorage2D(GL_TEXTURE_2D, 1, GL_R8, width / divisor, height / divisor)
                    glUniform1i(program.getUniformLocation("plane$i"), i)
                }
                GlUtil.checkGlError()
            } catch (error: Throwable) {
                close()
                throw error
            }
        }

        // Keep the context and YUV planes so a remount while paused can
        // display the last frame without decoding or advancing the clock.
        fun bindWindow() {
            if (window != EGL14.EGL_NO_SURFACE) {
                if (!EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)) {
                    throw YlBoundaryException(YlFailureKind.PLATFORM_FAILURE)
                }
                GlUtil.destroyEglSurface(display, window)
                window = EGL14.EGL_NO_SURFACE
            }
            window = GlUtil.createEglSurface(display, holder ?: surface, C.COLOR_TRANSFER_SDR, false)
            GlUtil.focusEglSurface(display, context, window, width, height)
            windowDirty = false
        }

        fun upload(planes: Array<Image.Plane>) {
            for (i in textures.indices) {
                val plane = planes[i]
                val buffer = plane.buffer
                val divisor = if (i == 0) 1 else 2
                val w = width / divisor
                val h = height / divisor
                if (!buffer.isDirect || !validPlane(w, h, plane.pixelStride, plane.rowStride, buffer.remaining())) {
                    unsupported()
                }
                glActiveTexture(GL_TEXTURE0 + i)
                glPixelStorei(GL_UNPACK_ROW_LENGTH, plane.rowStride)
                glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, w, h, GL_RED, GL_UNSIGNED_BYTE, buffer)
            }
        }

        fun swap() {
            glDrawArrays(GL_TRIANGLES, 0, 3)
            GlUtil.checkGlError()
            if (!EGL14.eglSwapBuffers(display, window)) throw YlBoundaryException(YlFailureKind.PLATFORM_FAILURE)
        }

        override fun close() {
            // The unshared context owns the program and all three textures.
            runCatching { GlUtil.destroyEglContext(display, context) }
            runCatching { GlUtil.destroyEglSurface(display, window) }
            runCatching { GlUtil.terminate(display) }
        }
    }

    companion object {
        private fun unsupported(): Nothing = throw YlBoundaryException(YlFailureKind.DECODER_UNSUPPORTED)

        internal fun validPlane(width: Int, height: Int, step: Int, stride: Int, remaining: Int): Boolean =
            step == 1 && width > 0 && height > 0 && stride >= width &&
                (height - 1L) * stride + width <= remaining

        // A full-screen triangle, with image row zero at the top of the output.
        private const val VERTEX = """#version 300 es
            out vec2 uv;
            void main() {
                vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
                gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
                uv = vec2(p.x, 1.0 - p.y);
            }"""

        private const val FRAGMENT = """#version 300 es
            precision highp float;
            in vec2 uv;
            uniform sampler2D plane0;
            uniform sampler2D plane1;
            uniform sampler2D plane2;
            out vec4 color;
            void main() {
                float y = (255.0 * texture(plane0, uv).r - 16.0) / 219.0;
                float u = (255.0 * texture(plane1, uv).r - 128.0) / 224.0;
                float v = (255.0 * texture(plane2, uv).r - 128.0) / 224.0;
                color = vec4(y + 1.5748 * v, y - 0.187324 * u - 0.468124 * v, y + 1.8556 * u, 1.0);
            }"""
    }
}
