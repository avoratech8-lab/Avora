package com.avora.avora

import android.Manifest
import android.content.ComponentName
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.nfc.NdefMessage
import android.nfc.NdefRecord
import android.nfc.NfcAdapter
import android.nfc.Tag
import android.nfc.cardemulation.CardEmulation
import android.nfc.tech.Ndef
import android.nfc.tech.NdefFormatable
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.Settings
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

// local_auth needs a FragmentActivity to show the fingerprint and face prompt.
//
// The activity also runs tap to pay (the "avora/nfc" channel, see
// lib/src/nfc.dart): reading Avora stickers and phones, writing stickers,
// sharing this phone's pay code through AvoraHceService, and passing on a
// sticker that opened the app. It also saves receipts (the "avora/downloads"
// channel) to the gallery or Downloads.
class MainActivity : FlutterFragmentActivity() {
    private class PendingSave(val bytes: ByteArray, val name: String, val mime: String, val result: MethodChannel.Result)

    private var pendingSave: PendingSave? = null

    private val main = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null
    private val adapter: NfcAdapter? by lazy { NfcAdapter.getDefaultAdapter(this) }

    // What the reader is waiting for: a read, or a write of [writeText].
    private var pending: MethodChannel.Result? = null
    private var writeText: String? = null
    private var writeLock = false
    private var readerOn = false

