package app.alextran.immich.cast

import android.annotation.SuppressLint
import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.SocketAddress
import java.net.SocketTimeoutException
import java.util.concurrent.Executors

private const val TAG = "CastKeepAlivePlugin"
private const val CHANNEL = "immich/cast_keep_alive"
private const val SSDP_ADDRESS = "239.255.255.250"
private const val SSDP_PORT = 1900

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
  private val executor = Executors.newSingleThreadExecutor()
  private val main = Handler(Looper.getMainLooper())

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
      "ssdpSearch" -> {
        val timeoutMs = call.argument<Int>("timeoutMs") ?: 3000
        val targets = call.argument<List<String>>("targets") ?: listOf("urn:schemas-upnp-org:device:MediaRenderer:1")
        executor.execute {
          val locations = try {
            ssdpSearch(targets, timeoutMs)
          } catch (e: Exception) {
            Log.w(TAG, "SSDP search failed", e)
            emptyList()
          }
          main.post { result.success(locations) }
        }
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

  /**
   * Searches for UPnP devices with sockets bound to the Wi-Fi/Ethernet network. With a VPN such as
   * Tailscale on, Android sends the app's traffic, multicast included, into the tunnel whatever
   * local address a socket is bound to, so the TV never sees a search sent from Dart.
   */
  private fun ssdpSearch(targets: List<String>, timeoutMs: Int): List<String> {
    val ctx = context ?: return emptyList()
    val connectivity = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    @Suppress("DEPRECATION")
    val networks = connectivity.allNetworks.filter { network ->
      val caps = connectivity.getNetworkCapabilities(network) ?: return@filter false
      !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) &&
        (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))
    }

    val locations = LinkedHashSet<String>()
    val group = InetAddress.getByName(SSDP_ADDRESS)
    for (network in networks) {
      DatagramSocket(null as SocketAddress?).use { socket ->
        socket.reuseAddress = true
        socket.bind(InetSocketAddress(0))
        network.bindSocket(socket)
        socket.soTimeout = 200

        val buffer = ByteArray(4096)
        val deadline = System.currentTimeMillis() + timeoutMs
        var nextSend = 0L
        var sends = 0
        while (System.currentTimeMillis() < deadline) {
          // UDP is unreliable, repeat the search a few times
          if (sends < 3 && System.currentTimeMillis() >= nextSend) {
            for (target in targets) {
              val message = "M-SEARCH * HTTP/1.1\r\n" +
                "HOST: $SSDP_ADDRESS:$SSDP_PORT\r\n" +
                "MAN: \"ssdp:discover\"\r\n" +
                "MX: 2\r\n" +
                "ST: $target\r\n\r\n"
              val bytes = message.toByteArray()
              try {
                socket.send(DatagramPacket(bytes, bytes.size, group, SSDP_PORT))
              } catch (e: Exception) {
                Log.d(TAG, "SSDP send failed on $network", e)
              }
            }
            sends++
            nextSend = System.currentTimeMillis() + 300
          }
          try {
            val packet = DatagramPacket(buffer, buffer.size)
            socket.receive(packet)
            val text = String(packet.data, 0, packet.length)
            text.lineSequence()
              .firstOrNull { it.startsWith("location:", ignoreCase = true) }
              ?.substringAfter(':')
              ?.trim()
              ?.takeIf { it.startsWith("http") }
              ?.let { locations.add(it) }
          } catch (e: SocketTimeoutException) {
            // keep waiting until the deadline
          }
        }
      }
    }
    Log.i(TAG, "Native SSDP search found ${locations.size} description(s) on ${networks.size} network(s)")
    return locations.toList()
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
