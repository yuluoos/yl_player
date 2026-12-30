package dev.ylplayer.yl_player_android

import android.app.ActivityManager
import android.content.Context
import android.content.res.Configuration
import android.os.Build
import android.os.Process
import android.util.DisplayMetrics
import android.view.WindowManager

// Drivers inject the SDK level in JVM tests. Production callers supply Build.VERSION.SDK_INT.
// Keep the threshold at the framework call site so Lint can check it against each API.
@androidx.annotation.ChecksSdkIntAtLeast(parameter = 0)
internal fun supportsAndroidApi(minimum: Int, deviceApi: Int): Boolean = deviceApi >= minimum

internal data class YlAndroidDeviceProfile(
    val signals: YlDeviceSignals,
    val tier: YlDeviceTier,
    val displayWidth: Int?,
    val displayHeight: Int?,
    val displayRefreshRate: Double?,
    val isTelevision: Boolean = false,
) {
    val videoEnvelope: YlVideoEnvelope
        // A TV's process/memory tier controls buffering, not its hardware video size.
        // Media3 still rejects formats beyond the selected decoder's capabilities.
        get() = if (isTelevision) YlVideoEnvelope(null, null, displayRefreshRate)
            else videoEnvelope(tier, displayRefreshRate)

    companion object {
        @Suppress("DEPRECATION")
        fun collect(context: Context): YlAndroidDeviceProfile {
            val activityManager = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
            val memoryInfo = activityManager?.let {
                ActivityManager.MemoryInfo().also(it::getMemoryInfo)
            }
            val signals = YlDeviceSignals(
                totalMemoryBytes = memoryInfo?.totalMem?.takeIf { it > 0 },
                memoryClassMb = activityManager?.memoryClass ?: 0,
                is64Bit = Process.is64Bit(),
                apiLevel = Build.VERSION.SDK_INT,
            )
            val windowManager = context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager
            val display = windowManager?.defaultDisplay
            val metrics = display?.let {
                DisplayMetrics().also(it::getRealMetrics)
            }
            return YlAndroidDeviceProfile(
                signals = signals,
                tier = YlPlaybackPolicy.classifyDevice(signals),
                displayWidth = metrics?.widthPixels?.takeIf { it > 0 },
                displayHeight = metrics?.heightPixels?.takeIf { it > 0 },
                displayRefreshRate = display?.refreshRate?.toDouble()?.takeIf { it > 0.0 },
                isTelevision = (context.resources.configuration.uiMode and
                    Configuration.UI_MODE_TYPE_MASK) == Configuration.UI_MODE_TYPE_TELEVISION,
            )
        }
    }
}
