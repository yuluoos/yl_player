package dev.ylplayer.yl_player_android

import android.content.Context
import android.graphics.Color
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.widget.FrameLayout
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

/** Explicit hybrid composition keeps native video beneath Flutter controls. */
internal class YlNativeViewFactory(private var registry: YlNativeViewRegistry) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    fun bind(registry: YlNativeViewRegistry) { this.registry = registry }
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val root = FrameLayout(context)
        root.setBackgroundColor(Color.BLACK)
        val textureId = when (val value = (args as? Map<*, *>)?.get("textureId")) {
            is Int -> value.toLong()
            is Long -> value
            else -> null
        }
        val binding = textureId?.let(registry::get)
        if (binding == null) return object : PlatformView {
            override fun getView(): View = root
            override fun dispose() {}
        }
        var detachCallback: (() -> Unit)? = null
        binding.claimWhenAvailable(viewId) {
            val video = SurfaceView(context)
            binding.onSize = { video.holder.setFixedSize(it.width, it.height) }
            binding.bufferSize?.let { binding.onSize?.invoke(it) }
            val cover = View(context).apply { setBackgroundColor(Color.BLACK) }
            binding.onHidden = { cover.visibility = View.VISIBLE }
            binding.onFrame = { cover.visibility = View.INVISIBLE }
            val callback = object : SurfaceHolder.Callback {
                override fun surfaceCreated(holder: SurfaceHolder) { binding.available(viewId, holder.surface, video.display?.displayId) }
                override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                    YlVideoSurfaceSize.update(holder.surface, width, height)
                    val displayId = video.display?.displayId
                    if (displayId != binding.displayId) binding.available(viewId, holder.surface, displayId)
                }
                override fun surfaceDestroyed(holder: SurfaceHolder) { binding.destroyed(viewId) }
            }
            video.holder.addCallback(callback)
            detachCallback = { video.holder.removeCallback(callback) }
            root.addView(video, FrameLayout.LayoutParams(-1, -1))
            root.addView(cover, FrameLayout.LayoutParams(-1, -1))
        }
        return object : PlatformView {
            private var disposed = false
            override fun getView(): View = root
            override fun dispose() {
                if (disposed) return
                disposed = true
                detachCallback?.invoke()
                binding.disposeView(viewId) // Surface belongs to the holder.
            }
        }
    }
    companion object { const val TYPE = "yl_player_android/native_video" }
}
