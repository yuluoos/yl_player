package dev.ylplayer.yl_player_example

import android.app.Activity
import android.app.Application
import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.AudioTrack
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Surface
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.audio.AudioTrackAudioOutput
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.audio.ForwardingAudioOutput
import androidx.media3.exoplayer.audio.ForwardingAudioSink
import androidx.media3.exoplayer.audio.MediaCodecAudioRenderer
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference
import java.util.WeakHashMap
import java.util.concurrent.atomic.AtomicBoolean

/** Debug APK only. Observes Media3 callbacks and supports an opt-in per-player audio route test. */
class FrameObservationProvider : ContentProvider(), Application.ActivityLifecycleCallbacks {
    private val observations = WeakHashMap<Activity, FrameObservation>()
    override fun onCreate(): Boolean {
        (context!!.applicationContext as Application).registerActivityLifecycleCallbacks(this)
        return true
    }
    private fun attach(activity: Activity) {
        if (observations.containsKey(activity)) return
        if (activity !is FlutterActivity) return
        val engine = FlutterActivity::class.java.getDeclaredMethod("getFlutterEngine")
            .apply { isAccessible = true }.invoke(activity) as? FlutterEngine
        engine?.let {
            observations[activity] = FrameObservation(it, activity.getSystemService(AudioManager::class.java))
        }
    }
    override fun onActivityDestroyed(activity: Activity) { observations.remove(activity)?.close() }
    override fun onActivityCreated(activity: Activity, state: Bundle?) = Unit
    override fun onActivityStarted(activity: Activity) = attach(activity)
    override fun onActivityResumed(activity: Activity) = Unit
    override fun onActivityPaused(activity: Activity) = Unit
    override fun onActivityStopped(activity: Activity) = Unit
    override fun onActivitySaveInstanceState(activity: Activity, state: Bundle) = Unit
    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
private class FrameObservation(private val flutter: FlutterEngine, private val audio: AudioManager) {
    private val main = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(flutter.dartExecutor.binaryMessenger, "yl_player_example/debug/frame_observation")
    private val watched = mutableListOf<WeakReference<Any>>()
    private var attached: Attached? = null
    @Volatile private var closed = false
    init {
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "install" -> install(call.argument<String>("previousSession")!!, false, result)
                    "installActive" -> install(call.argument<String>("sessionId")!!, true, result)
                    "watchRelease" -> install(call.argument<String>("sessionId")!!, true, result, watchOnly = true)
                    "resources" -> result.success(resources(call.argument<Boolean>("collect") == true))
                    "clockMs" -> result.success(android.os.SystemClock.elapsedRealtime())
                    "a2dpAvailable" -> result.success(a2dpAvailable())
                    // Only the attached test player's output preference changes.
                    // A null preference restores the system-selected route.
                    "preferSpeaker" -> {
                        val current = checkNotNull(attached)
                        val speaker = if (call.arguments == true) {
                            audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                                .first { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
                        } else null
                        onWorker(current.handler, result) {
                            current.player.setPreferredAudioDevice(speaker)
                            null
                        }
                    }
                    "audioRoute" -> {
                        val current = checkNotNull(attached)
                        onWorker(Handler(current.player.playbackLooper), result) {
                            audioRoute(current.player)
                        }
                    }
                    "playbackOutput" -> {
                        val current = checkNotNull(attached)
                        onWorker(current.handler, result) {
                            val player = current.player
                            val selector = player.trackSelector as androidx.media3.exoplayer.trackselection.DefaultTrackSelector
                            val counters = player.videoDecoderCounters
                            counters?.ensureUpdated()
                            mapOf("requested" to selector.parameters.tunnelingEnabled,
                                "clockMs" to android.os.SystemClock.elapsedRealtime(),
                                "positionMs" to player.currentPosition,
                                "bufferedMs" to player.totalBufferedDuration,
                                "enabled" to player.isTunnelingEnabled,
                                "rendered" to counters?.renderedOutputBufferCount,
                                "dropped" to counters?.droppedBufferCount)
                        }
                    }
                    "bufferBudget" -> {
                        val current = checkNotNull(attached)
                        onWorker(current.handler, result) { current.bufferBudget() }
                    }
                    "read" -> {
                        val current = checkNotNull(attached)
                        onWorker(current.handler, result) { current.records.toList() }
                    }
                    "remove" -> {
                        val current = attached
                        attached = null
                        if (current == null || !current.handler.looper.thread.isAlive) result.success(null)
                        else onWorker(current.handler, result) { current.player.removeAnalyticsListener(current.listener); null }
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Throwable) { result.error("observation.setup", error.javaClass.simpleName, null) }
        }
    }
    @Suppress("UNCHECKED_CAST")
    private fun registry(): Any {
        check(attached == null && !closed)
        val pluginType = Class.forName("dev.ylplayer.yl_player_android.YlPlayerAndroidPlugin") as Class<out FlutterPlugin>
        val plugin = checkNotNull(flutter.plugins.get(pluginType))
        return field(plugin, "registry")!!
    }

