package com.ericmigi.pesty

import android.app.Application
import android.content.Context
import android.util.AtomicFile
import android.util.Log
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.io.File
import java.io.FileNotFoundException
import java.net.HttpURLConnection
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

class PestyApp : Application() {
    /** A pairing link waiting for the user's answer, kept here so that it survives a rotation. */
    var offered by mutableStateOf<Pairing?>(null)
    val library by lazy { ClipLibrary(this) }
    val cameraRoll by lazy { CameraRoll(this) }

    override fun onCreate() {
        super.onCreate()
        cameraRoll.resume()
    }
}

data class Entry(val id: String, val clip: SyncClip, val unsent: Boolean = false)

/** The clips on this device and their sync with the server. Main thread only. */
class ClipLibrary(context: Context) {
    val scope: CoroutineScope = MainScope()
    var pairing by mutableStateOf<Pairing?>(null)
        private set
    var entries by mutableStateOf(emptyList<Entry>())
        private set
    var status by mutableStateOf("")
        private set

    private val images = File(context.filesDir, "images").apply { mkdirs() }
    private val file = AtomicFile(File(context.filesDir, "clips.json"))
    private val sending = Mutex()
    private var epoch = ""
    private var seq = 0L
    private var deletes = listOf<String>()
    /** Deleted here since launch. A page listed before the server knew must not bring them back. */
    private val deleted = mutableSetOf<String>()

    init {
        try {
            val json = JSONObject(String(file.readFully()))
            entries = json.getJSONArray("entries").let { list ->
                List(list.length()) {
                    val entry = list.getJSONObject(it)
                    Entry(entry.getString("id"), SyncClip.from(entry.getJSONObject("clip")), entry.getBoolean("unsent"))
                }
            }
            epoch = json.getString("epoch")
            seq = json.getLong("seq")
            deletes = json.getJSONArray("deletes").let { list -> List(list.length()) { list.getString(it) } }
            pairing = Pairing.parse(json.optString("link"))
        } catch (_: FileNotFoundException) {
        } catch (e: JSONException) { Log.e("Pesty", "clips.json is damaged, starting empty", e) }
    }

    fun image(id: String) = File(images, id)

    fun pair(pairing: Pairing) {
        unpair()
        this.pairing = pairing
        save()
    }

    fun unpair() {
        pairing = null
        images.listFiles()?.forEach { it.delete() }
        entries = emptyList()
        deletes = emptyList()
        epoch = ""
        seq = 0
        status = ""
        save()
    }

    /** [pairing] is the one the clip was meant for. */
    suspend fun add(clip: SyncClip, image: ByteArray? = null, pairing: Pairing? = this.pairing) {
        // The Mac names its records in upper case; so does the server.
        val id = UUID.randomUUID().toString().uppercase()
        if (image != null) withContext(Dispatchers.IO) { write(id, image) }
        if (this.pairing !== pairing) { image(id).delete(); return }
        entries = listOf(Entry(id, clip, unsent = true)) + entries
        save()
    }

    fun delete(entry: Entry) {
        remove(entry.id)
        // Also when it is unsent: an upload may be on its way.
        deletes = deletes + entry.id
        deleted += entry.id
        save()
        scope.launch { sendChanges() }
    }

    private fun remove(id: String) {
        entries = entries.filter { it.id != id }
        image(id).delete()
    }

    /** Syncs until cancelled. */
    suspend fun sync(pairing: Pairing) {
        val client = SyncClient(pairing)
        status = "Connecting…"
        var pause = 1_000L
        // The first answer comes at once, so the status is soon right.
        var wait = 0
        while (true) {
            sendChanges()
            try {
                pull(pairing, client, wait)
                wait = 45
                pause = 1_000
            } catch (e: Exception) {
                currentCoroutineContext().ensureActive()
                report(e)
                wait = 0
                delay(pause)
                pause = minOf(pause * 2, 30_000)
            }
        }
    }

    private fun report(e: Exception) {
        status = if (e is HttpStatus && e.code == 401) "This pairing link is no longer valid"
        else "Sync server not reachable. Away from home it needs Tailscale."
    }

