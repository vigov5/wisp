package dev.vigov5.wisp

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Log
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.documentfile.provider.DocumentFile
import androidx.lifecycle.lifecycleScope
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterShellArgs
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext

// Extends FlutterFragmentActivity (not FlutterActivity) so local_auth's
// BiometricPrompt can attach — it requires a FragmentActivity host.
class MainActivity : FlutterFragmentActivity() {

    companion object {
        private const val REQUEST_CODE_PICK_FILES = 2001
        private const val REQUEST_CODE_PICK_FOLDER = 2002
        private const val REQUEST_CODE_PICK_SAVE_FOLDER = 2003
        private const val REQUEST_CODE_POST_NOTIF = 4801
        private const val OPEN_TAG = "WispOpenFolder"
        private const val SHARE_TAG = "WispShare"
        private const val PICK_TAG = "WispPick"

        // MediaStore's on-disk name for a row whose IS_PENDING is still set.
        // Skipped by the folder walk; see [collectTreeFiles].
        private const val PENDING_MEDIA_PREFIX = ".pending-"

        // Depth limit for a transfer path built from a picked folder, matching
        // the core's own cap.  Guards against a provider reporting a cyclic or
        // absurdly deep tree.
        private const val MAX_TREE_DEPTH = 32

        // Minimum bytes copied between two "onPickProgress" events.  Throttles
        // the platform-channel chatter during a multi-GB copy to ~1 event per
        // 8 MB (≈375 events for a 3 GB file) while still animating smoothly.
        private const val PROGRESS_EMIT_BYTES = 8L * 1024 * 1024

        // Free space the fallback copy has to leave behind.  Filling /data
        // does not merely fail the copy: the platform starts killing
        // processes and the device stays wedged until something clears the
        // cache.  Sharing a 6.2 GB file into 6.3 GB of headroom did exactly
        // that — the copy ran to within 190 MB of the end of the disk and
        // took the app down with it.  Android's own low-storage threshold
        // sits near 500 MB, so stop short of it.
        private const val COPY_HEADROOM_BYTES = 512L * 1024 * 1024

        // How much a running copy may write between free-space checks.  The
        // pre-flight check covers providers that report a size; this catches
        // the ones that do not.
        private const val SPACE_RECHECK_BYTES = 32L * 1024 * 1024

        // Why a shared or picked source could not be prepared, as the Dart
        // side reads it.
        private const val REJECT_NO_SPACE = "no_space"
        private const val REJECT_UNREADABLE = "unreadable"
    }

    private lateinit var bridge: PlatformBridge

    private var pendingResult: MethodChannel.Result? = null
    private var pendingFolderResult: MethodChannel.Result? = null
    private var pendingSaveFolderResult: MethodChannel.Result? = null

    // Monotonic suffix that keeps every cached copy in its own directory.
    // A millisecond timestamp alone is not unique: a large batch copies small
    // images far faster than 1 ms, so several land in the same directory, and
    // any two sharing a display name (or both falling back to "picked_file"
    // when DISPLAY_NAME is unavailable) resolve to one path — the second
    // silently overwrites the first and the draft carries a duplicate entry
    // instead of the file the user picked.
    private val pickedCopySeq = AtomicLong(0L)

    // Set by the "cancelPick" channel call while a pick is still resolving.
    //
    // Checked between files rather than mid-file: a folder pick spends its time
    // in a loop of one binder round trip per file — 27-37 s for 1911 of them —
    // so a cancel lands within one of those, which is close enough to instant
    // and needs no way to interrupt a call already in flight.
    private val pickCancelled = AtomicBoolean(false)

    // By id rather than through `provideFlutterEngine`: the fragment destroys an
    // engine it was handed that way together with the activity, and only leaves
    // a cached one running.
    override fun getCachedEngineId(): String = WispEngine.CACHE_ID

