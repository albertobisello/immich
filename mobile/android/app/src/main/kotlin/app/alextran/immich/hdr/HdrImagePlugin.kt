package app.alextran.immich.hdr

import android.app.Activity
import android.content.ContentUris
import android.content.Context
import android.content.pm.ActivityInfo
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.ImageDecoder
import android.graphics.Matrix
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore.Images
import android.util.Log
import android.view.View
import android.widget.ImageView
import androidx.annotation.RequiresApi
import app.alextran.immich.NativeBuffer
import app.alextran.immich.images.ImageFetcherManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.roundToInt

private const val TAG = "HdrImagePlugin"
private const val CHANNEL = "immich/hdr_image"
const val HDR_VIEW_TYPE = "immich/hdr_image_view"

// Long side of the decoded HDR bitmap. Big enough to stay sharp when zooming in on a phone screen,
// small enough to keep the bitmap (plus its gain map) well within memory.
private const val MAX_DECODE_SIZE = 4096

/**
 * Shows Ultra HDR photos (JPEG/HEIC with a gain map) in real HDR in the full screen viewer.
 *
 * Flutter only renders SDR, so the viewer stacks a native [ImageView] on top of the Flutter image.
 * Android's own renderer applies the gain map once the window is switched to
 * [ActivityInfo.COLOR_MODE_HDR]. Dart keeps the native view aligned with the PhotoView zoom/pan via
 * `setTransform`. Needs Android 14 (gain maps and HDR color mode).
 */
class HdrImagePlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
  private var context: Context? = null
  private var activity: Activity? = null
  private var channel: MethodChannel? = null
  private val decoder = Executors.newSingleThreadExecutor()
  private val main = Handler(Looper.getMainLooper())

  // Decoded HDR bitmaps by local asset id, waiting for (or shown by) a platform view.
  private val bitmaps = LinkedHashMap<String, Bitmap>()
  private val views = HashMap<Int, HdrImageView>()

  override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    context = binding.applicationContext
    channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    binding.platformViewRegistry.registerViewFactory(HDR_VIEW_TYPE, Factory())
  }

  override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    channel?.setMethodCallHandler(null)
    channel = null
    context = null
    synchronized(bitmaps) { bitmaps.clear() }
  }

  override fun onAttachedToActivity(binding: ActivityPluginBinding) {
    activity = binding.activity
  }

  override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
    activity = binding.activity
    updateColorMode()
  }

  override fun onDetachedFromActivityForConfigChanges() {
    activity = null
  }

  override fun onDetachedFromActivity() {
    activity = null
  }

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    when (call.method) {
      "isSupported" -> result.success(isSupported())
      "prepare" -> {
        val localId = call.argument<String>("localId")
        val url = call.argument<String>("url")
        if ((localId == null && url == null) || !isSupported() ||
          Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE
        ) {
          result.success(false)
          return
        }
        prepare(localId, url, result)
      }
      "release" -> {
        call.argument<String>("key")?.let { synchronized(bitmaps) { bitmaps.remove(it) } }
        result.success(null)
      }
      "setTransform" -> {
        val view = views[call.argument<Int>("viewId") ?: -1]
        view?.setTransform(
          call.argument<Double>("width") ?: 0.0,
          call.argument<Double>("left") ?: 0.0,
          call.argument<Double>("top") ?: 0.0,
        )
        result.success(null)
      }
      else -> result.notImplemented()
    }
  }

  private fun isSupported() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE &&
    activity?.display?.isHdrSdrRatioAvailable == true

  /**
   * Decodes the photo off the main thread; answers true only when it carries a gain map. A local
   * photo is read from MediaStore; a remote-only one is downloaded in full from [url] (the server's
   * original), because the server's previews have no gain map.
   */
  @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
  private fun prepare(localId: String?, url: String?, result: MethodChannel.Result) {
    val ctx = context ?: return result.success(false)
    val key = localId ?: url!!
    synchronized(bitmaps) {
      if (bitmaps.containsKey(key)) {
        return result.success(true)
      }
    }
    if (localId != null) {
      decoder.execute {
        val uri = ContentUris.withAppendedId(Images.Media.EXTERNAL_CONTENT_URI, localId.toLong())
        finish(key, result) { decode(ImageDecoder.createSource(ctx.contentResolver, uri), key) }
      }
      return
    }
    if (!isOnWifi(ctx)) {
      return result.success(false)
    }
    ImageFetcherManager.initialize(ctx)
    ImageFetcherManager.fetch(
      url!!,
      CancellationSignal(),
      onSuccess = { buffer, _ ->
        decoder.execute {
          try {
            finish(key, result) {
              decode(ImageDecoder.createSource(NativeBuffer.wrap(buffer.pointer, buffer.offset)), key)
            }
          } finally {
            buffer.free()
          }
        }
      },
      onFailure = { e ->
        Log.w(TAG, "HDR original download failed", e)
        main.post { result.success(false) }
      },
    )
  }

  /** Originals are big, so remote photos only go HDR on Wi-Fi (or a VPN running over it). */
  private fun isOnWifi(ctx: Context): Boolean {
    val manager = ctx.getSystemService(ConnectivityManager::class.java) ?: return false
    val caps = manager.getNetworkCapabilities(manager.activeNetwork) ?: return false
    return caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
      caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ||
      (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) &&
        caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED))
  }

  private fun finish(key: String, result: MethodChannel.Result, decode: () -> Bitmap?) {
    val hdr = try {
      decode()
    } catch (e: Throwable) {
      Log.w(TAG, "HDR decode failed", e)
      null
    }
    if (hdr != null) {
      synchronized(bitmaps) {
        bitmaps[key] = hdr
        // keep at most the current photo and its neighbours
        while (bitmaps.size > 3) {
          bitmaps.remove(bitmaps.keys.first())
        }
      }
    }
    main.post { result.success(hdr != null) }
  }

  @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
  private fun decode(source: ImageDecoder.Source, key: String): Bitmap? {
    var mimeType: String? = null
    val bitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
      mimeType = info.mimeType
      val longSide = max(info.size.width, info.size.height)
      if (longSide > MAX_DECODE_SIZE) {
        val scale = MAX_DECODE_SIZE.toDouble() / longSide
        decoder.setTargetSize(
          max(1, (info.size.width * scale).roundToInt()),
          max(1, (info.size.height * scale).roundToInt()),
        )
      }
      decoder.allocator = ImageDecoder.ALLOCATOR_HARDWARE
    }
    if (!bitmap.hasGainmap()) {
      Log.d(TAG, "$key ($mimeType) has no gain map, staying in SDR")
      bitmap.recycle()
      return null
    }
    return bitmap
  }

  private fun updateColorMode() {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
      return
    }
    val window = activity?.window ?: return
    val mode = if (views.values.any { it.showsHdr }) ActivityInfo.COLOR_MODE_HDR else ActivityInfo.COLOR_MODE_DEFAULT
    if (window.colorMode != mode) {
      window.colorMode = mode
    }
  }

  private inner class Factory : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
      val key = (args as? Map<*, *>)?.get("key") as? String
      val bitmap = key?.let { synchronized(bitmaps) { bitmaps[it] } }
      return HdrImageView(context, viewId, bitmap).also {
        views[viewId] = it
        updateColorMode()
      }
    }
  }

  private inner class HdrImageView(context: Context, private val viewId: Int, private val bitmap: Bitmap?) :
    PlatformView {
    private val imageView = ImageView(context).apply {
      scaleType = ImageView.ScaleType.MATRIX
      setBackgroundColor(Color.TRANSPARENT)
      // stays hidden until Dart has placed it over the Flutter image
      visibility = View.INVISIBLE
      if (bitmap != null) {
        setImageBitmap(bitmap)
      }
    }
    private val matrix = Matrix()

    val showsHdr get() = bitmap != null

    /** [width], [left] and [top] are the on-screen size and position of the photo, in physical pixels. */
    fun setTransform(width: Double, left: Double, top: Double) {
      val bmp = bitmap ?: return
      if (width <= 0 || bmp.width <= 0) {
        imageView.visibility = View.INVISIBLE
        return
      }
      val scale = (width / bmp.width).toFloat()
      matrix.setScale(scale, scale)
      matrix.postTranslate(left.toFloat(), top.toFloat())
      imageView.imageMatrix = matrix
      imageView.visibility = View.VISIBLE
    }

    override fun getView(): View = imageView

    override fun dispose() {
      views.remove(viewId)
      imageView.setImageDrawable(null)
      updateColorMode()
    }
  }
}
