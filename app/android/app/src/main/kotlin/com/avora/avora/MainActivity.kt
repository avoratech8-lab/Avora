package com.avora.avora

import android.Manifest
import android.content.ContentValues
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

// local_auth needs a FragmentActivity to show the fingerprint and face prompt.
class MainActivity : FlutterFragmentActivity() {
    private class PendingSave(val bytes: ByteArray, val name: String, val mime: String, val result: MethodChannel.Result)

    private var pending: PendingSave? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Saves receipts: images to Pictures/Avora (the gallery), anything else to Downloads.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "avora/downloads").setMethodCallHandler { call, result ->
            if (call.method != "save") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val bytes = call.argument<ByteArray>("bytes")
            val name = call.argument<String>("name")
            val mime = call.argument<String>("mime")
            if (bytes == null || name == null || mime == null) {
                result.error("bad_args", "bytes, name and mime are needed", null)
                return@setMethodCallHandler
            }
            val save = PendingSave(bytes, name, mime, result)
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q &&
                checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED
            ) {
                // Android 9 and older need the storage permission to write to shared folders.
                pending?.result?.error("cancelled", "Another save started", null)
                pending = save
                requestPermissions(arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), STORAGE_REQUEST)
            } else {
                finish(save)
            }
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != STORAGE_REQUEST) return
        val save = pending ?: return
        pending = null
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            finish(save)
        } else {
            save.result.error("denied", "Storage permission was refused", null)
        }
    }

    private fun finish(save: PendingSave) {
        try {
            save.result.success(write(save.bytes, save.name, save.mime))
        } catch (e: Exception) {
            save.result.error("failed", e.message, null)
        }
    }

    /** Writes the file and returns where it went, in words for the customer. */
    private fun write(bytes: ByteArray, name: String, mime: String): String {
        val image = mime.startsWith("image/")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val folder = if (image) "${Environment.DIRECTORY_PICTURES}/Avora" else Environment.DIRECTORY_DOWNLOADS
            val collection = if (image) {
                MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            } else {
                MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
            }
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, folder)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(collection, values) ?: throw IllegalStateException("Couldn't create the file")
            try {
                contentResolver.openOutputStream(uri)?.use { it.write(bytes) } ?: throw IllegalStateException("Couldn't open the file")
                values.clear()
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                contentResolver.update(uri, values, null, null)
            } catch (e: Exception) {
                contentResolver.delete(uri, null, null)
                throw e
            }
        } else {
            @Suppress("DEPRECATION")
            val root = Environment.getExternalStoragePublicDirectory(
                if (image) Environment.DIRECTORY_PICTURES else Environment.DIRECTORY_DOWNLOADS,
            )
            val dir = if (image) File(root, "Avora") else root
            dir.mkdirs()
            var file = File(dir, name)
            var n = 1
            while (file.exists()) {
                file = File(dir, "${name.substringBeforeLast('.')} ($n).${name.substringAfterLast('.')}")
                n++
            }
            file.writeBytes(bytes)
            // Tell the gallery and file apps about it.
            MediaScannerConnection.scanFile(this, arrayOf(file.absolutePath), arrayOf(mime), null)
        }
        return if (image) "Gallery (Pictures/Avora)" else "Downloads"
    }

    companion object {
        private const val STORAGE_REQUEST = 4107
    }
}
