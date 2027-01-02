package com.ericmigi.pesty

import java.security.GeneralSecurityException
import java.util.Base64
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SyncProtocolTest {
    private val key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
    private val pairing = Pairing.parse("pesty://pair?url=https://sync.example&key=$key")!!
    private val id = "00000000-0000-0000-0000-000000000001"

    /** The same bytes are checked by the Mac tests. */
    private val vector =
        "AAECAwQFBgcICQoLXXUWcNZunaxzhI/w+x+B/izRM7b+hp3GzV9CsT+2DUMw0HfX47cOmipesZpuL+Z7aMvLOvYjkK8A9omMqsI="

    @Test fun recordFormatMatchesTheOtherApps() {
        assertEquals("a5b70e8ce7e7b6a7b2820103778e03da8954637a50fa66f434c4266bef588e2a", pairing.token)
        assertEquals("https://sync.local:8443", pairing.lanUrl)
        val json = """{"created":1,"text":"é","type":"text"}""".toByteArray()
        val blob = pairing.seal(json, byteArrayOf(1, 2, 3), id, ByteArray(12) { it.toByte() })
        assertEquals(vector, Base64.getEncoder().encodeToString(blob))
        val (opened, image) = pairing.open(blob, id)
        assertArrayEquals(json, opened)
        assertArrayEquals(byteArrayOf(1, 2, 3), image)
        assertThrows(GeneralSecurityException::class.java) { pairing.open(blob, id.replace('1', '2')) }
    }

    @Test fun photosHaveAnIdOfTheirOwn() {
        val photo = pairing.photoId(1, 2)
        assertEquals(photo, pairing.photoId(1, 2))
        assertNotEquals(photo, pairing.photoId(1, 3))
        assertTrue(Regex("[0-9A-F]{8}-[0-9A-F]{4}-8[0-9A-F]{3}-[89AB][0-9A-F]{3}-[0-9A-F]{12}").matches(photo))
        assertTrue(SyncClient.isPhoto(photo))
        assertFalse(SyncClient.isPhoto(java.util.UUID.randomUUID().toString().uppercase()))
    }

    @Test fun clipsSurviveJson() {
        val clip = SyncClip("link", 5, text = "https://a.example", html = "<b>é</b>", title = "T", board = Board("1", "B", "#FFFFFF"))
        assertEquals(clip, SyncClip.from(JSONObject(clip.toJson().toString())))
    }

    @Test fun unsafeLinksAreRefused() {
        for (bad in listOf("http://a.example&key=$key", "ftp://127.0.0.1&key=$key", "https://a@b.example&key=$key", "https://a.example%23b&key=$key", "https://a.example&key=AAEC", "https://a.example")) {
            assertNull(bad, Pairing.parse("pesty://pair?url=$bad"))
        }
        assertNotNull(Pairing.parse("pesty://pair?url=https%3A%2F%2Fa.example&key=$key"))
    }
}
