package com.example.xdremux

import android.content.Context
import android.content.pm.ActivityInfo
import android.graphics.Bitmap
import android.graphics.ColorSpace
import android.graphics.Gainmap
import android.graphics.ImageDecoder
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.Window
import android.widget.ImageView
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.Executor

private const val PREVIEW = "xdremux/photo-preview"

// Engine-scoped, like the picker. Android can replace the activity and its
// window without replacing the Dart detail session or its decoded photo.
class PhotoPreview(engine: FlutterEngine, private val decoder: Executor) :
    PlatformViewFactory(StandardMessageCodec.INSTANCE), MethodChannel.MethodCallHandler {
    private class Photo(var image: Bitmap, var base: Bitmap?, var hasGainMap: Boolean) {
        var comparing = false
        val displayed get() = if (comparing && base != null) base else image
    }

    private val main = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, PREVIEW)
    private val photos = mutableMapOf<Int, Photo>()
    private val visible = mutableMapOf<ImageView, Photo>()
    private var nextId = 0
    private var window: Window? = null
    private var previousMode: Int? = null
    private var viewerHdr = false

    init {
        engine.platformViewsController.registry.registerViewFactory(PREVIEW, this)
        channel.setMethodCallHandler(this)
    }

    fun attach(target: Window?) {
        if (Build.VERSION.SDK_INT < 34) return
        previousMode?.let { window?.colorMode = it }
        previousMode = null
        window = target
        updateWindow()
    }

    private fun updateWindow() {
        if (Build.VERSION.SDK_INT < 34) return
        val target = window ?: return
        // Two visible HDR pages can be separated by a frame without an
        // Android view while Flutter replaces the platform view.
        val showHdr = viewerHdr || visible.values.any { it.base != null }
        if (showHdr && previousMode == null) {
            previousMode = target.colorMode
            target.colorMode = ActivityInfo.COLOR_MODE_HDR
        } else if (!showHdr) {
            previousMode?.let { target.colorMode = it }
            previousMode = null
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "viewerHdr" -> {
                viewerHdr = call.arguments == true
                updateWindow()
                result.success(null)
            }
            "prepare" -> {
                val path = call.argument<String>("path")!!
                val limit = call.argument<Int>("maxPixelSize")!!
                if (Build.VERSION.SDK_INT < 34) return result.success(null)
                val displayHdr = window?.decorView?.display?.isHdr == true
                decoder.execute {
                    val photo = decode(File(path), limit, displayHdr)
                    main.post {
                        if (photo == null) {
                            // A HEIC auxiliary item can fail even when the SDR
                            // primary and a separately rendered JPEG are usable.
                            result.success(mapOf("displayHdr" to displayHdr))
                        } else {
                            result.success(mapOf(
                                "id" to retain(photo),
                                "width" to photo.image.width,
                                "height" to photo.image.height,
                                "hasGainMap" to photo.hasGainMap,
                                "displayHdr" to displayHdr,
                            ))
                        }
                    }
                }
            }
            "attachGainMap" -> {
                val id = call.argument<Int>("id")
                val photo = photos[id]
                if (Build.VERSION.SDK_INT < 34 || photo == null) return result.success(false)
                val base = photo.image
                decoder.execute {
                    val image = attachGainMap(base, call)
                    main.post {
                        if (image == null || photos[id] !== photo) {
                            result.success(false)
                        } else {
                            photo.base = base
                            photo.image = image
                            photo.hasGainMap = true
                            updateWindow()
                            refresh(photo)
                            result.success(true)
                        }
                    }
                }
            }
            "compare" -> {
                val photo = photos[call.argument<Int>("id")]
                if (photo?.base != null) {
                    photo.comparing = call.argument<Boolean>("sdr") == true
                    refresh(photo)
                }
                result.success(null)
            }
            "release" -> {
                photos.remove(call.arguments as Int)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun refresh(photo: Photo) {
        visible.forEach { (view, value) ->
            if (photo === value) view.setImageBitmap(photo.displayed)
        }
    }

    private fun retain(photo: Photo): Int {
        val id = ++nextId
        photos[id] = photo
        return id
    }

    // Keep the original HEIF primary, including its color space and bit depth.
    // Only the gain pixels cross the channel. Never mutate a displayed bitmap.
    @android.annotation.TargetApi(34)
    private fun attachGainMap(base: Bitmap, call: MethodCall): Bitmap? {
        val full = call.argument<Double>("displayHdr")!!.toFloat()
        val start = call.argument<Double>("displaySdr")!!.toFloat()
        if (full <= start || start < 1f) return null
        val alternate = when (call.argument<Int>("alternatePrimaries")) {
            0 -> null
            1 -> ColorSpace.get(ColorSpace.Named.SRGB)
            9 -> ColorSpace.get(ColorSpace.Named.BT2020)
            12 -> ColorSpace.get(ColorSpace.Named.DISPLAY_P3)
            else -> return null
        }
        if (alternate != null && Build.VERSION.SDK_INT < 36 && base.colorSpace != alternate) return null
        return try {
            val pixels = Bitmap.createBitmap(
                call.argument<Int>("width")!!, call.argument<Int>("height")!!,
                Bitmap.Config.ARGB_8888,
            )
            pixels.copyPixelsFromBuffer(ByteBuffer.wrap(call.argument<ByteArray>("rgba")!!))
            val gain = Gainmap(pixels).apply {
                call.argument<FloatArray>("ratioMin")!!.let { setRatioMin(it[0], it[1], it[2]) }
                call.argument<FloatArray>("ratioMax")!!.let { setRatioMax(it[0], it[1], it[2]) }
                call.argument<FloatArray>("gamma")!!.let { setGamma(it[0], it[1], it[2]) }
                call.argument<FloatArray>("epsilonSdr")!!.let { setEpsilonSdr(it[0], it[1], it[2]) }
                call.argument<FloatArray>("epsilonHdr")!!.let { setEpsilonHdr(it[0], it[1], it[2]) }
                displayRatioForFullHdr = full
                minDisplayRatioForHdrTransition = start
                if (alternate != null && Build.VERSION.SDK_INT >= 36) {
                    alternativeImagePrimaries = alternate
                }
            }
            val image = base.copy(base.config ?: Bitmap.Config.ARGB_8888, false) ?: return null
            image.gainmap = gain
            image.takeIf { it.hasGainmap() }
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    private fun decode(file: File, limit: Int, displayHdr: Boolean): Photo? {
        if (Build.VERSION.SDK_INT < 34) return null
        return try {
            val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(file)) { decoder, info, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                val size = info.size
                val longest = maxOf(size.width, size.height)
                if (longest > limit) {
                    decoder.setTargetSize(
                        (size.width * limit / longest).coerceAtLeast(1),
                        (size.height * limit / longest).coerceAtLeast(1),
                    )
                }
            }
            val hasGainMap = bitmap.hasGainmap() &&
                (bitmap.gainmap?.displayRatioForFullHdr ?: 1f) > 1f
            // Keep the SDR base independent of the bitmap already submitted
            // to RenderThread. Switching renditions never re-decodes the file.
            val base = if (hasGainMap && displayHdr) {
                bitmap.copy(Bitmap.Config.ARGB_8888, false).apply { gainmap = null }
            } else null
            Photo(bitmap, base, hasGainMap)
        } catch (_: Exception) {
            null
        }
    }

    override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
        PhotoView(context, photos[args as Int])

    private inner class PhotoView(context: Context, private val photo: Photo?) :
        ImageView(context), PlatformView {
        init {
            scaleType = ScaleType.FIT_CENTER
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            setImageBitmap(photo?.displayed)
        }

        override fun getView(): View = this

        // Hybrid composition can hide the view without detaching it, for
        // example when the card scrolls out of the detail viewport.
        override fun onVisibilityAggregated(isVisible: Boolean) {
            super.onVisibilityAggregated(isVisible)
            if (isVisible && photo != null) {
                visible[this] = photo
                setImageBitmap(photo.displayed)
            } else {
                visible.remove(this)
            }
            updateWindow()
        }

        override fun dispose() {
            visible.remove(this)
            updateWindow()
            setImageDrawable(null)
        }
    }
}