    /** Returns whether everything made here is on the server. */
    suspend fun sendChanges(): Boolean = sending.withLock {
        val pairing = pairing ?: return false
        val client = SyncClient(pairing)
        try {
            // Looks again after every step: more may have been added meanwhile.
            while (true) {
                val entry = entries.lastOrNull { it.unsent }
                val id = deletes.firstOrNull()
                if (entry != null) {
                    val file = image(entry.id)
                    val isImage = entry.clip.type == "image"
                    if (isImage && !file.exists()) { remove(entry.id); save(); continue }
                    withContext(Dispatchers.IO) {
                        try { client.put(entry.clip, if (isImage) file.readBytes() else null, entry.id) }
                        // One that is too big for the server stays on this device.
                        catch (e: HttpStatus) { if (e.code != 413) throw e }
                    }
                    if (this.pairing !== pairing) return false
                    entries = entries.map { if (it.id == entry.id) it.copy(unsent = false) else it }
                } else if (id != null) {
                    withContext(Dispatchers.IO) { client.delete(id) }
                    if (this.pairing !== pairing) return false
                    deletes = deletes - id
                } else break
                save()
            }
            true
        } catch (e: Exception) {
            currentCoroutineContext().ensureActive()
            report(e)
            false
        }
    }

    private suspend fun changes(client: SyncClient, since: Long, wait: Int): SyncClient.Changes = coroutineScope {
        val open = AtomicReference<HttpURLConnection?>()
        val done = AtomicBoolean()
        val cancelled = AtomicBoolean()
        // Closing the connection is the only way out of a blocked read. Repeated,
        // since it does nothing to one that is still being set up.
        val closer = launch(Dispatchers.IO) {
            try { awaitCancellation() } finally {
                cancelled.set(true)
                while (!done.get()) { open.get()?.disconnect(); Thread.sleep(50) }
            }
        }
        try { withContext(Dispatchers.IO) { client.changes(since, wait, open::set, cancelled::get) } } finally {
            done.set(true)
            closer.cancel()
        }
    }

    private suspend fun pull(pairing: Pairing, client: SyncClient, wait: Int) {
        var page = changes(client, seq, wait)
        // This is cancelled only a moment after unpairing, and must not touch the next pairing.
        if (this.pairing !== pairing) return
        if (page.epoch != epoch) {
            if (epoch.isNotEmpty()) {
                page = changes(client, 0, 0)
                if (this.pairing !== pairing) return
                // A rebuilt server: what is worth keeping comes back from the Mac.
                entries.filter { !it.unsent }.forEach { remove(it.id) }
            }
            epoch = page.epoch
            seq = 0
        }
        try {
            for (change in page.items) {
                apply(change, pairing, client)
                if (this.pairing !== pairing) return
                // Also when the app is closed halfway, the next time starts here.
                seq = change.seq
            }
            seq = page.seq
        } finally { if (this.pairing === pairing) save() }
        status = "Up to date"
    }

    private suspend fun apply(change: SyncClient.Change, pairing: Pairing, client: SyncClient) {
        // The camera roll is for the Mac; the photos are here already.
        if (change.id in deletes || SyncClient.isPhoto(change.id)) return
        val record = try {
            withContext(Dispatchers.IO) { client.read(change) }
        } catch (e: Exception) { if (SyncClient.isBadRecord(e)) return else throw e }
        if (this.pairing !== pairing || change.id in deletes || change.id in deleted) return
        if (record == null) { remove(change.id); return }
        record.second?.let { image ->
            try { withContext(Dispatchers.IO) { write(change.id, image) } } finally {
                // Unpaired or deleted while it was being written.
                if (this.pairing !== pairing || change.id in deleted) image(change.id).delete()
            }
        }
        if (this.pairing !== pairing || change.id in deleted) return
        val others = entries.filter { it.id != change.id }
        val index = others.indexOfFirst { it.clip.created < record.first.created }.let { if (it < 0) others.size else it }
        entries = others.toMutableList().apply { add(index, Entry(change.id, record.first)) }
    }

    private fun write(id: String, data: ByteArray) {
        val target = AtomicFile(image(id))
        val stream = target.startWrite()
        try { stream.write(data); target.finishWrite(stream) } catch (e: Exception) { target.failWrite(stream); throw e }
    }

    // shortcut: rewrites every clip on each change, move to SQLite past some 10,000 clips
    private fun save() {
        val json = JSONObject().put("link", pairing?.link ?: "").put("epoch", epoch).put("seq", seq)
            .put("deletes", JSONArray(deletes))
            .put("entries", JSONArray(entries.map {
                JSONObject().put("id", it.id).put("clip", it.clip.toJson()).put("unsent", it.unsent)
            }))
        val stream = file.startWrite()
        try { stream.write(json.toString().toByteArray()); file.finishWrite(stream) } catch (e: Exception) {
            file.failWrite(stream)
            status = "Clips could not be saved"
        }
    }
}
