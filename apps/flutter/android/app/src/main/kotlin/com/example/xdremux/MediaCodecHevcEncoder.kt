package com.example.xdremux

import android.media.Image
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.util.Log
import java.io.ByteArrayOutputStream
import kotlin.math.roundToInt

/**
 * Hardware HEVC encoding for gain-map tiles via MediaCodec.
 *
 * The Rust core tiles each gain map into 512×512 YUV420 (I420) buffers and
 * hands them to Dart; Dart funnels each buffer here, and we encode a single
 * frame to an Annex-B HEVC byte stream (VPS/SPS/PPS + IDR) that is handed
 * back to Rust for ISOBMFF assembly.
 *
 * Prefers a hardware-accelerated constant-quality (`BITRATE_MODE_CQ`) HEVC
 * encoder when the device exposes one supporting the tile dimensions (for
 * example Qualcomm `c2.qti.hevc.encoder.cq`, built specifically for 128–512
 * HEIC tiles), and falls back transparently to the default VBR encoder (and
 * ultimately to Rust x265 on `null`).
 */
object MediaCodecHevcEncoder {

    private const val TAG = "XdRemuxHW"
    private const val MIME = MediaFormat.MIMETYPE_VIDEO_HEVC
    private const val PROBE_TILE_SIZE = 512
    private const val CQ_QUALITY_PERCENT = 90

    private data class CqEncoderSpec(
        val name: String,
        val minQuality: Int,
        val maxQuality: Int,
        val videoCapabilities: MediaCodecInfo.VideoCapabilities?,
    ) {
        fun supportsSize(width: Int, height: Int): Boolean =
            videoCapabilities?.isSizeSupported(width, height) ?: true

        fun qualityForPercent(percent: Int): Int {
            if (maxQuality <= minQuality) return minQuality
            val p = percent.coerceIn(0, 100) / 100.0
            return (minQuality + (maxQuality - minQuality) * p)
                .roundToInt()
                .coerceIn(minQuality, maxQuality)
        }
    }

    @Volatile
    private var cachedCqEncoders: List<CqEncoderSpec>? = null

    private fun isHardwareEncoder(info: MediaCodecInfo): Boolean {
        if (!info.isEncoder) return false
        if (Build.VERSION.SDK_INT >= 29) {
            return info.isHardwareAccelerated && !info.isSoftwareOnly
        }
        val lower = info.name.lowercase()
        return !lower.startsWith("omx.google.") &&
            !lower.startsWith("c2.android.") &&
            !lower.startsWith("c2.google.")
    }

    private fun discoverCqEncoders(): List<CqEncoderSpec> {
        cachedCqEncoders?.let { return it }
        val found = mutableListOf<CqEncoderSpec>()
        try {
            val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
            for (info in list.codecInfos) {
                if (!isHardwareEncoder(info)) continue
                val matchedType = info.supportedTypes.firstOrNull {
                    it.equals(MIME, ignoreCase = true)
                } ?: continue
                val caps = try {
                    info.getCapabilitiesForType(matchedType)
                } catch (_: Exception) {
                    continue
                }
                val hasYuv420 = caps.colorFormats.contains(
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible,
                )
                if (!hasYuv420) continue
                val encCaps = caps.encoderCapabilities ?: continue
                if (!encCaps.isBitrateModeSupported(
                        MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CQ,
                    )
                ) {
                    continue
                }
                val range = encCaps.qualityRange ?: continue
                found.add(
                    CqEncoderSpec(
                        name = info.name,
                        minQuality = range.lower,
                        maxQuality = range.upper,
                        videoCapabilities = caps.videoCapabilities,
                    ),
                )
            }
        } catch (e: Exception) {
            Log.w(TAG, "CQ encoder discovery failed: ${e.message}")
        }
        // Prefer explicitly named CQ tile encoders (e.g. c2.qti.hevc.encoder.cq)
        // ahead of general encoders that happen to advertise CQ.
        val sorted = found.sortedByDescending { it.name.lowercase().contains(".cq") }
        cachedCqEncoders = sorted
        return sorted
    }

