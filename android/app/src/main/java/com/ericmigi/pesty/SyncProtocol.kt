package com.ericmigi.pesty

import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.net.URLDecoder
import java.nio.ByteBuffer
import java.security.GeneralSecurityException
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID
import javax.net.ssl.HttpsURLConnection
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONException
import org.json.JSONObject

// The Android copy of SyncProtocol.swift, which describes the format.

data class Board(val id: String, val name: String, val color: String)

data class SyncClip(
    val type: String,
    val created: Long,
    val text: String? = null,
    val html: String? = null,
    val color: String? = null,
    val app: String? = null,
    val appId: String? = null,
    val title: String? = null,
    val board: Board? = null,
) {
    fun toJson(): JSONObject = JSONObject().put("type", type).put("created", created)
        .putOpt("text", text).putOpt("html", html?.let { Base64.getEncoder().encodeToString(it.toByteArray()) })
        .putOpt("color", color).putOpt("app", app).putOpt("appID", appId).putOpt("title", title)
        .putOpt("board", board?.let { JSONObject().put("id", it.id).put("name", it.name).put("color", it.color) })

    companion object {
        fun from(json: JSONObject): SyncClip {
            fun string(key: String) = if (json.isNull(key)) null else json.getString(key)
            return SyncClip(
                type = json.getString("type"), created = json.getLong("created"), text = string("text"),
                html = string("html")?.let { String(Base64.getDecoder().decode(it)) },
                color = string("color"), app = string("app"), appId = string("appID"), title = string("title"),
                board = json.optJSONObject("board")?.let {
                    Board(it.getString("id"), it.getString("name"), it.getString("color"))
                },
            )
        }
    }
}

class Pairing private constructor(val link: String, val url: String, private val key: ByteArray) {
    val host: String get() = URI(url).host
    /** Where the server answers on its own network, for when Tailscale is off. */
    val lanUrl: String? get() = if (url.startsWith("https:")) "https://${host.substringBefore('.')}.local:8443" else null
    val token: String get() = derive("pesty-sync-auth").joinToString("") { "%02x".format(it) }

    /** The same for a photo each time, and told apart from a clip's by its version, 8. */
    fun photoId(media: Long, added: Long): String {
        val bytes = ByteBuffer.wrap(derive("pesty-photo-$media-$added"))
        val high = bytes.getLong() and 0xF000L.inv() or 0x8000L
        val low = bytes.getLong() and 0x3FFFFFFFFFFFFFFFL or Long.MIN_VALUE
        return UUID(high, low).toString().uppercase()
    }

    private fun derive(label: String): ByteArray =
        Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(key, "HmacSHA256")) }.doFinal(label.toByteArray())

    private fun cipher(mode: Int, nonce: ByteArray, id: String) = Cipher.getInstance("AES/GCM/NoPadding").apply {
        init(mode, SecretKeySpec(derive("pesty-sync-encrypt"), "AES"), GCMParameterSpec(128, nonce))
        updateAAD(id.toByteArray())
    }

    fun seal(json: ByteArray, image: ByteArray?, id: String, nonce: ByteArray = randomNonce()): ByteArray {
        val plain = ByteBuffer.allocate(4 + json.size + (image?.size ?: 0)).putInt(json.size).put(json)
        if (image != null) plain.put(image)
        return nonce + cipher(Cipher.ENCRYPT_MODE, nonce, id).doFinal(plain.array())
    }

    fun open(blob: ByteArray, id: String): Pair<ByteArray, ByteArray?> {
        if (blob.size < NONCE) throw GeneralSecurityException("short record")
        val plain = cipher(Cipher.DECRYPT_MODE, blob.copyOf(NONCE), id).doFinal(blob, NONCE, blob.size - NONCE)
        val length = if (plain.size < 4) -1 else ByteBuffer.wrap(plain).int
        if (length < 0 || length > plain.size - 4) throw GeneralSecurityException("bad record")
        val image = plain.copyOfRange(4 + length, plain.size)
        return plain.copyOfRange(4, 4 + length) to image.takeIf { it.isNotEmpty() }
    }

    companion object {
        private const val NONCE = 12
        private fun randomNonce() = ByteArray(NONCE).also { SecureRandom().nextBytes(it) }

        fun parse(link: String): Pairing? = try {
            val uri = URI(link.trim())
            val query = uri.rawQuery.split("&").associate {
                it.substringBefore("=") to URLDecoder.decode(it.substringAfter("="), "UTF-8")
            }
            val url = URI(query.getValue("url"))
            val key = Base64.getUrlDecoder().decode(query.getValue("key"))
            val isSafe = url.host != null && (url.scheme == "https" || (url.scheme == "http" && url.host == "127.0.0.1")) &&
                url.rawUserInfo == null && url.rawQuery == null && url.rawFragment == null
            if (uri.scheme == "pesty" && uri.host == "pair" && isSafe && key.size == 32) {
                Pairing(link.trim(), url.toString().trimEnd('/'), key)
            } else null
        } catch (_: Exception) { null }
    }
}