    // The pay code shared while Tap to receive is open, and a sticker that
    // opened the app before Flutter was listening.
    private var sharing: String? = null
    private var launch: String? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "avora/nfc").also {
            it.setMethodCallHandler(::onCall)
        }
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
                pendingSave?.result?.error("cancelled", "Another save started", null)
                pendingSave = save
                requestPermissions(arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), STORAGE_REQUEST)
            } else {
                completeSave(save)
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) launch = tappedText(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        val text = tappedText(intent) ?: return
        val ch = channel
        if (ch == null) launch = text else ch.invokeMethod("launch", text)
    }

    override fun onResume() {
        super.onResume()
        if (pending != null) startReader()
        sharing?.let { startSharing(it) }
    }

    override fun onPause() {
        // Reader mode only works in the foreground, and the pay code is only
        // given out while the screen is in front of the customer.
        stopReader()
        if (sharing != null) {
            AvoraHceService.ndef = null
            preferHce(false)
        }
        super.onPause()
    }

    private fun onCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> result.success(
                when {
                    adapter == null -> "unsupported"
                    adapter?.isEnabled != true -> "off"
                    else -> "ready"
                },
            )
            "read" -> {
                finishPending(null)
                writeText = null
                pending = result
                startReader()
            }
            "write" -> {
                finishPending(null)
                writeText = call.argument<String>("text")
                writeLock = call.argument<Boolean>("lock") ?: false
                pending = result
                startReader()
            }
            "cancel" -> {
                finishPending(null)
                writeText = null
                stopReader()
                result.success(null)
            }
            "share" -> {
                val text = call.arguments as? String
                val canEmulate = packageManager.hasSystemFeature(PackageManager.FEATURE_NFC_HOST_CARD_EMULATION)
                if (text == null || !canEmulate || adapter?.isEnabled != true) {
                    result.success(false)
                } else {
                    sharing = text
                    startSharing(text)
                    result.success(true)
                }
            }
            "stopSharing" -> {
                sharing = null
                AvoraHceService.ndef = null
                preferHce(false)
                result.success(null)
            }
            "takeLaunch" -> {
                result.success(launch)
                launch = null
            }
            "openSettings" -> {
                try {
                    startActivity(Intent(Settings.ACTION_NFC_SETTINGS))
                } catch (e: Exception) {
                    startActivity(Intent(Settings.ACTION_WIRELESS_SETTINGS))
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun finishPending(value: String?) {
        val r = pending ?: return
        pending = null
        r.success(value)
    }

    private fun startReader() {
        val a = adapter ?: return
        if (readerOn) return
        val flags = NfcAdapter.FLAG_READER_NFC_A or NfcAdapter.FLAG_READER_NFC_B or
            NfcAdapter.FLAG_READER_NFC_F or NfcAdapter.FLAG_READER_NFC_V
        val extras = Bundle().apply { putInt(NfcAdapter.EXTRA_READER_PRESENCE_CHECK_DELAY, 250) }
        a.enableReaderMode(this, ::onTag, flags, extras)
        readerOn = true
    }

    private fun stopReader() {
        if (!readerOn) return
        adapter?.disableReaderMode(this)
        readerOn = false
    }

    // Runs on an NFC thread; answers go back on the main thread.
    private fun onTag(tag: Tag) {
        val text = writeText
        if (text != null) {
            val error = writeSticker(tag, text, writeLock)
            main.post {
                val r = pending ?: return@post
                pending = null
                writeText = null
                stopReader()
                if (error == null) r.success(null) else r.error("write", error, null)
            }
            return
        }
        val read = readTag(tag) ?: ""
        main.post { finishPending(read) }
    }

    private fun readTag(tag: Tag): String? {
        val ndef = Ndef.get(tag) ?: return null
        return try {
            ndef.connect()
            val message = ndef.ndefMessage ?: ndef.cachedNdefMessage
            message?.let(::firstText)
        } catch (e: Exception) {
            null
        } finally {
            try {
                ndef.close()
            } catch (_: Exception) {
            }
        }
    }

    // Returns null when written, or what went wrong in words for the customer.
    private fun writeSticker(tag: Tag, text: String, lock: Boolean): String? {
        val uri = NdefRecord.createUri(text)
        // With the app record, a phone without Avora opens the Play Store.
        val withApp = NdefMessage(arrayOf(uri, NdefRecord.createApplicationRecord(packageName)))
        val bare = NdefMessage(arrayOf(uri))
        val ndef = Ndef.get(tag)
        if (ndef != null) {
            return try {
                ndef.connect()
                if (!ndef.isWritable) return "This sticker is locked. Use a blank one."
                val message = when {
                    withApp.byteArrayLength <= ndef.maxSize -> withApp
                    bare.byteArrayLength <= ndef.maxSize -> bare
                    else -> return "This sticker is too small. Use a shorter name, or an NTAG215 or NTAG216 sticker."
                }
                ndef.writeNdefMessage(message)
                if (lock && !(ndef.canMakeReadOnly() && ndef.makeReadOnly())) {
                    "We wrote the sticker but couldn't lock it. Try an NTAG213, 215 or 216 sticker."
                } else {
                    null
                }
            } catch (e: Exception) {
                "We couldn't write to that sticker. Hold it still and try again."
            } finally {
                try {
                    ndef.close()
                } catch (_: Exception) {
                }
            }
        }
        val blank = NdefFormatable.get(tag) ?: return "That isn't a sticker we can write to. Use an NTAG213, 215 or 216."
        return try {
            blank.connect()
            if (lock) blank.formatReadOnly(bare) else blank.format(bare)
            null
        } catch (e: Exception) {
            "We couldn't write to that sticker. Hold it still and try again."
        } finally {
            try {
                blank.close()
            } catch (_: Exception) {
            }
        }
    }

    private fun startSharing(text: String) {
        AvoraHceService.ndef = NdefMessage(arrayOf(NdefRecord.createUri(text))).toByteArray()
        preferHce(true)
    }

    // While Tap to receive is open, our service answers before any other app
    // that registered the same NFC tag AID.
    private fun preferHce(on: Boolean) {
        val a = adapter ?: return
        try {
            val ce = CardEmulation.getInstance(a)
            if (on) {
                ce.setPreferredService(this, ComponentName(this, AvoraHceService::class.java))
            } else {
                ce.unsetPreferredService(this)
            }
        } catch (_: Exception) {
            // No card emulation on this phone: sharing was already refused.
        }
    }

    private fun tappedText(intent: Intent?): String? {
        if (intent?.action != NfcAdapter.ACTION_NDEF_DISCOVERED) return null
        val messages = if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableArrayExtra(NfcAdapter.EXTRA_NDEF_MESSAGES, NdefMessage::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableArrayExtra(NfcAdapter.EXTRA_NDEF_MESSAGES)
        }
        val first = messages?.firstOrNull() as? NdefMessage
        return first?.let(::firstText) ?: intent.data?.toString()
    }

    // The first URI or text record: an Avora pay code is a URI record.
    private fun firstText(message: NdefMessage): String? {
        for (r in message.records) {
            r.toUri()?.let { return it.toString() }
            if (r.tnf == NdefRecord.TNF_WELL_KNOWN && r.type.contentEquals(NdefRecord.RTD_TEXT)) {
                val p = r.payload
                if (p.isEmpty()) continue
                val langLength = p[0].toInt() and 0x3F
                val utf16 = (p[0].toInt() and 0x80) != 0
                return String(p, 1 + langLength, p.size - 1 - langLength, if (utf16) Charsets.UTF_16 else Charsets.UTF_8)
            }
        }
        return null
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != STORAGE_REQUEST) return
        val save = pendingSave ?: return
        pendingSave = null
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            completeSave(save)
        } else {
            save.result.error("denied", "Storage permission was refused", null)
        }
    }

    private fun completeSave(save: PendingSave) {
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