    // A paused track has no routed device. Observe headset availability
    // independently while waiting for an explicit resume.
    private fun a2dpAvailable() = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        .any { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP }

    // Inspect the routed track, not the requested device. The sink and
    // forwarding fields belong to the pinned Media3 1.11 debug dependency.
    private fun audioRoute(player: ExoPlayer): Map<String, Any>? {
        val renderers = field(player, "renderers") as Array<*>
        val renderer = renderers.filterIsInstance<MediaCodecAudioRenderer>().single()
        val wrapped = field(renderer, "audioSink")!!
        val sink = if (wrapped is ForwardingAudioSink) {
            ForwardingAudioSink::class.java.getDeclaredField("sink").apply { isAccessible = true }.get(wrapped)
        } else wrapped
        val output = field(sink as DefaultAudioSink, "audioOutput") ?: return null
        val base = if (output is ForwardingAudioOutput) {
            ForwardingAudioOutput::class.java.getDeclaredField("audioOutput").apply { isAccessible = true }.get(output)
        } else output
        val track = (base as AudioTrackAudioOutput).audioTrack
        if (track.playState != AudioTrack.PLAYSTATE_PLAYING) return null
        val route = when (track.routedDevice?.type) {
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "a2dp"
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
            else -> "other"
        }
        return mapOf("route" to route, "a2dpAvailable" to a2dpAvailable(),
            "head" to (track.playbackHeadPosition.toLong() and 0xffffffffL),
            "underruns" to track.underrunCount, "rate" to track.playbackParams.speed.toDouble())
    }

    private fun resources(collect: Boolean): Map<String, Any> {
        val registry = registry()
        val runtime = Runtime.getRuntime()
        if (collect) runtime.gc()
        return mapOf(
            "players" to (field(registry, "players") as Map<*, *>).size,
            "closing" to (field(registry, "closing") as Map<*, *>).size,
            "watched" to watched.size,
            "reachable" to watched.count { it.get() != null },
            "pssKiB" to android.os.Debug.getPss(),
            "nativeBytes" to android.os.Debug.getNativeHeapAllocatedSize(),
            "javaBytes" to runtime.totalMemory() - runtime.freeMemory(),
            "fds" to (java.io.File("/proc/self/fd").list()?.size ?: -1),
            "threads" to (java.io.File("/proc/self/task").list()?.size ?: -1),
        )
    }