    private fun findCqEncoder(width: Int, height: Int): CqEncoderSpec? =
        discoverCqEncoders().firstOrNull { it.supportsSize(width, height) }

    private fun buildBaseFormat(width: Int, height: Int): MediaFormat {
        val format = MediaFormat.createVideoFormat(MIME, width, height)
        format.setInteger(
            MediaFormat.KEY_COLOR_FORMAT,
            MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible,
        )
        format.setInteger(MediaFormat.KEY_FRAME_RATE, 1)
        format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
        // 8-bit Main profile; without this some encoders pick Main10 and
        // produce a 10-bit SPS that breaks hvcC extraction.
        format.setInteger(
            MediaFormat.KEY_PROFILE,
            MediaCodecInfo.CodecProfileLevel.HEVCProfileMain,
        )
        // Match the x265 full-range encoding so decoded gain values are
        // identical. Honors only on API 29+; older devices fall back.
        if (Build.VERSION.SDK_INT >= 29) {
            format.setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_FULL)
        }
        return format
    }

    private fun buildCqFormat(width: Int, height: Int, spec: CqEncoderSpec): MediaFormat =
        buildBaseFormat(width, height).apply {
            setInteger(
                MediaFormat.KEY_BITRATE_MODE,
                MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CQ,
            )
            setInteger(
                MediaFormat.KEY_QUALITY,
                spec.qualityForPercent(CQ_QUALITY_PERCENT),
            )
        }

    private fun buildVbrFormat(width: Int, height: Int): MediaFormat =
        buildBaseFormat(width, height).apply {
            setInteger(MediaFormat.KEY_BIT_RATE, 1_500_000)
        }

    private fun probeConfigure(createCodec: () -> MediaCodec, format: MediaFormat): Boolean {
        var codec: MediaCodec? = null
        return try {
            codec = createCodec()
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            true
        } catch (_: Exception) {
            false
        } finally {
            try {
                codec?.release()
            } catch (_: Exception) {
            }
        }
    }

    /**
     * Whether this device can actually drive a 4:2:0 HEVC encoder. Ground
     * truth is a real configure attempt — advertised formats alone over-report
     * support, and configure() does not validate color formats. Probes at the
     * real 512×512 tile size (preferring CQ tile encoders whose minimum size
     * can be 128×128), then falls back to the default encoder.
     */
    fun canEncode420(): Boolean {
        val cq = findCqEncoder(PROBE_TILE_SIZE, PROBE_TILE_SIZE)
        if (cq != null && probeConfigure(
                { MediaCodec.createByCodecName(cq.name) },
                buildCqFormat(PROBE_TILE_SIZE, PROBE_TILE_SIZE, cq),
            )
        ) {
            Log.i(TAG, "hardware HEVC probe ok via CQ encoder ${cq.name}")
            return true
        }
        return probeConfigure(
            { MediaCodec.createEncoderByType(MIME) },
            buildVbrFormat(PROBE_TILE_SIZE, PROBE_TILE_SIZE),
        )
    }

    /**
     * Encode one I420 frame of `width`×`height` into an Annex-B HEVC stream.
     * `yuv` layout: Y (width*height), then U ((w/2)*(h/2)), then V.
     * Prefers a hardware CQ encoder when supported, falling back to default VBR.
     * Returns null on any error.
     */
    fun encodeTile(yuv: ByteArray, width: Int, height: Int): ByteArray? {
        val ySize = width * height
        val cSize = (width / 2) * (height / 2)
        val frameSize = ySize + 2 * cSize
        if (yuv.size < frameSize) {
            Log.e(TAG, "YUV buffer too small: ${yuv.size} < $frameSize")
            return null
        }

        val cq = findCqEncoder(width, height)
        if (cq != null) {
            val quality = cq.qualityForPercent(CQ_QUALITY_PERCENT)
            val encoded = encodeWithCodec(
                label = "${cq.name} (CQ=$quality)",
                createCodec = { MediaCodec.createByCodecName(cq.name) },
                format = buildCqFormat(width, height, cq),
                yuv = yuv,
                width = width,
                height = height,
                ySize = ySize,
                cSize = cSize,
                frameSize = frameSize,
            )
            if (encoded != null) return encoded
            Log.w(TAG, "CQ encoder ${cq.name} failed for ${width}x$height, falling back to default VBR")
        }

        return encodeWithCodec(
            label = "default-vbr",
            createCodec = { MediaCodec.createEncoderByType(MIME) },
            format = buildVbrFormat(width, height),
            yuv = yuv,
            width = width,
            height = height,
            ySize = ySize,
            cSize = cSize,
            frameSize = frameSize,
        )
    }

    private fun encodeWithCodec(
        label: String,
        createCodec: () -> MediaCodec,
        format: MediaFormat,
        yuv: ByteArray,
        width: Int,
        height: Int,
        ySize: Int,
        cSize: Int,
        frameSize: Int,
    ): ByteArray? {
        var codec: MediaCodec? = null
        try {
            codec = createCodec()
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            codec.start()

            // 1. Queue the single frame.
            val inIdx = codec.dequeueInputBuffer(10_000)
            if (inIdx < 0) {
                Log.e(TAG, "[$label] dequeueInputBuffer timed out")
                return null
            }
            val image = codec.getInputImage(inIdx)
            if (image != null) {
                copyIntoImage(yuv, width, height, ySize, cSize, image)
            } else {
                // Fallback: write a packed planar buffer directly.
                val buf = codec.getInputBuffer(inIdx)
                    ?: throw RuntimeException("no input buffer")
                writePacked(buf, yuv, frameSize)
            }
            codec.queueInputBuffer(inIdx, 0, frameSize, 0L, 0)

            // 2. Signal end of stream.
            val eosIdx = codec.dequeueInputBuffer(10_000)
            if (eosIdx >= 0) {
                codec.queueInputBuffer(eosIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
            }

            // 3. Drain output (codec config NALs + frame NALs).
            val out = ByteArrayOutputStream()
            val info = MediaCodec.BufferInfo()
            var attempts = 0
            while (attempts < 200) {
                val outIdx = codec.dequeueOutputBuffer(info, 10_000)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        attempts++
                        continue
                    }
                    outIdx == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                        attempts++
                        if (attempts > 100) {
                            Log.e(TAG, "[$label] encoder stalled waiting for output")
                            break
                        }
                        continue
                    }
                    outIdx < 0 -> {
                        attempts++
                        continue
                    }
                }
                attempts = 0 // real output — keep waiting for EOS
                val buf = codec.getOutputBuffer(outIdx)
                if (buf != null && info.size > 0) {
                    buf.position(info.offset)
                    buf.limit(info.offset + info.size)
                    val chunk = ByteArray(info.size)
                    buf.get(chunk)
                    out.write(chunk)
                }
                val eos = (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0
                codec.releaseOutputBuffer(outIdx, false)
                if (eos) break
            }

            val result = out.toByteArray()
            if (result.isEmpty()) {
                Log.e(TAG, "[$label] encoder produced no output")
                return null
            }
            Log.i(TAG, "[$label] encoded ${width}x$height -> ${result.size} bytes")
            return result
        } catch (e: Exception) {
            Log.e(TAG, "[$label] encodeTile failed: ${e.message}", e)
            return null
        } finally {
            try {
                codec?.stop()
            } catch (_: Exception) {
            }
            try {
                codec?.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun writePacked(buf: java.nio.ByteBuffer, yuv: ByteArray, frameSize: Int) {
        buf.clear()
        buf.put(yuv, 0, frameSize)
    }

    /** Copy the packed I420 frame into the MediaCodec input Image planes,
     *  honoring per-plane row/pixel strides (handles planar and semi-planar). */
    private fun copyIntoImage(
        yuv: ByteArray,
        width: Int,
        height: Int,
        ySize: Int,
        cSize: Int,
        image: Image,
    ) {
        val planes = image.planes
        copyPlane(planes[0], yuv, 0, width, height)
        copyChroma(planes, yuv, ySize, cSize)
    }

    /**
     * Copy the packed I420 chroma (U then V) into the encoder's chroma
     * planes. Handles both planar (pixelStride == 1, separate buffers) and
     * semi-planar NV12 (pixelStride == 2, one shared interleaved buffer).
     * For the shared case both U and V are written through the first chroma
     * plane's buffer (even/odd offsets) — some drivers report a V-plane view
     * whose limit is one byte short, which would silently drop V data if we
     * wrote through it.
     */
    private fun copyChroma(
        planes: Array<Image.Plane>,
        yuv: ByteArray,
        ySize: Int,
        cSize: Int,
    ) {
        val pu = planes[1]
        val pv = planes[2]
        // columns per chroma row derived from rowStride: NV12 row is 2x columns
        val chromaCols = pu.rowStride / 2
        val chromaRows = cSize / chromaCols
        val ps = pu.pixelStride
        val bufU = pu.buffer
        val bufV = pv.buffer

        if (ps == 1) {
            // Planar: separate buffers, each chromaCols × chromaRows
            copyPlane(pu, yuv, ySize, chromaCols, chromaRows)
            copyPlane(pv, yuv, ySize + cSize, chromaCols, chromaRows)
            return
        }

        // Semi-planar NV12: one shared buffer; write U at even, V at odd.
        val shared = bufU
        val limit = shared.limit()
        // rowStride for NV12 = 2 * chromaCols bytes (interleaved U/V per row)
        var rowStride = pu.rowStride
        for (row in 0 until chromaRows) {
            var srcU = ySize + row * chromaCols
            var srcV = ySize + cSize + row * chromaCols
            var dst = row * rowStride
            for (col in 0 until chromaCols) {
                if (dst + 1 >= limit) break
                shared.put(dst, yuv[srcU])       // U at even offset
                shared.put(dst + 1, yuv[srcV])   // V at odd offset
                dst += 2
                srcU += 1
                srcV += 1
            }
            if (dst + 1 >= limit) break
        }
    }

    /**
     * Copy a packed source plane into a MediaCodec input plane, honoring the
     * plane's rowStride and pixelStride (handles planar chroma with row
     * padding). Semi-planar NV12 chroma is written by [copyChroma] instead,
     * because some drivers expose a V-plane view whose limit is one byte short
     * and would silently drop V data.
     */
    private fun copyPlane(
        plane: Image.Plane,
        yuv: ByteArray,
        srcOffset: Int,
        planeWidth: Int,
        planeHeight: Int,
    ) {
        val rowStride = plane.rowStride
        val pixelStride = plane.pixelStride
        val buf = plane.buffer
        val limit = buf.limit()

        if (rowStride == planeWidth && pixelStride == 1) {
            val total = planeWidth * planeHeight
            if (total <= limit) {
                buf.clear()
                buf.put(yuv, srcOffset, total)
                return
            }
            // Fall back to row-wise writes when the fast path overflows.
            for (row in 0 until planeHeight) {
                val src = srcOffset + row * planeWidth
                val dst = row * rowStride
                if (dst + planeWidth > limit) break
                buf.clear()
                buf.position(dst)
                buf.put(yuv, src, planeWidth)
            }
            return
        }

        for (row in 0 until planeHeight) {
            var src = srcOffset + row * planeWidth
            var dst = row * rowStride
            for (col in 0 until planeWidth) {
                if (dst >= limit) break
                buf.put(dst, yuv[src])
                dst += pixelStride
                src += 1
            }
            if (dst >= limit) break
        }
    }
}