class HttpStatus(val code: Int) : IOException("HTTP $code")

/** Blocking calls: use them off the main thread. */
class SyncClient(private val pairing: Pairing) {
    class Change(val id: String, val seq: Long, val isDeleted: Boolean, val blob: ByteArray?)
    class Changes(val epoch: String, val seq: Long, val items: List<Change>)

    private fun call(
        method: String, path: String, body: ByteArray? = null, opened: (HttpURLConnection) -> Unit = {},
        isCancelled: () -> Boolean = { false },
    ): ByteArray = try { call(pairing.url, method, path, body, opened) } catch (e: IOException) {
        val lan = pairing.lanUrl
        if (e is HttpStatus || lan == null || isCancelled()) throw e
        try { call(lan, method, path, body, opened) } catch (e2: HttpStatus) { throw e2 } catch (_: IOException) { throw e }
    }

    private fun call(
        server: String, method: String, path: String, body: ByteArray?, opened: (HttpURLConnection) -> Unit,
    ): ByteArray {
        val connection = URL(server + path).openConnection() as HttpURLConnection
        // On the local network too, only the certificate of the paired host will do.
        if (server != pairing.url) (connection as HttpsURLConnection).setHostnameVerifier { _, session ->
            HttpsURLConnection.getDefaultHostnameVerifier().verify(pairing.host, session)
        }
        opened(connection)
        try {
            connection.requestMethod = method
            connection.connectTimeout = 5_000
            connection.readTimeout = 70_000
            connection.setRequestProperty("Authorization", "Bearer ${pairing.token}")
            if (body != null) {
                connection.doOutput = true
                connection.setFixedLengthStreamingMode(body.size)
                connection.outputStream.use { it.write(body) }
            }
            if (connection.responseCode != 200) throw HttpStatus(connection.responseCode)
            return connection.inputStream.use { it.readBytes() }
        } finally { connection.disconnect() }
    }

    fun changes(since: Long, wait: Int, opened: (HttpURLConnection) -> Unit, isCancelled: () -> Boolean): Changes {
        val json = JSONObject(String(call("GET", "/changes?since=$since&wait=$wait", null, opened, isCancelled)))
        val items = json.getJSONArray("items")
        return Changes(json.getString("epoch"), json.getLong("seq"), List(items.length()) {
            val item = items.getJSONObject(it)
            val blob = if (item.isNull("blob")) null else Base64.getDecoder().decode(item.getString("blob"))
            val id = item.getString("id")
            // The ids name files on the devices, and the server is not trusted.
            if (!ID.matches(id)) throw IOException("bad record id")
            Change(id, item.getLong("seq"), item.isNull("size"), blob)
        })
    }

    /** The clip a change carries, or null when it was deleted, also after the change was listed. */
    fun read(change: Change): Pair<SyncClip, ByteArray?>? {
        if (change.isDeleted) return null
        val blob = change.blob ?: try { call("GET", "/r/${change.id}") } catch (e: HttpStatus) {
            if (e.code == 404) return null else throw e
        }
        val (json, image) = pairing.open(blob, change.id)
        return SyncClip.from(JSONObject(String(json))) to image
    }

    fun put(clip: SyncClip, image: ByteArray?, id: String) {
        val blob = pairing.seal(clip.toJson().toString().toByteArray(), image, id)
        // Said here, because a server that stops reading looks like a lost connection.
        if (blob.size > RECORD_LIMIT) throw HttpStatus(413)
        call("PUT", "/r/$id", blob)
    }

    fun exists(id: String): Boolean = try { call("GET", "/r/$id"); true } catch (e: HttpStatus) {
        if (e.code == 404) false else throw e
    }

    fun delete(id: String) { call("DELETE", "/r/$id") }

    companion object {
        /** Leaves room under the server's 32 MB for the text around an image. */
        const val IMAGE_LIMIT = 30_000_000
        private val ID = Regex("[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}")
        private const val RECORD_LIMIT = 32 shl 20

        fun isPhoto(id: String) = id[14] == '8'

        /** Whether one bad record, and not the connection, is to blame. */
        fun isBadRecord(e: Exception) =
            e is GeneralSecurityException || e is JSONException || e is IllegalArgumentException
    }
}