    override fun onCreate(savedInstanceState: Bundle?) {
        // First, because restoring a saved fragment attaches the engine from
        // inside super.onCreate.
        bridge = WispEngine.attach(this, FlutterShellArgs.fromIntent(intent).toArray())
        super.onCreate(savedInstanceState)
        bridge.usb.notifyIntent(intent)
        if (!bridge.sharesPulled) {
            bridge.initialSharedFiles = extractSharedFilesAsync(intent)
            bridge.initialSharedText = extractSharedText(intent)
            return
        }
        // Dart outlived the previous activity, so it will not ask for the
        // launch share again. A restored or recents-relaunched activity carries
        // the old intent, whose share has already been delivered.
        val replayed = savedInstanceState != null ||
            (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
        if (!replayed) deliverShare(intent)
    }

    override fun onDestroy() {
        // Dart may outlive this activity, and would otherwise wait forever for
        // a picker that can no longer answer.
        pendingResult?.success(null)
        pendingResult = null
        pendingFolderResult?.success(null)
        pendingFolderResult = null
        pendingSaveFolderResult?.success(null)
        pendingSaveFolderResult = null
        super.onDestroy()
        WispEngine.detach(this)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // Persist the new intent so any later getIntent() lookups see it
        // (otherwise we'd keep re-reading the original launch intent).
        setIntent(intent)
        bridge.usb.notifyIntent(intent)
        deliverShare(intent)
    }

    private fun deliverShare(intent: Intent) {
        // Text shares carry EXTRA_TEXT and no EXTRA_STREAM — route them to the
        // Share-text flow instead of the (empty) file pipeline.
        val sharedText = extractSharedText(intent)
        if (sharedText != null) {
            bridge.deliverSharedText(sharedText)
            return
        }

        val deferred = extractSharedFilesAsync(intent) ?: return
        lifecycleScope.launch {
            val files = try {
                deferred.await()
            } catch (_: Exception) {
                return@launch
            }
            // A share that resolved nothing at all still has to travel: the
            // rejections are the only thing that explains the empty draft.
            if (files.values.all { (it as? List<*>).isNullOrEmpty() }) return@launch
            bridge.deliverSharedFiles(files)
        }
    }

    // Returns null when the intent isn't a share intent so the caller can
    // skip it entirely; otherwise kicks off the URI resolve on
    // Dispatchers.IO and returns the in-flight Deferred.  Tied to
    // lifecycleScope so the work is cancelled if the activity dies.
    private fun extractSharedFilesAsync(intent: Intent?): Deferred<Map<String, Any?>>? {
        if (intent == null) return null
        if (intent.action != Intent.ACTION_SEND &&
            intent.action != Intent.ACTION_SEND_MULTIPLE
        ) return null
        return lifecycleScope.async(Dispatchers.IO) {
            extractSharedFilesFromIntent(intent) ?: emptyShare()
        }
    }

    private fun emptyShare(): Map<String, Any?> = mapOf(
        "sources" to emptyList<Map<String, Any?>>(),
        "rejected" to emptyList<Map<String, Any?>>(),
    )

    // Returns the plain text of an ACTION_SEND text/plain share, or null when
    // the intent isn't a text share.  A file share (EXTRA_STREAM present) is
    // left to the file pipeline even if it also carries a text caption.
    private fun extractSharedText(intent: Intent?): String? {
        if (intent == null) return null
        if (intent.action != Intent.ACTION_SEND) return null
        // Same URI source as the file pipeline, so a ClipData-only file share
        // is never mistaken for a text share (and vice versa).
        if (sharedUris(intent).isNotEmpty()) return null
        val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        return text?.takeIf { it.isNotEmpty() }
    }

    /// The file_picker calls that need an activity: pickers and viewers. The
    /// rest are answered by [PlatformBridge], which outlives this one.
    fun handleFileCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pickFiles" -> {
                if (pendingResult != null) {
                    result.error("ALREADY_PICKING", "A file pick is already in progress", null)
                    return
                }
                pendingResult = result
                // A cancel from the previous pick must not kill this one.
                pickCancelled.set(false)
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = "*/*"
                    putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                }
                @Suppress("DEPRECATION")
                startActivityForResult(intent, REQUEST_CODE_PICK_FILES)
            }
            "pickFolder" -> {
                if (pendingFolderResult != null) {
                    result.error("ALREADY_PICKING", "A folder pick is already in progress", null)
                    return
                }
                pendingFolderResult = result
                pickCancelled.set(false)
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                @Suppress("DEPRECATION")
                startActivityForResult(intent, REQUEST_CODE_PICK_FOLDER)
            }
            "pickSaveFolder" -> {
                if (pendingSaveFolderResult != null) {
                    result.error("ALREADY_PICKING", "A folder pick is already in progress", null)
                    return
                }
                pendingSaveFolderResult = result
                val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                @Suppress("DEPRECATION")
                startActivityForResult(intent, REQUEST_CODE_PICK_SAVE_FOLDER)
            }
            "cancelPick" -> {
                // Only a flag. The resolve loop owns the unwinding, so this
                // returns at once rather than making the UI wait on cleanup
                // it cannot see.
                pickCancelled.set(true)
                result.success(null)
            }
            "openSavedFolder" -> openSavedFolder(call, result)
            "openFileUri" -> openFileUri(call, result)
            else -> result.notImplemented()
        }
    }

    // Pulls file URIs out of an ACTION_SEND / ACTION_SEND_MULTIPLE intent and
    // resolves each one through the same descriptor-first path the file picker
    // uses.  Returns null when the intent isn't a share intent at all so the
    // caller can distinguish "no share" from "empty share".
    private suspend fun extractSharedFilesFromIntent(intent: Intent?): Map<String, Any?>? {
        if (intent == null) return null
        if (intent.action != Intent.ACTION_SEND &&
            intent.action != Intent.ACTION_SEND_MULTIPLE
        ) return null
        val uris = sharedUris(intent)
        Log.i(SHARE_TAG, "share intent ${intent.action}: ${uris.size} uri(s)")
        // A share has no cancel affordance of its own, so this only fires if a
        // cancel flag outlived the pick that set it. An empty share is the
        // right answer either way: it is what the caller already renders when
        // nothing could be read.
        val resolved = resolveSendSources(uris) ?: return emptyShare()
        if (resolved.sources.size < uris.size) {
            Log.w(
                SHARE_TAG,
                "share intent: ${uris.size - resolved.sources.size} of ${uris.size} " +
                    "uri(s) could not be read",
            )
        }
        return mapOf("sources" to resolved.sources, "rejected" to resolved.rejected)
    }

    // The URIs a share intent carries, preferring ClipData over EXTRA_STREAM.
    //
    // ClipData is the authoritative list: the platform mirrors EXTRA_STREAM
    // into it (Intent.migrateExtraStreamToClipData) precisely because that is
    // what carries the read grants, and a sender may populate only ClipData.
    // Google Photos does exactly that once a selection gets large — sharing 3
    // photos arrived with both, sharing 91 arrived with a 91-item ClipData and
    // no usable EXTRA_STREAM, so an EXTRA_STREAM-only reader silently saw an
    // empty share and dropped the whole batch on the floor.  EXTRA_STREAM
    // remains the fallback for senders that skip ClipData.
    private fun sharedUris(intent: Intent): List<Uri> {
        val clip = intent.clipData
        if (clip != null && clip.itemCount > 0) {
            // Only readable stream URIs.  A shared link arrives as a ClipData
            // item whose URI is the http(s) address itself; treating that as a
            // file would swallow the text share and produce nothing.
            val fromClip = (0 until clip.itemCount)
                .mapNotNull { clip.getItemAt(it).uri }
                .filter {
                    it.scheme == ContentResolver.SCHEME_CONTENT ||
                        it.scheme == ContentResolver.SCHEME_FILE
                }
            if (fromClip.isNotEmpty()) return fromClip
        }
        return when (intent.action) {
            Intent.ACTION_SEND -> {
                val uri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                }
                if (uri != null) listOf(uri) else emptyList()
            }
            else -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableArrayListExtra(
                        Intent.EXTRA_STREAM,
                        Uri::class.java,
                    )?.toList().orEmpty()
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
                        ?.toList()
                        .orEmpty()
                }
            }
        }
    }

    // Holds the screen awake for the duration of a transfer.
    //
    // FLAG_KEEP_SCREEN_ON only applies while this activity is visible, which is
    // exactly the case worth covering: a transfer the user is watching, where a
    // screen timeout would otherwise drop Wi-Fi into power-save and cost ~4x
    // throughput. Once Wisp is backgrounded the platform sleeps the screen no
    // matter what an app asks for; from there the foreground service's wake lock
    // is what keeps the transfer itself running.
    fun applyKeepScreenOn(enabled: Boolean) {
        if (enabled) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    // Opens the system Tethering settings so the user can flip on USB
    // tethering (Android has no public API to toggle it programmatically).
    // The dedicated TetherSettings screen isn't a documented component, so we
    // fall back through progressively-broader settings panels per device.
    fun openTetherSettings(result: MethodChannel.Result) {
        val intents = listOf(
            Intent().setClassName(
                "com.android.settings",
                "com.android.settings.TetherSettings",
            ),
            Intent(Settings.ACTION_WIRELESS_SETTINGS),
            Intent(Settings.ACTION_SETTINGS),
        )
        for (intent in intents) {
            try {
                startActivity(intent)
                result.success(true)
                return
            } catch (_: ActivityNotFoundException) {
                // Try the next, broader fallback.
            } catch (_: SecurityException) {
                // Some OEMs guard the hidden component; fall through.
            }
        }
        result.success(false)
    }

    fun ensureNotificationPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        if (!granted) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQUEST_CODE_POST_NOTIF,
            )
        }
    }

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == UsbAoaChannel.REQUEST_CODE_VPN_CONSENT) {
            bridge.usb.onVpnConsentResult(resultCode == Activity.RESULT_OK)
            return
        }
        if (requestCode == REQUEST_CODE_PICK_FILES) {
            val result = pendingResult
            pendingResult = null
            if (result == null) {
                super.onActivityResult(requestCode, resultCode, data)
                return
            }
            if (resultCode != Activity.RESULT_OK || data == null) {
                result.success(
                    mapOf(
                        "paths" to emptyList<String>(),
                        "bytesCopied" to 0L,
                        "copyElapsedMicros" to 0L,
                    ),
                )
                return
            }
            val uris = mutableListOf<Uri>()
            val clipData = data.clipData
            if (clipData != null) {
                for (i in 0 until clipData.itemCount) {
                    uris.add(clipData.getItemAt(i).uri)
                }
            } else {
                data.data?.let { uris.add(it) }
            }
            // Copy on Dispatchers.IO so a multi-GB pick never blocks the main
            // Runs on Dispatchers.IO because the fallback copy still can, so a
            // pick that lands there never blocks the main thread (which froze
            // the UI / triggered an ANR).  Copy progress is streamed back via
            // "onPickProgress"; a pick that copies nothing — the common case
            // now — finishes without emitting any.
            bridge.scope.launch {
                val pickResult = withContext(Dispatchers.IO) {
                    val startedNanos = SystemClock.elapsedRealtimeNanos()
                    var lastEmit = 0L
                    val resolved = resolveSendSources(uris) { copied, copyTotal, index ->
                        if (copied - lastEmit >= PROGRESS_EMIT_BYTES) {
                            lastEmit = copied
                            emitPickProgress(copied, copyTotal, index, uris.size)
                        }
                    } ?: return@withContext cancelledPick()
                    val bytesCopied = resolved.sources
                        .filter { it["copied"] == true }
                        .sumOf { it["size"] as Long }
                    if (bytesCopied > 0L) {
                        emitPickProgress(bytesCopied, bytesCopied, uris.size, uris.size)
                    }
                    mapOf(
                        "sources" to resolved.sources,
                        "rejected" to resolved.rejected,
                        "bytesCopied" to bytesCopied,
                        "copyElapsedMicros" to
                            (SystemClock.elapsedRealtimeNanos() - startedNanos) / 1_000L,
                    )
                }
                result.success(pickResult)
            }
            return
        }
        if (requestCode == REQUEST_CODE_PICK_FOLDER) {
            val result = pendingFolderResult
            pendingFolderResult = null
            if (result == null) {
                super.onActivityResult(requestCode, resultCode, data)
                return
            }
            val treeUri = data?.data
            if (resultCode != Activity.RESULT_OK || treeUri == null) {
                result.success(null)
                return
            }
            contentResolver.takePersistableUriPermission(
                treeUri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION,
            )
            val rootDoc = FastDocumentFile.fromTreeUri(this, treeUri)
            // Off the main thread, same as the file pick above.  Only the files
            // that could not be sent from a descriptor are copied, and how many
            // that is isn't known until the tree has been walked, so progress
            // stays indeterminate (totalBytes = 0).
            bridge.scope.launch {
                val res = withContext(Dispatchers.IO) {
                    val startedNanos = SystemClock.elapsedRealtimeNanos()
                    var lastEmit = 0L
                    var lastFileEmit = -PROGRESS_EMIT_FILES
                    val tree = resolveTreeSources(
                        rootDoc,
                        onCopyProgress = { copied ->
                            if (copied - lastEmit >= PROGRESS_EMIT_BYTES) {
                                lastEmit = copied
                                emitPickProgress(copied, 0L, 0, 1)
                            }
                        },
                        onFileProgress = { resolved, total ->
                            // Throttled by file count for the same reason the
                            // copy is throttled by bytes: 1911 channel hops in
                            // 27 s would cost more than the work they describe.
                            // Every 16 gives ~4 updates a second, which a
                            // progress bar cannot use more of anyway.
                            if (resolved - lastFileEmit >= PROGRESS_EMIT_FILES ||
                                resolved == total
                            ) {
                                lastFileEmit = resolved
                                emitPickProgress(0L, 0L, resolved, total)
                            }
                        },
                    ) ?: return@withContext cancelledPick()
                    mapOf(
                        // A tree has no filesystem path, so the URI is what the
                        // draft keys this item by.
                        "identity" to treeUri.toString(),
                        "name" to tree.name,
                        "sources" to tree.sources,
                        "rejected" to tree.rejected,
                        "sizeBytes" to tree.totalBytes,
                        "bytesCopied" to tree.copiedBytes,
                        "copyElapsedMicros" to
                            (SystemClock.elapsedRealtimeNanos() - startedNanos) / 1_000L,
                    )
                }
                result.success(res)
            }
            return
        }
        if (requestCode == REQUEST_CODE_PICK_SAVE_FOLDER) {
            val result = pendingSaveFolderResult
            pendingSaveFolderResult = null
            if (result == null) {
                super.onActivityResult(requestCode, resultCode, data)
                return
            }
            val treeUri = data?.data
            if (resultCode != Activity.RESULT_OK || treeUri == null) {
                result.success(null)
                return
            }
            // Persist both read and write permissions so the app can save
            // files to this folder across sessions without re-prompting.
            contentResolver.takePersistableUriPermission(
                treeUri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
            val docFile = DocumentFile.fromTreeUri(this, treeUri)
            val displayName = docFile?.name ?: treeUri.lastPathSegment ?: "Selected folder"
            result.success(mapOf("uri" to treeUri.toString(), "displayName" to displayName))
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    // Resolves picked or shared URIs into sources the core can open, handing
    // back a live descriptor wherever the platform allows one and falling
    // back to the old cache copy only where it does not.  That is the whole
    // point of the exercise: a 6 GB pick used to need 6 GB of free space
    // before the transfer could even start.
    //
    // Descriptors are handed out largest-first, because the budget is what
    // limits how many sources can skip the copy and the big ones are the ones
    // that hurt.
    //
    // Each returned map carries `path` (what Rust opens), `name` (what the
    // receiver sees — a descriptor path ends in the fd number, so the real
    // name has to travel separately), `size` and `copied`.
    /// `null` when the user cancelled part-way; see [pickCancelled].
    private suspend fun resolveSendSources(
        uris: List<Uri>,
        onCopyProgress: (copiedTotal: Long, copyTotal: Long, index: Int) -> Unit = { _, _, _ -> },
    ): SendSources? {
        val names = uris.map { sanitizeFileName(resolveFileName(it)) }
        val sizes = uris.map { resolveSize(it) ?: 0L }
        val resolved = arrayOfNulls<Map<String, Any?>>(uris.size)
        val rejected = mutableListOf<Map<String, Any?>>()

        // Concurrent for the same reason the folder pick is: each openForSend is
        // a ~14 ms binder round trip, and a large multi-select (a 91-photo
        // share) waited through all of them one at a time. Distinct indices, so
        // no lock beyond openForSend's own; the copy fallback below stays serial
        // because it competes for the disk-space budget.
        val slots = Semaphore(DESTINATION_CONCURRENCY)
        coroutineScope {
            for (index in uris.indices.sortedByDescending { sizes[it] }) {
                launch(Dispatchers.IO) {
                    slots.withPermit {
                        if (pickCancelled.get()) return@withPermit
                        val fdPath = SendDescriptors.openForSend(this@MainActivity, uris[index]) ?: return@withPermit
                        resolved[index] = mapOf(
                            "path" to fdPath,
                            "name" to names[index],
                            // Not every provider fills in OpenableColumns.SIZE.
                            // Fall back to the descriptor rather than to
                            // `File(fdPath).length()`: statting the path is the
                            // same walk that opening it fails.
                            "size" to
                                (sizes[index].takeIf { it > 0L }
                                    ?: SendDescriptors.descriptorLength(fdPath)),
                            "copied" to false,
                        )
                    }
                }
            }
        }
        if (pickCancelled.get()) return null

        val copyTotal = uris.indices.filter { resolved[it] == null }.sumOf { sizes[it] }
        var copiedBefore = 0L
        for (index in uris.indices) {
            if (pickCancelled.get()) return null
            if (resolved[index] != null) continue
            // Refuse up front what the disk cannot hold, rather than writing
            // gigabytes and discovering it at the far end.  A provider that
            // never reports a size falls through to the running check inside
            // the copy itself.
            val needed = sizes[index]
            val spare = copyBudgetBytes()
            if (needed > spare) {
                Log.w(
                    PICK_TAG,
                    "no room to copy ${names[index]}: needs $needed B, $spare B spare",
                )
                rejected.add(rejection(names[index], REJECT_NO_SPACE, needed))
                copiedBefore += needed
                continue
            }
            val path = copyUriToCache(uris[index]) { fileCopied ->
                onCopyProgress(copiedBefore + fileCopied, copyTotal, index)
            }
            copiedBefore += needed
            if (path == null) {
                val reason = if (copyBudgetBytes() <= 0L) REJECT_NO_SPACE else REJECT_UNREADABLE
                rejected.add(rejection(names[index], reason, needed))
                continue
            }
            resolved[index] = mapOf(
                "path" to path,
                "name" to names[index],
                "size" to File(path).length(),
                "copied" to true,
            )
        }

        val fdCount = resolved.count { it != null && it["copied"] == false }
        Log.i(
            PICK_TAG,
            "resolved ${resolved.count { it != null }}/${uris.size} source(s), " +
                "$fdCount without a copy",
        )
        return SendSources(resolved.filterNotNull(), rejected)
    }

    private data class SendSources(
        val sources: List<Map<String, Any?>>,
        val rejected: List<Map<String, Any?>>,
    )

    // Bytes the fallback copy may still write before it would put the device
    // into low storage.  Zero once the cache filesystem is down to the
    // headroom we refuse to spend.
    private fun copyBudgetBytes(): Long =
        (cacheDir.usableSpace - COPY_HEADROOM_BYTES).coerceAtLeast(0L)

    // One source the platform left us no way to prepare, in the shape the
    // Dart side turns into a message.
    private fun rejection(
        name: String,
        reason: String,
        requiredBytes: Long,
    ): Map<String, Any?> = mapOf(
        "name" to name,
        "reason" to reason,
        "requiredBytes" to requiredBytes,
        "availableBytes" to copyBudgetBytes(),
    )

    // Resolves a picked SAF tree into sources.  A tree offers no single handle
    // to open, so a folder travels as one descriptor per file, each carrying
    // its path within the folder for the receiver to rebuild the tree from.
    //
    // Whatever does not fit the descriptor budget (or cannot be opened) is
    // copied into one cache directory that mirrors the folder, and that
    // directory is handed over as a single ordinary source — the core walks it
    // and derives the same relative paths.  So the two kinds mix within one
    // folder without either needing to know about the other.
    // What a cancelled pick hands back.
    //
    // Null, which is the same shape a dismissed system picker produces, so no
    // caller needs a new case for it. The descriptors opened before the cancel
    // are closed here: nothing partly prepared may reach Dart, or the draft
    // would hold paths to files the core can no longer read.
    private fun cancelledPick(): Map<String, Any?>? {
        Log.i(PICK_TAG, "pick cancelled, releasing what was opened")
        SendDescriptors.release()
        return null
    }

    /// `null` when the user cancelled part-way; see [pickCancelled].
    private suspend fun resolveTreeSources(
        root: FastDocumentFile,
        onCopyProgress: (copiedTotal: Long) -> Unit = {},
        onFileProgress: (resolved: Int, total: Int) -> Unit = { _, _ -> },
    ): TreeSources? {
        val rootName = sanitizeFileName(root.name.ifBlank { "folder" })
        val files = mutableListOf<TreeFile>()
        collectTreeFiles(root, rootName, 1, files)

        val claimed = BooleanArray(files.size)
        val resolvedByIndex = arrayOfNulls<Map<String, Any?>>(files.size)
        val opened = AtomicInteger(0)
        // Largest-first, both to hand the descriptor budget to the files that
        // hurt most and to keep the returned ordering identical to the serial
        // loop this replaced.
        val order = files.indices.sortedByDescending { files[it].doc.size }
        // Opening a descriptor is a binder round trip, ~14 ms each, so a
        // 1911-file folder sat here for 27-37 s when this ran one file at a
        // time — the loop the user actually waits through. MediaProvider serves
        // concurrent transactions on its own threads, so run them through it
        // the same way the receiver's destination create loop does. openForSend
        // already guards its shared state and tolerates the small budget
        // overshoot a handful of in-flight opens can cause.
        val slots = Semaphore(DESTINATION_CONCURRENCY)
        coroutineScope {
            for (index in order) {
                launch(Dispatchers.IO) {
                    slots.withPermit {
                        // Cancel lands within the in-flight handful rather than
                        // interrupting a binder call already in flight, which is
                        // close enough to instant; the descriptors opened before
                        // it are released with the rest when the draft clears.
                        if (pickCancelled.get()) return@withPermit
                        val file = files[index]
                        val fdPath = SendDescriptors.openForSend(this@MainActivity, file.doc.uri) ?: return@withPermit
                        claimed[index] = true
                        resolvedByIndex[index] = mapOf(
                            "path" to fdPath,
                            "name" to file.transferPath,
                            "size" to
                                (file.doc.size.takeIf { it > 0L }
                                    ?: SendDescriptors.descriptorLength(fdPath)),
                            "copied" to false,
                        )
                        val finished = opened.incrementAndGet()
                        if (finished % PROGRESS_EMIT_FILES == 0) {
                            onFileProgress(finished, files.size)
                        }
                    }
                }
            }
        }
        if (pickCancelled.get()) return null
        onFileProgress(opened.get(), files.size)
        // Rebuilt in the largest-first order the serial loop produced, so the
        // collection the receiver sees is unchanged by the parallelism.
        val sources = mutableListOf<Map<String, Any?>>()
        for (index in order) {
            resolvedByIndex[index]?.let { sources.add(it) }
        }
        val leftovers = files.filterIndexed { index, _ -> !claimed[index] }
        val rejected = mutableListOf<Map<String, Any?>>()

        var copiedBytes = 0L
        var mirrored = 0
        if (leftovers.isNotEmpty()) {
            // The mirror is rooted at the folder name so the core's walk
            // derives exactly the transfer paths the descriptors carry.
            val mirrorRoot = File(newPickedDir(), rootName)
            for (file in leftovers) {
                if (pickCancelled.get()) {
                    // Half-written copies are this loop's own mess to clear.
                    mirrorRoot.deleteRecursively()
                    return null
                }
                // Drop the folder name — it is already `mirrorRoot`.
                val relative = file.transferPath.substringAfter('/', "")
                if (relative.isEmpty()) continue
                val needed = file.doc.size
                val spare = copyBudgetBytes()
                if (needed > spare) {
                    Log.w(
                        PICK_TAG,
                        "no room to copy ${file.transferPath}: needs $needed B, $spare B spare",
                    )
                    rejected.add(rejection(file.transferPath, REJECT_NO_SPACE, needed))
                    continue
                }
                val dest = File(mirrorRoot, relative)
                dest.parentFile?.mkdirs()
                val before = copiedBytes
                copiedBytes += try {
                    val written = streamUriToFile(file.doc.uri, dest) { copied ->
                        onCopyProgress(before + copied)
                    }
                    mirrored += 1
                    written
                } catch (e: Exception) {
                    Log.w(PICK_TAG, "could not copy ${file.transferPath}: ${e.message}")
                    dest.delete()
                    val reason =
                        if (copyBudgetBytes() <= 0L) REJECT_NO_SPACE else REJECT_UNREADABLE
                    rejected.add(rejection(file.transferPath, reason, needed))
                    0L
                }
            }
            // Only when something actually landed there: an empty mirror is
            // not a folder the receiver should be offered.
            if (mirrored > 0) {
                sources.add(
                    mapOf(
                        "path" to mirrorRoot.absolutePath,
                        "name" to rootName,
                        "size" to copiedBytes,
                        "copied" to true,
                    ),
                )
            }
        }

        Log.i(
            PICK_TAG,
            "folder $rootName: ${files.size} file(s), " +
                "${files.size - leftovers.size} without a copy",
        )
        return TreeSources(
            name = rootName,
            sources = sources,
            // Summed from the resolved sources, not from the tree listing:
            // providers do not always fill in COLUMN_SIZE, and a descriptor
            // source has already had its size measured through the fd.
            totalBytes = sources.sumOf { it["size"] as Long },
            copiedBytes = copiedBytes,
            rejected = rejected,
        )
    }

    private data class TreeFile(val transferPath: String, val doc: FastDocumentFile)

    private data class TreeSources(
        val name: String,
        val sources: List<Map<String, Any?>>,
        val totalBytes: Long,
        val copiedBytes: Long,
        val rejected: List<Map<String, Any?>>,
    )

    private fun collectTreeFiles(
        dir: FastDocumentFile,
        prefix: String,
        depth: Int,
        out: MutableList<TreeFile>,
    ) {
        if (depth > MAX_TREE_DEPTH) {
            Log.w(PICK_TAG, "folder tree deeper than $MAX_TREE_DEPTH, stopping at $prefix")
            return
        }
        for (child in dir.listFiles()) {
            if (child.name.isBlank()) continue
            // `.pending-<epoch>-<name>` is the on-disk name MediaStore gives a
            // row while IS_PENDING is set — never a file the user put there.
            //
            // They show up because clearing IS_PENDING returns *before*
            // MediaProvider renames the file: after a 1911-file receive, 770 of
            // them still carried pending names 21 s after our publish loop had
            // finished and reported success on every one. Picking that folder
            // in the meantime walked names whose rows were no longer pending,
            // so every open failed — "can't read 770 files" on a folder Wisp
            // had itself just received.
            if (child.name.startsWith(PENDING_MEDIA_PREFIX)) {
                continue
            }
            val childPath = "$prefix/${sanitizeFileName(child.name)}"
            if (child.isDirectory) {
                collectTreeFiles(child, childPath, depth + 1, out)
            } else if (child.isFile) {
                out.add(TreeFile(childPath, child))
            }
        }
    }

    // Streams one content URI into [dest] and returns the bytes written,
    // stopping before the copy would fill the disk.  Throws on any failure —
    // including that one — so the caller can delete the partial file.
    private fun streamUriToFile(uri: Uri, dest: File, onBytes: (Long) -> Unit): Long {
        val input = contentResolver.openInputStream(uri)
            ?: throw IOException("provider returned no stream")
        var written = 0L
        input.use {
            FileOutputStream(dest).use { output ->
                val buffer = ByteArray(65_536)
                var nextCheck = 0L
                while (true) {
                    // Re-measured as we go: the pre-flight check only knows
                    // the sizes providers chose to report, and other apps are
                    // spending the same disk in the meantime.
                    if (written >= nextCheck) {
                        if (copyBudgetBytes() <= 0L) {
                            throw IOException("not enough free space")
                        }
                        nextCheck = written + SPACE_RECHECK_BYTES
                    }
                    val read = it.read(buffer)
                    if (read < 0) break
                    output.write(buffer, 0, read)
                    written += read
                    onBytes(written)
                }
            }
        }
        return written
    }

    // A fresh, never-reused directory under the shared `wisp_picked` cache
    // root (which Dart clears wholesale via clearPickedCache).
    private fun newPickedDir(): File = File(
        File(cacheDir, "wisp_picked"),
        "${System.currentTimeMillis()}-${pickedCopySeq.getAndIncrement()}",
    )

    // Streams a content URI to the app cache directory to avoid encoding
    // large files as bytes through the Flutter platform channel.  [onBytes]
    // is invoked with the running byte count for this file after every chunk
    // so the caller can report copy progress.
    private fun copyUriToCache(uri: Uri, onBytes: (Long) -> Unit = {}): String? {
        val dir = newPickedDir()
        dir.mkdirs()
        val cacheFile = File(dir, sanitizeFileName(resolveFileName(uri)))
        return try {
            streamUriToFile(uri, cacheFile, onBytes)
            cacheFile.absolutePath
        } catch (e: Exception) {
            // Leave nothing behind.  A half-written copy is useless to the
            // send, and the copy that ran out of room is precisely the one
            // whose leftovers keep the device full.
            Log.w(PICK_TAG, "could not copy $uri: ${e.message}")
            cacheFile.delete()
            dir.delete()
            null
        }
    }

    // Posts a copy-progress event to Flutter on the main thread.  A
    // [totalBytes] of 0 means "unknown" (folder picks), so the Dart side
    // renders an indeterminate bar.
    private fun emitPickProgress(bytesCopied: Long, totalBytes: Long, index: Int, count: Int) {
        bridge.emitPickProgress(bytesCopied, totalBytes, index, count)
    }

    // Total size of a content URI via OpenableColumns.SIZE, or null when the
    // provider doesn't report it (progress then treats the file as 0 B).
    private fun resolveSize(uri: Uri): Long? {
        return try {
            contentResolver.query(
                uri,
                arrayOf(OpenableColumns.SIZE),
                null, null, null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (idx >= 0 && !cursor.isNull(idx)) cursor.getLong(idx) else null
                } else null
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun resolveFileName(uri: Uri): String? {
        // content:// URIs from DocumentsUI / DocumentProviders expose the
        // friendly name via OpenableColumns.DISPLAY_NAME.
        val displayName = try {
            contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null, null, null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) cursor.getString(idx) else null
                } else null
            }
        } catch (_: Exception) {
            null
        }
        if (!displayName.isNullOrBlank()) return displayName
        // file:// URIs (older Files apps, some legacy share targets) carry
        // the name as the last path segment.
        return uri.lastPathSegment?.substringAfterLast('/')?.takeIf { it.isNotBlank() }
    }

    // Opens the system Files app at the receive destination.  When [path] is
    // a SAF tree URI (`content://…/tree/…`) we resolve it to a document URI
    // and ACTION_VIEW that — Files apps recognize the directory MIME type
    // and navigate into it.  Otherwise (legacy or default Downloads/Wisp
    // path) we fall back to DownloadManager.ACTION_VIEW_DOWNLOADS so the
    // user still ends up looking at where their files landed.
    private fun openSavedFolder(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path").orEmpty()
        try {
            val opened: Boolean = if (path.startsWith("content://")) {
                // The user picked a SAF folder — open *that* folder. We hold a
                // persisted permission for it, so we can pass the URI grant.
                val treeUri = Uri.parse(path)
                val docId = android.provider.DocumentsContract.getTreeDocumentId(treeUri)
                val docUri = android.provider.DocumentsContract
                    .buildDocumentUriUsingTree(treeUri, docId)
                openFolderInDocumentsUi(docUri, treeUri, grant = true)
            } else {
                // No SAF folder chosen: the stored path is the app-private dir,
                // but files actually land in the PUBLIC Download/Wisp via
                // MediaStore. Open that exact folder (not the generic Downloads
                // root) by addressing it through the external-storage documents
                // provider.
                val publicDir = android.provider.DocumentsContract.buildDocumentUri(
                    "com.android.externalstorage.documents",
                    "primary:Download/Wisp",
                )
                // We don't hold a permission for this public document URI, so
                // we must NOT add the URI grant flags — doing so makes
                // startActivity throw SecurityException. DocumentsUI opens it
                // with its own storage access.
                openFolderInDocumentsUi(publicDir, null, grant = false)
            }
            if (!opened) {
                // No handler navigated to the folder — the generic Downloads
                // view is the least-wrong last resort.
                startActivity(Intent(android.app.DownloadManager.ACTION_VIEW_DOWNLOADS))
            }
            result.success(null)
        } catch (e: Exception) {
            Log.e(OPEN_TAG, "openSavedFolder failed", e)
            result.error("OPEN_FAILED", e.message, null)
        }
    }

    // Opens a folder ([docUri], optional [treeUri] for SAF) in the device's file
    // browser. Different Files apps register for different shapes of this intent,
    // so we try several. Order matters: pin DocumentsUI (the system file
    // browser) FIRST — the generic, un-pinned ACTION_VIEW dir resolves to the
    // *Downloads viewer* on some devices, which ignores our URI and just shows
    // Downloads. Returns true if an activity was launched.
    private fun openFolderInDocumentsUi(docUri: Uri, treeUri: Uri?, grant: Boolean): Boolean {
        val dirMime = android.provider.DocumentsContract.Document.MIME_TYPE_DIR
        // `docsUi` is whichever app handled the folder picker — i.e. the device's
        // real DocumentsUI, even on OEMs that rename it off the AOSP/Google
        // package names.
        val docsUi = resolveDocumentsUiPackage()
        return (docsUi != null && tryViewFolder(docUri, dirMime, docsUi, grant)) ||
            (treeUri != null && docsUi != null && tryViewFolder(treeUri, dirMime, docsUi, grant)) ||
            tryViewFolder(docUri, dirMime, "com.google.android.documentsui", grant) ||
            tryViewFolder(docUri, dirMime, "com.android.documentsui", grant) ||
            tryViewFolder(docUri, dirMime, null, grant) ||
            (treeUri != null && tryViewFolder(treeUri, dirMime, null, grant)) ||
            tryViewFolder(docUri, "resource/folder", null, grant) ||
            tryViewFolder(docUri, null, null, grant)
    }

    // The package of the device's DocumentsUI — i.e. whatever app handles the
    // folder picker (ACTION_OPEN_DOCUMENT_TREE). That same app's file browser is
    // the right target for re-opening a SAF folder, including on OEMs that don't
    // use the AOSP/Google `documentsui` package names. Null if none resolves.
    private fun resolveDocumentsUiPackage(): String? {
        return Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
            .resolveActivity(packageManager)
            ?.packageName
    }

    // Tries to open a SAF *folder* via ACTION_VIEW. [pkg] optionally pins a
    // specific Files/Documents app. Returns true only if an activity was
    // actually launched (false on ActivityNotFoundException so the caller falls
    // through to the next strategy). We do NOT gate on resolveActivity() — on
    // Android 11+ it can return null for a perfectly launchable intent due to
    // package-visibility rules; its result is logged for diagnostics only.
    private fun tryViewFolder(uri: Uri, mime: String?, pkg: String?, grant: Boolean): Boolean {
        val intent = Intent(Intent.ACTION_VIEW).apply {
            if (mime != null) setDataAndType(uri, mime) else data = uri
            if (pkg != null) setPackage(pkg)
            // Only grant when we actually hold a permission for [uri] (SAF). For
            // public document URIs we don't own, granting throws SecurityException.
            if (grant) {
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
            }
        }
        return try {
            startActivity(intent)
            true
        } catch (e: Exception) {
            // ActivityNotFoundException (no handler) or SecurityException
            // (target activity not exported for a pinned package) — either way,
            // fall through to the next strategy rather than aborting the chain.
            false
        }
    }

    // Fires an ACTION_VIEW for a single file [uri] (with optional [mime]),
    // granting read access. Returns true if an activity was launched, false if
    // no app handles it — so callers can fall through to an alternative intent.
    private fun tryViewIntent(uri: Uri, mime: String?): Boolean {
        return try {
            val intent = Intent(Intent.ACTION_VIEW).apply {
                if (mime != null) setDataAndType(uri, mime) else data = uri
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
            }
            startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            false
        }
    }

    // Opens a single received file at [uri] (a content:// document/MediaStore
    // URI) with the device's default app. Returns true if launched, false if
    // no installed app can handle the file's MIME type.
    private fun openFileUri(call: MethodCall, result: MethodChannel.Result) {
        val uriStr = call.argument<String>("uri")
            ?: return result.error("INVALID", "uri required", null)
        val mime = call.argument<String>("mime") ?: "*/*"
        try {
            val uri = Uri.parse(uriStr)
            // Try the precise MIME first, then a wildcard so a chooser can still
            // appear for types the guesser got wrong / didn't know.
            val opened = tryViewIntent(uri, mime) ||
                (mime != "*/*" && tryViewIntent(uri, "*/*"))
            result.success(opened)
        } catch (e: Exception) {
            result.error("OPEN_FAILED", e.message, null)
        }
    }

}
