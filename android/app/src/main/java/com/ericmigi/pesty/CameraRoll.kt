package com.ericmigi.pesty

import android.Manifest
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Log
import androidx.core.content.edit
import java.io.ByteArrayOutputStream
import java.io.IOException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * Sends new camera photos and screenshots to the Mac. Android starts
 * [CameraRollJob] when one is saved, so nothing runs in between. The original
 * goes out over Wi-Fi; on mobile data a smaller copy does, until there is Wi-Fi.
 */
class CameraRoll(private val context: Context) {
    private class Photo(val id: Long, val added: Long, val name: String) {
        val uri: Uri get() = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id)
    }

    private val saved = context.getSharedPreferences("camera", Context.MODE_PRIVATE)
    private val jobs = context.getSystemService(JobScheduler::class.java)

    val isOn: Boolean get() = saved.contains("start") && context.checkSelfPermission(PERMISSION) == PackageManager.PERMISSION_GRANTED

    /** Only what is taken from now on. */
    fun turnOn() {
        // shortcut: ids start over if Android's media storage is cleared, and then it has to be turned on again
        val newest = context.contentResolver.query(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI, arrayOf(MediaStore.Images.Media._ID), null, null,
            "${MediaStore.Images.Media._ID} DESC",
        )?.use { if (it.moveToFirst()) it.getLong(0) else 0 }
        saved.edit { putLong("start", newest ?: 0) }
        watch()
    }

    fun turnOff() {
        saved.edit { clear() }
        listOf(WATCH, RETRY, ORIGINALS).forEach(jobs::cancel)
    }

    /** Android forgets the watch when the phone restarts. This also looks for what was taken meanwhile. */
    fun resume() {
        if (!isOn || jobs.getPendingJob(WATCH) != null) return
        watch()
        schedule(RETRY) { setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY) }
    }

    fun watch() = schedule(WATCH) {
        addTriggerContentUri(JobInfo.TriggerContentUri(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI, JobInfo.TriggerContentUri.FLAG_NOTIFY_FOR_DESCENDANTS))
        // The camera app writes a photo more than once.
        setTriggerContentUpdateDelay(1_500).setTriggerContentMaxDelay(10_000).setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
    }

    /** After 15 minutes, then twice as long each time, up to 4 hours. A new photo does not wait for it. */
    fun retryLater() = schedule(RETRY) {
        setMinimumLatency((15 * 60_000L) shl failures++.coerceAtMost(4)).setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
    }

    fun sendOriginalsOnWifi() {
        if (waiting.isNotEmpty()) schedule(ORIGINALS) { setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED) }
    }

    private fun schedule(id: Int, conditions: JobInfo.Builder.() -> JobInfo.Builder) {
        jobs.schedule(JobInfo.Builder(id, ComponentName(context, CameraRollJob::class.java)).conditions().build())
    }

    private var failures = 0

    private val sent: Set<String> get() = saved.getStringSet("sent", null).orEmpty()

    private var waiting: Set<String>
        get() = saved.getStringSet("waiting", null).orEmpty()
        set(value) = saved.edit { putStringSet("waiting", value) }

    /** Throws an [IOException] when the server cannot be reached. Off the main thread. */
    suspend fun send(pairing: Pairing) = sending.withLock {
        val client = SyncClient(pairing)
        val tried = mutableSetOf<Long>()
        while (true) {
            // Not simply the ones after the last: a night shot can take longer to be ready than the photo after it.
            val photo = photos("${MediaStore.Images.Media._ID} > ${saved.getLong("start", 0)}")
                .firstOrNull { "${it.id}" !in sent && tried.add(it.id) } ?: break
            val isMetered = isMetered
            val original = if (isMetered) null else original(photo)
            // Unreadable now may be readable next time.
            val image = original ?: smaller(photo) ?: continue
            put(client, pairing, photo, image, isOriginal = original != null)
            // Turned off meanwhile.
            currentCoroutineContext().ensureActive()
            if (isMetered) waiting = waiting + "${photo.id}"
            markSent(photo.id)
        }
        for (id in waiting.sorted()) {
            if (isMetered) return@withLock
            val photo = photos("${MediaStore.Images.Media._ID} = ${id.toLong()}").firstOrNull()
            val original = photo?.let(::original)
            // Not if the Mac deleted it meanwhile.
            if (photo != null && original != null && client.exists(pairing.photoId(photo.id, photo.added))) {
                put(client, pairing, photo, original, isOriginal = true)
            }
            currentCoroutineContext().ensureActive()
            waiting = waiting - id
        }
        failures = 0
    }

    private val isMetered get() = context.getSystemService(ConnectivityManager::class.java).isActiveNetworkMetered

    private fun markSent(id: Long) {
        val ids = (sent.map(String::toLong) + id).sorted()
        // Nothing still in the works is hundreds of photos behind.
        val old = if (ids.size > 500) ids.take(200) else emptyList()
        saved.edit {
            putStringSet("sent", (ids - old.toSet()).map(Long::toString).toSet())
            old.lastOrNull()?.let { putLong("start", it) }
        }
    }

    private fun put(client: SyncClient, pairing: Pairing, photo: Photo, image: ByteArray, isOriginal: Boolean) {
        val name = if (isOriginal) photo.name else photo.name.substringBeforeLast('.') + ".jpg"
        val clip = SyncClip(type = "image", created = photo.added * 1000, app = Build.MODEL, title = name)
        try { client.put(clip, image, pairing.photoId(photo.id, photo.added)) } catch (e: HttpStatus) { if (e.code != 413) throw e }
    }

    /** Android leaves the place it was taken out of what it hands over. Null if it is gone or too big. */
    private fun original(photo: Photo): ByteArray? = runCatching {
        context.contentResolver.openFileDescriptor(photo.uri, "r")!!.use { check(it.statSize <= SyncClient.IMAGE_LIMIT) }
        context.contentResolver.openInputStream(photo.uri)!!.use { it.readBytes() }.takeIf { it.size in 1..SyncClient.IMAGE_LIMIT }
    }.getOrNull()

    private fun smaller(photo: Photo): ByteArray? = runCatching {
        val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(context.contentResolver, photo.uri)) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            val scale = 1600f / maxOf(info.size.width, info.size.height)
            if (scale < 1) decoder.setTargetSize(
                (info.size.width * scale).toInt().coerceAtLeast(1), (info.size.height * scale).toInt().coerceAtLeast(1))
        }
        ByteArrayOutputStream().also { check(bitmap.compress(Bitmap.CompressFormat.JPEG, 85, it)) }.toByteArray()
    }.getOrNull()

    private fun photos(where: String): List<Photo> {
        val columns = arrayOf(
            MediaStore.Images.Media._ID, MediaStore.Images.Media.DATE_ADDED, MediaStore.Images.Media.DISPLAY_NAME)
        val folder = MediaStore.Images.Media.RELATIVE_PATH
        return context.contentResolver.query(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI, columns,
            "$where AND ($folder LIKE 'DCIM/Camera/%' OR $folder LIKE '%/Screenshots/%')", null, MediaStore.Images.Media._ID,
        )?.use { rows ->
            generateSequence { if (rows.moveToNext()) rows else null }.map {
                Photo(it.getLong(0), it.getLong(1), it.getString(2) ?: "Photo.jpg")
            }.toList()
        }.orEmpty()
    }

    companion object {
        val PERMISSION = if (Build.VERSION.SDK_INT >= 33) Manifest.permission.READ_MEDIA_IMAGES else Manifest.permission.READ_EXTERNAL_STORAGE
        const val WATCH = 1
        private const val RETRY = 2
        private const val ORIGINALS = 3
        private val sending = Mutex()
    }
}

