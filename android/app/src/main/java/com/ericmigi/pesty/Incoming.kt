package com.ericmigi.pesty

import android.content.Context
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Build
import java.io.ByteArrayOutputStream
import java.net.URI

/** Clips made on this device, from the clipboard or a share. */
object Incoming {
    fun text(text: String): SyncClip? {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return null
        val url = if (trimmed.any { it.isWhitespace() }) null else runCatching { URI(trimmed) }.getOrNull()
        val isLink = url?.host != null && url.scheme?.lowercase() in setOf("http", "https")
        return clip(if (isLink) "link" else "text").copy(text = text)
    }

    fun clip(type: String) = SyncClip(type = type, created = System.currentTimeMillis(), app = Build.MODEL)

    /** PNG and JPEG are kept as they are; the other devices may not read the rest. Null if unreadable or too big. */
    fun image(context: Context, uri: Uri): ByteArray? = runCatching {
        val data = context.contentResolver.openInputStream(uri)!!.use { it.readBytes() }
        val isPng = data.size > 3 && data[0] == 0x89.toByte() && data[1] == 'P'.code.toByte()
        val isJpeg = data.size > 3 && data[0] == 0xFF.toByte() && data[1] == 0xD8.toByte()
        val common = if (isPng || isJpeg) data else ByteArrayOutputStream().also {
            ImageDecoder.decodeBitmap(ImageDecoder.createSource(java.nio.ByteBuffer.wrap(data))) { decoder, _, _ ->
                // A hardware bitmap cannot be compressed.
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            }.run {
                check(compress(if (hasAlpha()) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG, 90, it))
            }
        }.toByteArray()
        common.takeIf { it.size <= SyncClient.IMAGE_LIMIT }
    }.getOrNull()
}
