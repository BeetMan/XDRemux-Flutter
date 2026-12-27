package com.example.xdremux

import android.app.Activity
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts.PickMultipleVisualMedia
import androidx.activity.result.contract.ActivityResultContracts.PickVisualMedia
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executor

/** Return only the user's image grants. The queue streams each photo as it is admitted. */
class PhotoPicker(private val resolver: ContentResolver, private val executor: Executor) {
    private val requestCode = 0x5850
    private val contract = PickMultipleVisualMedia()
    private var pending: MethodChannel.Result? = null

    fun configure(activity: Activity, channel: MethodChannel) {
        channel.setMethodCallHandler { call, result ->
            when {
                call.method != "pickPhotos" -> result.notImplemented()
                pending != null -> result.error("busy", "Photo picker already open", null)
                else -> {
                    pending = result
                    try {
                        val intent = if (PickVisualMedia.isPhotoPickerAvailable(activity)) {
                            contract.createIntent(activity, PickVisualMediaRequest(PickVisualMedia.ImageOnly))
                        } else {
                            // Keep this entry in the gallery on older phones. Files has its own action.
                            Intent(Intent.ACTION_PICK, MediaStore.Images.Media.EXTERNAL_CONTENT_URI)
                                .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                        }
                        activity.startActivityForResult(intent, requestCode)
                    } catch (e: Exception) {
                        pending = null
                        result.error("picker_unavailable", e.message, null)
                    }
                }
            }
        }
    }

    fun onActivityResult(activity: Activity, code: Int, resultCode: Int, data: Intent?): Boolean {
        if (code != requestCode) return false
        val result = pending ?: return true
        pending = null
        val images = contract.parseResult(resultCode, data)
        if (images.isEmpty()) {
            result.success(emptyList<String>())
        } else {
            executor.execute {
                val items = images.mapIndexed { index, uri ->
                    mapOf("uri" to uri.toString(), "name" to displayName(uri, index))
                }
                activity.runOnUiThread { result.success(items) }
            }
        }
        return true
    }

    private fun displayName(uri: Uri, index: Int): String {
        val name = runCatching {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            }
        }.getOrNull()
        if (!name.isNullOrBlank() && '.' in name) return name
        val mime = runCatching { resolver.getType(uri) }.getOrNull()
        val extension = MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)
        val stem = name?.takeIf { it.isNotBlank() } ?: "photo_${index + 1}"
        return if (extension.isNullOrEmpty()) stem else "$stem.$extension"
    }

    fun close() {
        pending?.success(null)
        pending = null
    }
}
