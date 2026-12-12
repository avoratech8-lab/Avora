package com.avora.avora

import android.nfc.cardemulation.HostApduService
import android.os.Bundle

/**
 * Makes this phone look like an NFC sticker (an NFC Forum Type 4 tag) holding
 * the customer's Avora pay code, so a payer's phone reads it with a tap, the
 * same as a sticker on a shop counter. iPhones and Android phones can both
 * read it.
 *
 * It only answers while Tap to receive is open ([ndef] is set by
 * MainActivity and cleared when the screen closes or the app leaves the
 * foreground), and Android only routes to it while the phone is unlocked
 * (see res/xml/apduservice.xml). It shares the same text as the QR code:
 * nothing secret, and the payer still checks the name and approves with
 * their PIN.
 */
class AvoraHceService : HostApduService() {
    companion object {
        /** The NDEF message to hand out, or null to answer nothing. */
        @Volatile
        var ndef: ByteArray? = null

        private val OK = byteArrayOf(0x90.toByte(), 0x00)
        private val NOT_FOUND = byteArrayOf(0x6A, 0x82.toByte())
        private val NOT_SUPPORTED = byteArrayOf(0x6D, 0x00)

        // The NFC Forum NDEF tag application.
        private val NDEF_AID = byteArrayOf(0xD2.toByte(), 0x76, 0x00, 0x00, 0x85.toByte(), 0x01, 0x01)
        private val CC_FILE = byteArrayOf(0xE1.toByte(), 0x03)
        private val NDEF_FILE = byteArrayOf(0xE1.toByte(), 0x04)
        private const val NDEF_FILE_MAX = 1024

        // Capability container: version 2.0, reads of up to 59 bytes, and an
        // NDEF file E104 of up to 1 KB that can be read but not written.
        private val CC = byteArrayOf(
            0x00, 0x0F, 0x20, 0x00, 0x3B, 0x00, 0x34,
            0x04, 0x06, 0xE1.toByte(), 0x04,
            (NDEF_FILE_MAX shr 8).toByte(), (NDEF_FILE_MAX and 0xFF).toByte(),
            0x00, 0xFF.toByte(),
        )
    }

    private enum class Selected { NONE, APP, CC, NDEF }

    private var selected = Selected.NONE

    override fun processCommandApdu(apdu: ByteArray, extras: Bundle?): ByteArray {
        val message = ndef ?: return NOT_FOUND
        if (apdu.size < 4) return NOT_SUPPORTED
        val ins = apdu[1].toInt() and 0xFF
        val p1 = apdu[2].toInt() and 0xFF
        return when (ins) {
            0xA4 -> select(apdu, p1)
            0xB0 -> read(apdu, p1, message)
            else -> NOT_SUPPORTED
        }
    }

    private fun select(apdu: ByteArray, p1: Int): ByteArray {
        if (apdu.size < 5) return NOT_FOUND
        val lc = apdu[4].toInt() and 0xFF
        if (apdu.size < 5 + lc) return NOT_FOUND
        val data = apdu.copyOfRange(5, 5 + lc)
        selected = when {
            p1 == 0x04 && data.contentEquals(NDEF_AID) -> Selected.APP
            p1 == 0x00 && selected != Selected.NONE && data.contentEquals(CC_FILE) -> Selected.CC
            p1 == 0x00 && selected != Selected.NONE && data.contentEquals(NDEF_FILE) -> Selected.NDEF
            else -> return NOT_FOUND
        }
        return OK
    }

    private fun read(apdu: ByteArray, p1: Int, message: ByteArray): ByteArray {
        val file = when (selected) {
            Selected.CC -> CC
            // The NDEF file: two length bytes, then the message.
            Selected.NDEF -> byteArrayOf((message.size shr 8).toByte(), (message.size and 0xFF).toByte()) + message
            else -> return NOT_FOUND
        }
        val offset = ((p1 and 0x7F) shl 8) or (apdu[3].toInt() and 0xFF)
        val le = if (apdu.size >= 5) (apdu[4].toInt() and 0xFF).let { if (it == 0) 256 else it } else 256
        if (offset > file.size) return byteArrayOf(0x6B, 0x00)
        return file.copyOfRange(offset, minOf(file.size, offset + le)) + OK
    }

    override fun onDeactivated(reason: Int) {
        selected = Selected.NONE
    }
}