class CameraRollJob : JobService() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val running = mutableMapOf<Int, Job>()

    override fun onStartJob(params: JobParameters): Boolean {
        val app = application as PestyApp
        // Read here: the library belongs to the main thread.
        val pairing = app.library.pairing ?: return false
        running[params.jobId] = scope.launch {
            val failed = try { app.cameraRoll.send(pairing); false } catch (e: IOException) {
                Log.w("Pesty", "photos not sent: ${e.javaClass.simpleName}")
                true
            }
            launch(Dispatchers.Main) {
                // Null if Android stopped the job meanwhile.
                if (running.remove(params.jobId) == null) return@launch
                // Scheduling the watch again is what ends it. Android asks for that
                // instead of jobFinished, which could miss a photo taken meanwhile.
                if (params.jobId != CameraRoll.WATCH || !app.cameraRoll.isOn) jobFinished(params, false)
                again(params, failed)
            }
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        val job = running.remove(params.jobId) ?: return false
        job.cancel()
        again(params, failed = true)
        // Wi-Fi may have gone.
        (application as PestyApp).cameraRoll.sendOriginalsOnWifi()
        return false
    }

    /** A job runs once, and the watch ends with it. */
    private fun again(params: JobParameters, failed: Boolean) {
        val roll = (application as PestyApp).cameraRoll
        if (!roll.isOn) return
        if (params.jobId == CameraRoll.WATCH) roll.watch()
        if (failed) roll.retryLater() else roll.sendOriginalsOnWifi()
    }

    override fun onDestroy() = scope.cancel()
}

/** Starting the app is all it takes: [PestyApp] resumes the watch. */
class StartReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {}
}
