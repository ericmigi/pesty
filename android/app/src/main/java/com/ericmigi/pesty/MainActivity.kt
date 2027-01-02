package com.ericmigi.pesty

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Intent
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.text.format.DateUtils
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class MainActivity : ComponentActivity() {
    private val library get() = (application as PestyApp).library
    private var offered
        get() = (application as PestyApp).offered
        set(value) { (application as PestyApp).offered = value }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        if (savedInstanceState == null) offer(intent)
        setContent {
            MaterialTheme(colors()) {
                Surface(Modifier.fillMaxSize()) {
                    val pairing = library.pairing
                    if (pairing == null) PairingScreen { offered = it } else {
                        val owner = LocalLifecycleOwner.current
                        LaunchedEffect(pairing) {
                            owner.repeatOnLifecycle(Lifecycle.State.STARTED) { library.sync(pairing) }
                        }
                        LibraryScreen(library)
                    }
                }
                offered?.let { PairingDialog(it) }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        offer(intent)
    }

    private fun offer(intent: Intent) { intent.dataString?.let { offered = Pairing.parse(it) } }

    @Composable
    private fun colors(): ColorScheme {
        val dark = isSystemInDarkTheme()
        return when {
            Build.VERSION.SDK_INT < 31 -> if (dark) darkColorScheme() else lightColorScheme()
            dark -> dynamicDarkColorScheme(this)
            else -> dynamicLightColorScheme(this)
        }
    }

    // Any website can open a pairing link, so it never pairs by itself.
    @Composable
    private fun PairingDialog(pairing: Pairing) = AlertDialog(
        onDismissRequest = { offered = null },
        title = { Text("Pair with ${pairing.url}?") },
        text = { Text("Continue only if the code came from your own Mac. Clips already in this app are replaced.") },
        confirmButton = { TextButton({ (application as PestyApp).cameraRoll.turnOff(); library.pair(pairing); offered = null }) { Text("Pair") } },
        dismissButton = { TextButton({ offered = null }) { Text("Cancel") } },
    )
}

@Composable
private fun PairingScreen(offer: (Pairing) -> Unit) {
    var link by remember { mutableStateOf("") }
    val pairing = Pairing.parse(link)
    Column(
        Modifier.fillMaxSize().safeDrawingPadding().padding(32.dp),
        Arrangement.spacedBy(16.dp, Alignment.CenterVertically), Alignment.CenterHorizontally,
    ) {
        Text("Pair with your Mac", style = MaterialTheme.typography.headlineSmall)
        Text(
            "On your Mac, open Pesty Settings and choose Show pairing code. Scan it with a code scanner that opens links, or paste the link here.",
            textAlign = TextAlign.Center,
        )
        OutlinedTextField(
            link, { link = it }, label = { Text("Pairing link") }, singleLine = true,
            visualTransformation = PasswordVisualTransformation(), isError = link.isNotEmpty() && pairing == null,
        )
        Button({ pairing?.let(offer) }, enabled = pairing != null) { Text("Pair") }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun LibraryScreen(library: ClipLibrary) {
    val context = LocalContext.current
    var query by rememberSaveable { mutableStateOf("") }
    var boardId by rememberSaveable { mutableStateOf<String?>(null) }
    var menuOpen by remember { mutableStateOf(false) }
    var unpairing by remember { mutableStateOf(false) }
    val roll = (context.applicationContext as PestyApp).cameraRoll
    val allowPhotos = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        if (allowed) roll.turnOn()
        val message = if (allowed) "New photos and screenshots now go to your Mac" else "Pesty needs access to all photos for this"
        Toast.makeText(context, message, Toast.LENGTH_LONG).show()
    }
    val entries = library.entries
    val boards = remember(entries) { entries.mapNotNull { it.clip.board }.distinctBy { it.id }.sortedBy { it.name } }
    // Once its last clip is gone a pinboard has no chip to leave it by.
    val chosen = boardId.takeIf { id -> boards.any { it.id == id } }
    val grid = rememberLazyGridState()
    val shown = remember(entries, query, chosen) {
        // The grid would keep its first card in place, with new clips out of sight above it.
        Snapshot.withoutReadObservation { if (!grid.canScrollBackward) grid.requestScrollToItem(0) }
        val words = query.split(" ").filter { it.isNotEmpty() }
        entries.filter { (_, clip) ->
            (chosen == null || clip.board?.id == chosen) && words.all { word ->
                listOf(clip.title, clip.text, clip.app, clip.color, clip.board?.name).any { it?.contains(word, true) == true }
            }
        }
    }
    Scaffold(
        topBar = {
            TopAppBar({
                Column {
                    Text("Pesty")
                    Text(library.status, style = MaterialTheme.typography.labelSmall)
                }
            }, actions = {
                TextButton({ library.scope.launch { saveClipboard(context, library) } }) { Text("Save clipboard") }
                Box {
                    TextButton({ menuOpen = true }) { Text("More") }
                    DropdownMenu(menuOpen, { menuOpen = false }) {
                        DropdownMenuItem({ Text(if (roll.isOn) "Stop sending photos to Mac" else "Send new photos to Mac") }, {
                            menuOpen = false
                            if (roll.isOn) roll.turnOff() else allowPhotos.launch(CameraRoll.PERMISSION)
                        })
                        DropdownMenuItem({ Text("Unpair") }, { menuOpen = false; unpairing = true })
                    }
                }
            })
        },
    ) { padding ->
        Column(Modifier.padding(padding).consumeWindowInsets(padding).imePadding()) {
            OutlinedTextField(
                query, { query = it }, Modifier.fillMaxWidth().padding(horizontal = 12.dp),
                placeholder = { Text("Search") }, singleLine = true, shape = CircleShape,
            )
            if (boards.isNotEmpty()) Row(
                Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 12.dp),
                Arrangement.spacedBy(8.dp),
            ) {
                FilterChip(chosen == null, { boardId = null }, { Text("Clipboard") })
                boards.forEach { board ->
                    FilterChip(chosen == board.id, { boardId = board.id }, { Text(board.name) }, leadingIcon = {
                        Box(Modifier.size(10.dp).background(color(board.color), CircleShape))
                    })
                }
            }
            if (shown.isEmpty()) Text(
                if (query.isEmpty()) "What you copy on your Mac from now on shows up here." else "No clips match “$query”.",
                Modifier.fillMaxWidth().padding(48.dp), textAlign = TextAlign.Center,
            )
            LazyVerticalGrid(
                GridCells.Adaptive(165.dp), Modifier.fillMaxSize(), grid, contentPadding = PaddingValues(12.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(12.dp),
            ) { items(shown, { it.id }) { ClipCard(it, library) } }
        }
    }
    if (unpairing) AlertDialog(
        onDismissRequest = { unpairing = false },
        title = { Text("Unpair this device?") },
        text = { Text("Removes the clips from this device. Your Mac keeps them.") },
        confirmButton = { TextButton({ unpairing = false; roll.turnOff(); library.unpair() }) { Text("Unpair") } },
        dismissButton = { TextButton({ unpairing = false }) { Text("Cancel") } },
    )
}

private suspend fun saveClipboard(context: android.content.Context, library: ClipLibrary) {
    val data = context.getSystemService(ClipboardManager::class.java).primaryClip
    val item = data?.takeIf { it.itemCount > 0 }?.getItemAt(0)
    val uri = item?.uri
    val message = if (uri != null && context.contentResolver.getType(uri)?.startsWith("image/") == true) {
        val image = withContext(Dispatchers.IO) { Incoming.image(context, uri) }
        if (image != null) library.add(Incoming.clip("image"), image)
        if (image != null) "Saved" else "The image could not be read"
    } else {
        val clip = item?.coerceToText(context)?.toString()?.let(Incoming::text)
        if (clip != null) library.add(clip)
        if (clip != null) "Saved" else "The clipboard is empty"
    }
    Toast.makeText(context, message, Toast.LENGTH_SHORT).show()
    library.sendChanges()
}

private fun imageUri(context: android.content.Context, file: File) =
    FileProvider.getUriForFile(context, "com.ericmigi.pesty.images", file, "image." + imageType(file).substringAfter('/'))

/** The stored files have no extension, from which FileProvider would tell the type. */
class ImageProvider : FileProvider() {
    override fun getType(uri: Uri): String = runCatching {
        openFile(uri, "r")!!.use { file ->
            BitmapFactory.Options().apply { inJustDecodeBounds = true }
                .also { BitmapFactory.decodeFileDescriptor(file.fileDescriptor, null, it) }.outMimeType
        }
        // The clip may have been deleted since it was copied.
    }.getOrNull() ?: "image/png"
}

private fun imageType(file: File) = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    .also { BitmapFactory.decodeFile(file.path, it) }.outMimeType ?: "image/png"

private fun copy(context: android.content.Context, entry: Entry, library: ClipLibrary) {
    val clip = entry.clip
    val data = if (clip.type == "image") {
        val file = library.image(entry.id)
        if (!file.exists()) return
        ClipData(ClipDescription(OWN_LABEL, arrayOf(imageType(file))), ClipData.Item(imageUri(context, file)))
    } else {
        val text = clip.text ?: clip.color.orEmpty()
        if (clip.html != null) ClipData.newHtmlText(OWN_LABEL, text, clip.html) else ClipData.newPlainText(OWN_LABEL, text)
    }
    context.getSystemService(ClipboardManager::class.java).setPrimaryClip(data)
    // Android 13 and later show the copy themselves.
    if (Build.VERSION.SDK_INT < 33) Toast.makeText(context, "Copied", Toast.LENGTH_SHORT).show()
}

private fun share(context: android.content.Context, entry: Entry, library: ClipLibrary) {
    val intent = Intent(Intent.ACTION_SEND)
    if (entry.clip.type == "image") {
        val file = library.image(entry.id)
        if (!file.exists()) return
        val uri = imageUri(context, file)
        intent.setType(imageType(file)).putExtra(Intent.EXTRA_STREAM, uri).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        intent.clipData = ClipData.newRawUri(null, uri)
    } else intent.setType("text/plain").putExtra(Intent.EXTRA_TEXT, entry.clip.text ?: entry.clip.color)
    context.startActivity(Intent.createChooser(intent, null))
}

private fun color(hex: String) =
    hex.removePrefix("#").take(6).toLongOrNull(16)?.let { Color(0xFF000000 or it) } ?: Color.Gray

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ClipCard(entry: Entry, library: ClipLibrary) {
    val context = LocalContext.current
    val clip = entry.clip
    var menuOpen by remember { mutableStateOf(false) }
    // The same app always gets the same color; all are dark enough for white text.
    val header = Color.hsv(((clip.appId ?: clip.app).hashCode() % 360 + 360) % 360f, 0.6f, 0.45f)
    val name = clip.title?.takeIf { it.isNotEmpty() } ?: when (clip.type) {
        "richText" -> "Rich Text"
        else -> clip.type.replaceFirstChar { it.uppercase() }
    }
    val age = DateUtils.getRelativeTimeSpanString(clip.created, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS)
    Card(
        Modifier.height(200.dp).fillMaxWidth().combinedClickable(
            onClickLabel = "Copy", onLongClickLabel = "More actions",
            onLongClick = { menuOpen = true }, onClick = { copy(context, entry, library) },
        ),
    ) {
        Column(Modifier.fillMaxWidth().background(header).padding(10.dp)) {
            Text(name, color = Color.White, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(
                listOfNotNull(clip.app, age).joinToString(" · "), color = Color.White, maxLines = 1,
                overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelSmall,
            )
        }
        when (clip.type) {
            "image" -> {
                val picture by produceState<ImageBitmap?>(null, entry.id) {
                    value = withContext(Dispatchers.IO) { thumbnail(library.image(entry.id)) }
                }
                picture?.let { Image(it, "Image", Modifier.fillMaxSize(), contentScale = ContentScale.Crop) }
            }
            "color" -> Box(Modifier.fillMaxSize().background(color(clip.color.orEmpty())), Alignment.BottomStart) {
                Surface(Modifier.padding(8.dp), CircleShape) {
                    Text(clip.color.orEmpty(), Modifier.padding(horizontal = 8.dp, vertical = 4.dp), style = MaterialTheme.typography.labelSmall)
                }
            }
            // A long clip would be laid out in full just to be cut off.
            else -> Text(clip.text.orEmpty().take(600), Modifier.padding(10.dp), style = MaterialTheme.typography.bodySmall)
        }
        DropdownMenu(menuOpen, { menuOpen = false }) {
            DropdownMenuItem({ Text("Copy") }, { menuOpen = false; copy(context, entry, library) })
            DropdownMenuItem({ Text("Share") }, { menuOpen = false; share(context, entry, library) })
            DropdownMenuItem({ Text("Delete everywhere") }, { menuOpen = false; library.delete(entry) })
        }
    }
}

private fun thumbnail(file: File): ImageBitmap? {
    val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(file.path, options)
    options.inSampleSize = maxOf(1, Integer.highestOneBit(maxOf(1, minOf(options.outWidth, options.outHeight) / 400)))
    options.inJustDecodeBounds = false
    return BitmapFactory.decodeFile(file.path, options)?.asImageBitmap()
}
