package com.ericmigi.pesty

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.core.content.IntentCompat
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** Takes what another app shares and sends it on, without opening Pesty. */
class ShareActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // A recreated activity has already taken its share.
        if (savedInstanceState != null) return finish()
        lifecycleScope.launch {
            Toast.makeText(applicationContext, receive(), Toast.LENGTH_SHORT).show()
            finish()
        }
    }

    private suspend fun receive(): String {
        val library = (application as PestyApp).library
        val pairing = library.pairing ?: return "Open Pesty and pair it with your Mac first"
        val uris = when (intent.action) {
            Intent.ACTION_SEND_MULTIPLE ->
                IntentCompat.getParcelableArrayListExtra(intent, Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
            else -> listOfNotNull(IntentCompat.getParcelableExtra(intent, Intent.EXTRA_STREAM, Uri::class.java))
        }
        var failed = 0
        var added = 0
        // Only what another app hands over, never this app's own files.
        for (uri in uris.filter { it.scheme == "content" && it.authority != "com.ericmigi.pesty.images" }) {
            val image = withContext(Dispatchers.IO) { Incoming.image(applicationContext, uri) }
            if (image == null) failed++ else { library.add(Incoming.clip("image"), image, pairing); added++ }
        }
        val text = if (uris.isEmpty()) intent.getStringExtra(Intent.EXTRA_TEXT)?.let(Incoming::text) else null
        if (text != null) { library.add(text); added++ }
        if (added + failed == 0) return "Nothing to save"
        // What was not sent in time goes out when Pesty opens next.
        val sent = withTimeoutOrNull(20_000) { library.sendChanges() } == true
        return when {
            failed > 0 -> "$failed of ${uris.size} images could not be read"
            sent -> "Sent to Pesty"
            else -> "Saved. It will be sent when Pesty reaches the sync server"
        }
    }
}
