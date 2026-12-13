// On-device probe: asks the Android framework what it sees in each HDR image.
//
// For every sample it records three independent views:
//   1. MediaExtractor - container tracks and their colour / HDR keys.
//   2. android.media.ExifInterface - whether the platform finds the Exif item.
//   3. ImageDecoder - the bitmap the platform's image pipeline hands to apps,
//      including the gain map on Android 14 and newer.
// Results are written as JSON to the requested path and echoed on stdout.
package com.xdremux.hdrprobe;

import android.app.Activity;
import android.app.Instrumentation;
import android.graphics.Bitmap;
import android.graphics.ImageDecoder;
import android.media.ExifInterface;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.os.Build;
import android.os.Bundle;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.lang.reflect.Method;
import java.util.Arrays;
import java.util.Locale;

public final class HdrProbe extends Instrumentation {
    private static final String[] SUFFIXES = {".heic", ".heif", ".jpg", ".jpeg", ".avif", ".dng"};
    private Bundle arguments = new Bundle();

    @Override
    public void onCreate(Bundle passed) {
        super.onCreate(passed);
        if (passed != null) {
            arguments = passed;
        }
        start();
    }

    @Override
    public void onStart() {
        String samplesDir = arguments.getString("samplesDir", "/data/local/tmp/xdremux-hdr/samples");
        String outFile = arguments.getString("outFile", "");

        JSONObject report = new JSONObject();
        try {
            report.put("sdk", Build.VERSION.SDK_INT);
            report.put("release", Build.VERSION.RELEASE);
            report.put("manufacturer", Build.MANUFACTURER);
            report.put("model", Build.MODEL);
            JSONArray rows = new JSONArray();
            File[] files = new File(samplesDir).listFiles();
            if (files == null) {
                report.put("error", "cannot list " + samplesDir);
            } else {
                Arrays.sort(files);
                for (File file : files) {
                    if (!file.isFile() || !isSample(file.getName())) {
                        continue;
                    }
                    try {
                        rows.put(probe(file));
                    } catch (Exception error) {
                        rows.put(new JSONObject().put("file", file.getName())
                                .put("error", String.valueOf(error)));
                    }
                }
            }
            report.put("files", rows);
        } catch (Exception error) {
            throw new RuntimeException(error);
        }

        String text = report.toString();
        if (!write(text, outFile)) {
            write(text, new File(getTargetContext().getFilesDir(), "hdr-probe-report.json").getAbsolutePath());
        }
        Bundle result = new Bundle();
        result.putString("stream", "\n" + text + "\n");
        finish(Activity.RESULT_OK, result);
    }

    private static boolean isSample(String name) {
        String lower = name.toLowerCase(Locale.ROOT);
        for (String suffix : SUFFIXES) {
            if (lower.endsWith(suffix)) {
                return true;
            }
        }
        return false;
    }

    private static boolean write(String text, String path) {
        if (path.isEmpty()) {
            return false;
        }
        try (FileOutputStream out = new FileOutputStream(path)) {
            out.write(text.getBytes("UTF-8"));
            return true;
        } catch (Exception error) {
            return false;
        }
    }

    private static JSONObject probe(File file) throws Exception {
        JSONObject row = new JSONObject();
        row.put("file", file.getName());
        row.put("bytes", file.length());
        try {
            row.put("tracks", tracks(file));
        } catch (Exception error) {
            row.put("tracksError", String.valueOf(error));
        }
        exif(file, row);
        decoded(file, row);
        return row;
    }

    /** Container view: every track MediaExtractor exposes, with its colour and HDR keys. */
    private static JSONArray tracks(File file) throws Exception {
        JSONArray tracks = new JSONArray();
        MediaExtractor extractor = new MediaExtractor();
        try {
            extractor.setDataSource(file.getPath());
            for (int index = 0; index < extractor.getTrackCount(); index++) {
                MediaFormat format = extractor.getTrackFormat(index);
                JSONObject track = new JSONObject();
                track.put("index", index);
                track.put("mime", format.containsKey(MediaFormat.KEY_MIME)
                        ? format.getString(MediaFormat.KEY_MIME) : JSONObject.NULL);
                number(track, format, "width", MediaFormat.KEY_WIDTH);
                number(track, format, "height", MediaFormat.KEY_HEIGHT);
                number(track, format, "rotation", MediaFormat.KEY_ROTATION);
                number(track, format, "colorStandard", MediaFormat.KEY_COLOR_STANDARD);
                number(track, format, "colorTransfer", MediaFormat.KEY_COLOR_TRANSFER);
                number(track, format, "colorRange", MediaFormat.KEY_COLOR_RANGE);
                track.put("hdrStaticInfo", format.getByteBuffer(MediaFormat.KEY_HDR_STATIC_INFO) != null);
                track.put("hdr10PlusInfo", format.getByteBuffer(MediaFormat.KEY_HDR10_PLUS_INFO) != null);
                tracks.put(track);
            }
        } finally {
            extractor.release();
        }
        return tracks;
    }

