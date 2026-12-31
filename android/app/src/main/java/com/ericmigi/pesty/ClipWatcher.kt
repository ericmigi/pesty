package com.ericmigi.pesty

import android.annotation.SuppressLint
import android.app.Instrumentation
import android.app.UiAutomation
import android.content.ClipDescription
import android.content.ClipboardManager
import android.net.Uri
import android.os.Bundle
import android.os.SystemClock
import android.util.Log
import androidx.annotation.RequiresApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** The label of what Pesty itself copies. */
const val OWN_LABEL = "Pesty"

/**
 * Sees every copy on the phone. Android shows the clipboard only to the app in
 * front, but also to adb's shell user, which can lend that one permission to an
 * app it instruments: `watch.sh` starts this. It only waits for Android to
 * report a copy; there is no polling, and no network use between copies.
 */
@RequiresApi(31)
class ClipWatcher : Instrumentation() {
    private val library by lazy { (targetContext.applicationContext as PestyApp).library }
    /** The last copy and when it was made. */
    private var last: Pair<Any, Long>? = null

    override fun onCreate(arguments: Bundle?) = start()

    // Never finishes: that would end the process, and with it the permission.
    @SuppressLint("BlockedPrivateApi", "DiscouragedPrivateApi", "PrivateApi", "SoonBlockedPrivateApi")
    override fun onStart() {
        val automation = getUiAutomation(UiAutomation.FLAG_DONT_USE_ACCESSIBILITY)
        automation.adoptShellPermissionIdentity("android.permission.READ_CLIPBOARD_IN_BACKGROUND")
        // The permission stays. The connection would lock out other tools, such as uiautomator.
        UiAutomation::class.java.getDeclaredMethod("disconnect").invoke(automation)
        runOnMainSync {
            val clipboard = targetContext.getSystemService(ClipboardManager::class.java)
            clipboard.addPrimaryClipChangedListener {
                try { save(clipboard) } catch (e: RuntimeException) { Log.w("Pesty", "copy not saved: ${e.javaClass.name}") }
            }
        }
        Log.i("Pesty", "watching the clipboard")
    }

    private fun save(clipboard: ClipboardManager) {
        val previous = last
        last = null
        // The description first, so that a password is not even read.
        if (isPrivate(clipboard.primaryClipDescription ?: return)) return
        val data = clipboard.primaryClip?.takeIf { it.itemCount > 0 } ?: return
        val about = data.description
        if (isPrivate(about)) return
        val item = data.getItemAt(0)
        val uri = item.uri
        val content: Any = uri?.takeIf { about.hasMimeType("image/*") && it.scheme == "content" }
            ?: item.text?.toString() ?: uri?.takeIf { it.scheme == "http" || it.scheme == "https" }?.toString() ?: return
        // Many apps set the clipboard twice for one copy.
        val now = SystemClock.elapsedRealtime()
        last = content to now
        if (previous != null && previous.first == content && now - previous.second < 1_500) return
        val pairing = library.pairing ?: return
        library.scope.launch {
            if (content is Uri) {
                val bytes = withContext(Dispatchers.IO) { Incoming.image(targetContext, content) } ?: return@launch
                library.add(Incoming.clip("image"), bytes, pairing)
            } else library.add(Incoming.text(content as String) ?: return@launch, pairing = pairing)
            // What cannot be sent now goes out with the next copy, or when Pesty opens.
            library.sendChanges()
        }
    }

    /** Password managers mark what must not be kept. */
    private fun isPrivate(about: ClipDescription) =
        about.label == OWN_LABEL || about.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE) == true
}
