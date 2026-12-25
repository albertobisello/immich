package app.alextran.immich.cast

import android.annotation.SuppressLint
import android.content.Context
import android.net.wifi.WifiManager
import android.os.Build
import android.os.PowerManager
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

private const val TAG = "CastKeepAlivePlugin"
private const val CHANNEL = "immich/cast_keep_alive"

/**
 * Keeps the phone's CPU and Wi-Fi at full speed while it streams media to a DLNA TV.
 *
 * The TV downloads photos and videos from an HTTP server inside the app, so Wi-Fi power saving or a
 * sleeping CPU (screen off, app in background) starves the TV and playback stops.
 */
class CastKeepAlivePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
  private var context: Context? = null
  private var channel: MethodChannel? = null
  private var wifiLock: WifiManager.WifiLock? = null
  private var wakeLock: PowerManager.WakeLock? = null
  private var multicastLock: WifiManager.MulticastLock? = null

  override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    context = binding.applicationContext
    channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
  }

  override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    release()
    setMulticast(false)
    channel?.setMethodCallHandler(null)
    channel = null
    context = null
  }

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      "acquire" -> {
        acquire()
        result.success(null)
      }
      "release" -> {
        release()
        result.success(null)
      }
      // Many phones drop multicast packets while the screen is idle unless an app holds this lock,
      // which makes SSDP discovery of the TV hit or miss
      "multicastAcquire" -> {
        setMulticast(true)
        result.success(null)
      }
      "multicastRelease" -> {
        setMulticast(false)
        result.success(null)
      }
      else -> result.notImplemented()
    }
  }

  @SuppressLint("WakelockTimeout")
  private fun acquire() {
    val ctx = context ?: return
    try {
      if (wifiLock == null) {
        val wifi = ctx.getSystemService(Context.WIFI_SERVICE) as WifiManager
        @Suppress("DEPRECATION")
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
          WifiManager.WIFI_MODE_FULL_LOW_LATENCY
        } else {
          WifiManager.WIFI_MODE_FULL_HIGH_PERF
        }
        wifiLock = wifi.createWifiLock(mode, "immich:cast").apply {
          setReferenceCounted(false)
          acquire()
        }
      }
      if (wakeLock == null) {
        val power = ctx.getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "immich:cast").apply {
          setReferenceCounted(false)
          acquire()
        }
      }
    } catch (e: Exception) {
      Log.w(TAG, "Failed to keep Wi-Fi awake for casting", e)
    }
  }

  private fun setMulticast(enable: Boolean) {
    try {
      if (enable && multicastLock == null) {
        val wifi = context?.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return
        multicastLock = wifi.createMulticastLock("immich:cast-discovery").apply {
          setReferenceCounted(false)
          acquire()
        }
      } else if (!enable) {
        multicastLock?.takeIf { it.isHeld }?.release()
        multicastLock = null
      }
    } catch (e: Exception) {
      Log.w(TAG, "Failed to toggle the multicast lock", e)
    }
  }

  private fun release() {
    try {
      wifiLock?.takeIf { it.isHeld }?.release()
      wakeLock?.takeIf { it.isHeld }?.release()
    } catch (e: Exception) {
      Log.w(TAG, "Failed to release cast locks", e)
    }
    wifiLock = null
    wakeLock = null
  }
}