    private fun install(previousSession: String, activeMode: Boolean, result: MethodChannel.Result, watchOnly: Boolean = false) {
        val registry = registry()
        val hosts = (field(registry, "players") as Map<*, *>).values
        val session = hosts.map { field(it!!, "session")!! }.single {
            val active = field(it, "active")
            active != null && field(field(active, "identity")!!, "sessionId") == previousSession
        }
        val engine = checkNotNull(if (activeMode) field(field(session, "active")!!, "engine") else field(session, "candidateEngine"))
        val id = field(field(engine, "identity")!!, "sessionId") as String
        val observedEngine = if (
            engine.javaClass.name == "dev.ylplayer.yl_player_android.YlManagedAndroidEngine"
        ) checkNotNull(field(engine, "current")) else engine
        // Deferred completion safely publishes the immutable worker holder. No looper wait.
        val deferred = field(observedEngine, "worker")!!
        val worker = deferred.javaClass.getMethod("getCompleted").apply { isAccessible = true }.invoke(deferred)
        val handler = field(worker, "handler") as Handler
        onWorker(handler, result) {
            check(!closed)
            val core = field(observedEngine, "core")!!
            val player = field(core, "exoPlayer") as ExoPlayer
            if (watchOnly) {
                // Publish on the main looper before delivering the method result.
                // Do not attach an analytics listener or retain a player in this mode.
                val references = listOf(observedEngine, core, player).map { WeakReference<Any>(it) }
                main.post { watched.addAll(references) }
                return@onWorker references.size
            }
            val privateSurface = field(field(observedEngine, "privateOutput")!!, "surface") as Surface
            val records = ArrayList<Map<String, Any>>()
            fun record(value: Map<String, Any>) {
                val limit = if (activeMode) 64 else 32
                if (records.size < limit) records += value
                else if (records.size == limit) records += mapOf("kind" to "overflow")
            }
            var decoderSeen = false
            val listener = object : AnalyticsListener {
                override fun onVideoDecoderInitialized(time: AnalyticsListener.EventTime, name: String, initializedTimestampMs: Long, initializationDurationMs: Long) {
                    decoderSeen = true
                    record(mapOf("kind" to "decoder", "sessionId" to id, "timeMs" to initializedTimestampMs, "decoder" to name))
                }
                override fun onRenderedFirstFrame(time: AnalyticsListener.EventTime, output: Any, renderTimeMs: Long) {
                    try {
                    val book = field(core, "videoOutput")!!
                    val currentSurface = field(book, "renderSurface")
                    val identity = field(book, "identity")!!
                    record(mapOf("kind" to "frame", "sessionId" to id, "timeMs" to renderTimeMs,
                        "surfaceId" to System.identityHashCode(output), "private" to (output === privateSurface),
                        "matchesCurrentSurface" to (output === currentSurface),
                        "public" to (field(identity, "isPublic") as Boolean), "decoderSeen" to decoderSeen))
                    } catch (error: Throwable) {
                        record(mapOf("kind" to "observationError", "error" to error.javaClass.simpleName))
                    }
                }
            }
            player.addAnalyticsListener(listener)
            val value = Attached(handler, player, listener, records) {
                val control = checkNotNull(field(core, "loadControl"))
                val allocator = field(control, "allocator") as androidx.media3.exoplayer.upstream.Allocator
                val normal = checkNotNull(field(control, "normalProfile"))
                val process = android.app.ActivityManager.RunningAppProcessInfo()
                android.app.ActivityManager.getMyMemoryState(process)
                mapOf("normalBytes" to field(normal, "targetBufferBytes") as Int,
                    "lastTrimLevel" to process.lastTrimLevel,
                    "targetBytes" to control.javaClass.getMethod("getTargetBufferBytes").invoke(control) as Int,
                    "allocatedBytes" to allocator.totalBytesAllocated)
            }
            main.post { if (closed) handler.post { player.removeAnalyticsListener(listener) } else attached = value }
            mapOf("sessionId" to id, "privateSurfaceId" to System.identityHashCode(privateSurface))
        }
    }
    private fun onWorker(handler: Handler, result: MethodChannel.Result, action: () -> Any?) {
        val completed = AtomicBoolean()
        val timeout = Runnable { if (completed.compareAndSet(false, true)) result.error("observation.timeout", "Worker observation deadline", null) }
        main.postDelayed(timeout, 3000)
        val accepted = handler.post {
            if (completed.get()) return@post
            val outcome = runCatching(action)
            main.post {
                if (completed.compareAndSet(false, true)) {
                    main.removeCallbacks(timeout)
                    outcome.fold(result::success) { result.error("observation.failed", it.javaClass.simpleName, null) }
                }
            }
        }
        if (!accepted && completed.compareAndSet(false, true)) { main.removeCallbacks(timeout); result.error("observation.released", "Worker already released", null) }
    }
    fun close() {
        closed = true
        channel.setMethodCallHandler(null)
        val current = attached
        attached = null
        current?.handler?.post { current.player.removeAnalyticsListener(current.listener) }
    }
    private data class Attached(val handler: Handler, val player: ExoPlayer, val listener: AnalyticsListener, val records: ArrayList<Map<String, Any>>, val bufferBudget: () -> Map<String, Int>)
}

private fun field(owner: Any, name: String): Any? = owner.javaClass.getDeclaredField(name).apply { isAccessible = true }.get(owner)