    private static void number(JSONObject target, MediaFormat format, String name, String key)
            throws Exception {
        if (format.containsKey(key)) {
            target.put(name, format.getInteger(key));
        }
    }

    private static void exif(File file, JSONObject row) throws Exception {
        try (InputStream in = new FileInputStream(file)) {
            ExifInterface tags = new ExifInterface(in);
            row.put("exifOrientation", tags.getAttribute(ExifInterface.TAG_ORIENTATION));
            row.put("exifMake", tags.getAttribute(ExifInterface.TAG_MAKE));
            row.put("exifPixelWidth", tags.getAttribute(ExifInterface.TAG_PIXEL_X_DIMENSION));
            row.put("exifPixelHeight", tags.getAttribute(ExifInterface.TAG_PIXEL_Y_DIMENSION));
        } catch (Exception error) {
            row.put("exifError", String.valueOf(error));
        }
    }

    /** Decoded view: the bitmap apps receive, plus the gain map when the platform exposes one. */
    private static void decoded(File file, JSONObject row) throws Exception {
        try {
            Bitmap bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(file),
                    (decoder, info, source) -> {
                        try {
                            row.put("decoderSize", info.getSize().getWidth() + "x" + info.getSize().getHeight())
                                    .put("decoderColorSpace", String.valueOf(info.getColorSpace()));
                        } catch (Exception error) {
                            throw new RuntimeException(error);
                        }
                    });
            row.put("bitmapWidth", bitmap.getWidth());
            row.put("bitmapHeight", bitmap.getHeight());
            row.put("bitmapConfig", String.valueOf(bitmap.getConfig()));
            row.put("bitmapColorSpace", String.valueOf(bitmap.getColorSpace()));
            row.put("gainMap", gainMap(bitmap));
            row.put("pixelMean", pixelMean(bitmap));
            bitmap.recycle();
        } catch (Exception error) {
            row.put("decodeError", String.valueOf(error));
        }
    }

    /** Android 14 API, reached through reflection so older devices still report the rest. */
    private static JSONObject gainMap(Bitmap bitmap) throws Exception {
        JSONObject out = new JSONObject();
        try {
            if (!(Boolean) Bitmap.class.getMethod("hasGainmap").invoke(bitmap)) {
                return out.put("present", false);
            }
            Object gain = Bitmap.class.getMethod("getGainmap").invoke(bitmap);
            Bitmap contents = (Bitmap) gain.getClass().getMethod("getGainmapContents").invoke(gain);
            out.put("present", true)
                    .put("width", contents.getWidth())
                    .put("height", contents.getHeight())
                    .put("displayRatioForFullHdr", gain.getClass().getMethod("getDisplayRatioForFullHdr").invoke(gain))
                    .put("ratioMax", floatArray(gain.getClass().getMethod("getRatioMax").invoke(gain)))
                    .put("gamma", floatArray(gain.getClass().getMethod("getGamma").invoke(gain)))
                    .put("epsilonHdr", floatArray(gain.getClass().getMethod("getEpsilonHdr").invoke(gain)))
                    .put("epsilonSdr", floatArray(gain.getClass().getMethod("getEpsilonSdr").invoke(gain)));
            return out;
        } catch (Exception error) {
            return out.put("present", JSONObject.NULL).put("error", String.valueOf(error));
        }
    }

    private static Object floatArray(Object value) throws Exception {
        if (value instanceof float[]) {
            JSONArray array = new JSONArray();
            for (float item : (float[]) value) {
                array.put((double) item);
            }
            return array;
        }
        return value;
    }

    /** Mean colour of the decoded picture; copies hardware bitmaps to software for pixel reads. */
    private static JSONObject pixelMean(Bitmap bitmap) throws Exception {
        JSONObject out = new JSONObject();
        Bitmap readable = bitmap;
        boolean copied = false;
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                    && bitmap.getConfig() == Bitmap.Config.HARDWARE) {
                readable = bitmap.copy(Bitmap.Config.ARGB_8888, false);
                if (readable == null) {
                    return out.put("error", "unable to copy hardware bitmap to software");
                }
                copied = true;
            }
            int step = Math.max(1, (int) Math.sqrt((double) readable.getWidth() * readable.getHeight() / 16384));
            long red = 0, green = 0, blue = 0, count = 0;
            int[] pixel = new int[1];
            for (int y = 0; y < readable.getHeight(); y += step) {
                for (int x = 0; x < readable.getWidth(); x += step) {
                    readable.getPixels(pixel, 0, 1, x, y, 1, 1);
                    red += (pixel[0] >> 16) & 0xFF;
                    green += (pixel[0] >> 8) & 0xFF;
                    blue += pixel[0] & 0xFF;
                    count++;
                }
            }
            if (count == 0) {
                return out;
            }
            return out.put("red", red / (double) count)
                    .put("green", green / (double) count)
                    .put("blue", blue / (double) count)
                    .put("samples", count);
        } catch (Exception error) {
            return out.put("error", String.valueOf(error));
        } finally {
            if (copied && readable != null) {
                readable.recycle();
            }
        }
    }
}
