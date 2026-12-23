package dev.vigov5.wisp

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.provider.MediaStore
import android.util.Log
import androidx.documentfile.provider.DocumentFile
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext

private const val RECEIVE_TAG = "WispReceive"

// How many MediaStore destinations to create, or publish, at once.
//
// Each one is a binder round trip into MediaProvider, and MediaProvider
// serves concurrent transactions on its own threads — it sat at 87% of
// a single core while this ran serially, so there was capacity on the
// device that a serial loop could not reach.
//
// Not a measured optimum. The number to beat is 66.7 ms per file
// (1911 files in 127.4 s), and both loops now log their elapsed time,
// so the next run on a device says whether 8 was the right pick.
internal const val DESTINATION_CONCURRENCY = 8

// Files resolved between two "onPickProgress" events, for the phase
// that opens a descriptor per file rather than copying bytes. 16 puts
// a 1911-file folder at ~120 events over ~27 s.
internal const val PROGRESS_EMIT_FILES = 16

// Separators for the resume map. Built from code points rather than
// escapes so what lands in the file is unambiguous.
private val RESUME_FIELD_SEPARATOR = 0.toChar()
private val RESUME_LINE_SEPARATOR = 10.toChar()

// Providers occasionally hand back a display name carrying path
// separators (or nothing at all).  Flatten it so the copy always lands
// directly inside the per-item directory created above rather than
// failing on a missing parent.
internal fun sanitizeFileName(name: String?): String {
    val flattened = name
        ?.replace('\\', '_')
        ?.replace('/', '_')
        ?.trim()
        ?.trimStart('.')
    return if (flattened.isNullOrBlank()) "picked_file" else flattened
}

/// Where received files go. Uses only the application context and an
/// engine-lifetime [scope], so a transfer accepted with no activity on screen
/// still gets its destinations created and published.
internal class ReceiveStorage(
    private val context: Context,
    private val scope: CoroutineScope,
    private val onPrepareProgress: (created: Int, total: Int) -> Unit,
) {
    private val contentResolver = context.contentResolver

    fun createReceiveDestinations(call: MethodCall, result: MethodChannel.Result) {
        val paths = call.argument<List<String>>("paths") ?: emptyList()
        val collectionHash = call.argument<String>("collectionHash")
        scope.launch {
            val created = receiveDestMutex.withLock {
                withContext(Dispatchers.IO) {
                    createReceiveDestinations(paths, collectionHash)
                }
            }
            result.success(created)
        }
    }

    fun finishReceiveDestinations(call: MethodCall, result: MethodChannel.Result) {
        val outcome = ReceiveOutcome.parse(call.argument<String>("outcome"))
        scope.launch {
            val published = receiveDestMutex.withLock {
                releaseReceiveDestinationsConcurrently(outcome)
            }
            result.success(published)
        }
    }

    // What a stopped transfer leaves behind.
    enum class ReceiveOutcome {
        // Finished: clear the pending flag and the files appear.
        PUBLISH,

        // Broke. The entries stay pending, holding the bytes that did arrive,
        // so the next attempt at the same collection carries on from there.
        KEEP_FOR_RESUME,

        // Declined, cancelled, or never written to. Delete the entries.
        DISCARD,
        ;

        companion object {
            fun parse(name: String?): ReceiveOutcome = when (name) {
                "publish" -> PUBLISH
                "keepForResume" -> KEEP_FOR_RESUME
                else -> DISCARD
            }
        }
    }

    // Transfer path -> MediaStore URI for the entries a failed attempt left
    // behind, keyed by the collection's hash.
    //
    // The hash is what makes resuming safe. A half-written file can only be
    // carried into another transfer if that transfer is *the same payload*,
    // and nothing else establishes that: two sends can easily agree on file
    // names and sizes while disagreeing on bytes, and the stream verifies only
    // what it fetches — a wrong prefix would be kept and never noticed.
    private val resumePrefs by lazy {
        context.getSharedPreferences("wisp_receive_resume", Context.MODE_PRIVATE)
    }

    // Pending MediaStore rows expire on their own after a week, so a map that
    // outlives its rows is just dead weight; this is the same week.
    private val resumeRetentionMs = 7L * 24 * 60 * 60 * 1000

    private fun resumeKey(collectionHash: String?): String? =
        collectionHash?.takeIf { it.isNotBlank() }

    // The collection the held destinations belong to, so a publish or a
    // discard can forget its map without being told the hash again.
    private var activeResumeKey: String? = null

    // Keeps the saved map in step with what just happened to the entries it
    // names: a published transfer has nothing left to resume, and a discarded
    // one has nothing left at all.
    private fun settleResumeMap(outcome: ReceiveOutcome) {
        if (outcome == ReceiveOutcome.KEEP_FOR_RESUME) return
        forgetResumeUris(activeResumeKey)
        activeResumeKey = null
    }

    // The saved map for `key`, or empty.
    //
    // One entry per line, path and URI separated by NUL: a transfer path and
    // a content URI can each contain anything but those two, so the format
    // needs no escaping and no parser.
    private fun loadResumeUris(key: String?): Map<String, Uri> {
        val raw = key?.let { resumePrefs.getString("map:$it", null) } ?: return emptyMap()
        return raw.lineSequence()
            .mapNotNull { line ->
                val sep = line.indexOf(RESUME_FIELD_SEPARATOR)
                if (sep <= 0) {
                    null
                } else {
                    line.substring(0, sep) to Uri.parse(line.substring(sep + 1))
                }
            }
            .toMap()
    }

    private fun saveResumeUris(key: String?, uris: Map<String, Uri>) {
        if (key == null) return
        val serialized = uris.entries.joinToString(RESUME_LINE_SEPARATOR.toString()) {
            "${it.key}$RESUME_FIELD_SEPARATOR${it.value}"
        }
        resumePrefs.edit()
            .putString("map:$key", serialized)
            .putLong("at:$key", System.currentTimeMillis())
            .apply()
        sweepExpiredResumeMaps()
    }

    private fun forgetResumeUris(key: String?) {
        if (key == null) return
        resumePrefs.edit().remove("map:$key").remove("at:$key").apply()
    }

    private fun sweepExpiredResumeMaps() {
        val now = System.currentTimeMillis()
        val stale = resumePrefs.all.keys
            .filter { it.startsWith("at:") }
            .filter { now - resumePrefs.getLong(it, 0L) > resumeRetentionMs }
            .map { it.removePrefix("at:") }
        if (stale.isEmpty()) return
        val edit = resumePrefs.edit()
        for (key in stale) edit.remove("map:$key").remove("at:$key")
        edit.apply()
    }

    // Reopens a destination a previous attempt left half-written, or null when
    // it is gone, was published in the meantime, or belongs to someone else.
    //
    // The pending check is the one that matters: a published row is a finished
    // file the user can see, and writing into it would truncate something they
    // already have.
    private fun reopenPendingDestination(path: String, uri: Uri): Map<String, Any?>? {
        val stillPending = try {
            contentResolver.query(
                uri, arrayOf(MediaStore.Downloads.IS_PENDING), null, null, null,
            )?.use { cursor ->
                cursor.moveToFirst() && cursor.getInt(0) == 1
            } ?: false
        } catch (e: Exception) {
            Log.w(RECEIVE_TAG, "cannot inspect $uri for resume: ${e.message}")
            false
        }
        if (!stillPending) return null
        val pfd = try {
            contentResolver.openFileDescriptor(uri, "rw")
        } catch (e: Exception) {
            Log.w(RECEIVE_TAG, "cannot reopen $uri for resume: ${e.message}")
            null
        } ?: return null
        synchronized(receiveDestLock) {
            openReceiveDestinations.add(ReceiveDestination(path, uri, pfd))
        }
        return mapOf("transferPath" to path, "fdPath" to "/proc/self/fd/${pfd.fd}")
    }

    // One incoming file's destination, created before the transfer starts and
    // held open while it runs.
    //
    // MediaStore keeps a `IS_PENDING` entry invisible to other apps, which is
    // exactly the guarantee a partially written file needs — so the receiver
    // can write straight into the user's Downloads rather than filling the app
    // cache and copying afterwards, which is what made a receive cost two
    // copies of the transfer.
    private data class ReceiveDestination(
        val transferPath: String,
        val uri: Uri,
        val pfd: ParcelFileDescriptor,
    )

    // Guards one mutation of the list below.
    private val receiveDestLock = Any()

    // Guards a whole create-or-release *operation*, which is a different
    // question: each is a loop of thousands of binder calls, and each assumes
    // the other is not running.  Held across the suspension in the channel
    // handlers, so `createReceiveDestinations`'s own internal release calls
    // (its first line, and `abortPartialDestinations`) must stay unlocked —
    // they already run inside it.
    //
    // `onDestroy` also releases without taking it, deliberately: it runs on
    // the main thread, and blocking there for a create that is 34 s into 1911
    // MediaStore inserts would re-create the ANR this whole change removed.
    // At teardown nothing will write through those descriptors anyway.
    private val receiveDestMutex = Mutex()
    private val openReceiveDestinations = mutableListOf<ReceiveDestination>()

    // Creates a pending MediaStore entry per incoming file and returns the
    // descriptor path the core should write to.
    //
    // Returns an empty list if anything goes wrong, which the Dart side reads
    // as "resolve destinations yourself" — the receiver then writes into the
    // app cache and the files are copied over once the transfer completes, as
    // they always were.  Only the default Downloads/Wisp target is handled
    // here: a user-chosen SAF folder has no equivalent of `IS_PENDING`, so a
    // partial file would be visible there, and it keeps the copy path.
    private suspend fun createReceiveDestinations(
        paths: List<String>,
        collectionHash: String?,
    ): List<Map<String, Any?>> {
        // Concurrently, like everything else on this path: a retry after a
        // failed transfer arrives here holding the previous attempt's 1911
        // destinations, and releasing those serially would put the cost right
        // back on the critical path it was just taken off.
        //
        // Released, not discarded: those entries are what this attempt is
        // about to write on from, so only the descriptors go.
        releaseReceiveDestinationsConcurrently(ReceiveOutcome.KEEP_FOR_RESUME)
        val key = resumeKey(collectionHash)
        activeResumeKey = key
        val resumable = loadResumeUris(key)
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return emptyList()
        // Every destination is a descriptor held for the whole transfer, and
        // this loop had no ceiling at all — a 1911-file folder asked for 1911
        // of them at once, against a table the rest of the app shares.  Past
        // the budget the whole transfer takes the cache route instead: two
        // writes per byte, but nothing else in the app loses a descriptor.
        if (paths.size > openFdBudget) {
            Log.i(
                RECEIVE_TAG,
                "${paths.size} file(s) exceeds the $openFdBudget descriptor " +
                    "budget; receiving into the cache and copying afterwards",
            )
            return emptyList()
        }
        // Concurrent because this sits on the critical path of the *sender's*
        // decision timeout, and serially it did not fit inside it.  Measured
        // on a 1911-file folder: 127.4 s of inserts against the sender's 120 s
        // budget for a decision, which it abandoned 7 s before the receiver
        // was ready — the user saw "unable to send" and had tapped Accept
        // within 4 seconds of the offer appearing.  All of that was ours.
        val started = SystemClock.elapsedRealtime()
        val created = arrayOfNulls<Map<String, Any?>>(paths.size)
        val slots = Semaphore(DESTINATION_CONCURRENCY)
        val giveUp = AtomicBoolean(false)
        // Reported because this is the one stretch of a transfer where both
        // screens lie: the receiver has answered nothing yet, so the sender
        // still says it is waiting, while the receiver has already flipped to
        // its progress card with no bytes to show.  Seven to fifteen seconds of
        // it for 1911 files, and the user taps Accept again thinking the first
        // tap missed.
        val done = AtomicInteger(0)
        onPrepareProgress(0, paths.size)
        try {
            coroutineScope {
                paths.forEachIndexed { index, path ->
                    launch(Dispatchers.IO) {
                        slots.withPermit {
                            // One failure loses the whole batch — the caller's
                            // contract is all-or-nothing — so there is no
                            // point opening another 1900 descriptors for a
                            // batch already lost.
                            if (giveUp.get()) return@withPermit
                            val entry = createOneDestination(path, resumable[path])
                            if (entry == null) giveUp.set(true) else created[index] = entry
                            val finished = done.incrementAndGet()
                            if (finished % PROGRESS_EMIT_FILES == 0) {
                                onPrepareProgress(finished, paths.size)
                            }
                        }
                    }
                }
            }
        } catch (e: Exception) {
            Log.w(RECEIVE_TAG, "could not pre-create destinations: ${e.message}")
            return abortPartialDestinations()
        }
        if (giveUp.get() || created.any { it == null }) return abortPartialDestinations()
        // Elapsed, because the number that matters is whether this now fits
        // inside the sender's budget, and it depends on how many files already
        // sit in Download/Wisp: a colliding display name makes MediaProvider
        // uniquify it, which took the per-file cost from 18 ms to 66.7 ms.
        Log.i(
            RECEIVE_TAG,
            "created ${paths.size} pending destination(s) in " +
                "${SystemClock.elapsedRealtime() - started} ms",
        )
        // The last partial batch never reaches the modulo above, so the UI
        // would otherwise sit at 1904 of 1911 until the transfer started.
        onPrepareProgress(paths.size, paths.size)
        // Written down now rather than at the end: if this transfer dies in a
        // way that never reaches `finishReceiveDestinations` — the process
        // killed, the phone rebooted — the entries are still findable, and
        // that is exactly the case a resume is for.
        saveResumeUris(key, synchronized(receiveDestLock) {
            openReceiveDestinations.associate { it.transferPath to it.uri }
        })
        return created.map { it!! }
    }

    // One pending entry, or null when it could not be created.
    //
    // The descriptor lands in [openReceiveDestinations] before this returns,
    // so an abort or a publish covers it even when the batch around it fails.
    private fun createOneDestination(path: String, resumeFrom: Uri?): Map<String, Any?>? {
        // A pending entry from a previous attempt already holds its bytes.
        if (resumeFrom != null) {
            reopenPendingDestination(path, resumeFrom)?.let { return it }
        }
        val parts = path.replace('\\', '/').split('/').filter { it.isNotBlank() }
        if (parts.isEmpty()) return null
        val fileName = sanitizeFileName(parts.last())
        val subDir = parts.dropLast(1).joinToString("/")
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, fileName)
            put(MediaStore.Downloads.MIME_TYPE, "application/octet-stream")
            put(
                MediaStore.Downloads.RELATIVE_PATH,
                "Download/Wisp${if (subDir.isNotEmpty()) "/$subDir" else ""}",
            )
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = contentResolver.insert(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI, values,
        ) ?: return null
        // "rw" rather than "w": the core seeks when it resumes, and it reads
        // the current length to know where to resume from.
        val pfd = contentResolver.openFileDescriptor(uri, "rw")
        if (pfd == null) {
            contentResolver.delete(uri, null, null)
            return null
        }
        synchronized(receiveDestLock) {
            openReceiveDestinations.add(ReceiveDestination(path, uri, pfd))
        }
        return mapOf("transferPath" to path, "fdPath" to "/proc/self/fd/${pfd.fd}")
    }

    private suspend fun abortPartialDestinations(): List<Map<String, Any?>> {
        // Nothing has been written into this batch, so there is nothing to
        // come back to.
        releaseReceiveDestinationsConcurrently(ReceiveOutcome.DISCARD)
        return emptyList()
    }

    // Closes every held descriptor.  On success the pending flag is cleared and
    // the files become visible; otherwise the entries are deleted, so a failed
    // transfer leaves nothing behind.  Returns transfer path -> final URI for
    // the published files.
    fun releaseReceiveDestinations(outcome: ReceiveOutcome): Map<String, String> {
        val held = takeHeldDestinations() ?: return emptyMap()
        val started = SystemClock.elapsedRealtime()
        val published = mutableMapOf<String, String>()
        for (dest in held) {
            releaseOneDestination(dest, outcome)?.let { published[dest.transferPath] = it }
        }
        logReleased(outcome, held.size, started)
        settleResumeMap(outcome)
        return published
    }

    // The same work, spread across [DESTINATION_CONCURRENCY] threads.
    //
    // Publishing is the mirror of creating and cost the same 34 s on a
    // 1911-file transfer, except it lands *after* the last byte: the files stay
    // invisible and the receive looks stuck long after it finished. Nothing is
    // waiting on a timeout here, which is why the serial version above is
    // still what `onDestroy` calls — it runs on the main thread, where it
    // cannot suspend.
    private suspend fun releaseReceiveDestinationsConcurrently(
        outcome: ReceiveOutcome,
    ): Map<String, String> {
        val held = takeHeldDestinations() ?: return emptyMap()
        val started = SystemClock.elapsedRealtime()
        val published = java.util.concurrent.ConcurrentHashMap<String, String>()
        val slots = Semaphore(DESTINATION_CONCURRENCY)
        coroutineScope {
            for (dest in held) {
                launch(Dispatchers.IO) {
                    slots.withPermit {
                        releaseOneDestination(dest, outcome)?.let {
                            published[dest.transferPath] = it
                        }
                    }
                }
            }
        }
        logReleased(outcome, held.size, started)
        settleResumeMap(outcome)
        return published
    }

    // Claims the whole held set, or null when there is nothing to release.
    private fun takeHeldDestinations(): List<ReceiveDestination>? =
        synchronized(receiveDestLock) {
            if (openReceiveDestinations.isEmpty()) {
                null
            } else {
                openReceiveDestinations.toList().also { openReceiveDestinations.clear() }
            }
        }

    // Closes the descriptor, then does what [outcome] says with the entry
    // behind it. Returns the final URI when it was published.
    private fun releaseOneDestination(
        dest: ReceiveDestination,
        outcome: ReceiveOutcome,
    ): String? {
        try {
            dest.pfd.close()
        } catch (_: IOException) {
        }
        return try {
            when (outcome) {
                ReceiveOutcome.PUBLISH -> {
                    contentResolver.update(
                        dest.uri,
                        ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) },
                        null, null,
                    )
                    dest.uri.toString()
                }
                // Left pending on purpose: invisible to other apps, and
                // holding the only copy of the bytes that did arrive.
                ReceiveOutcome.KEEP_FOR_RESUME -> null
                ReceiveOutcome.DISCARD -> {
                    contentResolver.delete(dest.uri, null, null)
                    null
                }
            }
        } catch (e: Exception) {
            Log.w(
                RECEIVE_TAG,
                "could not ${outcome.name.lowercase()} ${dest.uri}: ${e.message}",
            )
            null
        }
    }

    private fun logReleased(outcome: ReceiveOutcome, count: Int, startedAt: Long) {
        Log.i(
            RECEIVE_TAG,
            "${outcome.name.lowercase()} $count destination(s) in " +
                "${SystemClock.elapsedRealtime() - startedAt} ms",
        )
    }

    // Saves a file from [srcPath] into the public Downloads/Wisp/ folder.
    // [relativeFilePath] is the path relative to the transfer root (e.g. "photos/cat.jpg").
    // On API 29+: uses MediaStore.Downloads so no extra permission is needed.
    // On API < 29:  writes to app-specific external downloads (no permission needed).
    fun saveToDownloads(call: MethodCall, result: MethodChannel.Result) {
        val srcPath = call.argument<String>("srcPath")
            ?: return result.error("INVALID", "srcPath required", null)
        val relativeFilePath = call.argument<String>("relativeFilePath")
            ?: return result.error("INVALID", "relativeFilePath required", null)
        val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"

        // Copies the file's bytes.  The receiver calls this once per file when
        // it wrote into its cache instead of straight to the destination, so a
        // 1911-file folder is 1911 whole-file copies — never on the platform
        // thread.
        scope.launch {
            try {
                val savedPath = withContext(Dispatchers.IO) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        saveToDownloadsQ(srcPath, relativeFilePath, mimeType)
                    } else {
                        saveToDownloadsLegacy(srcPath, relativeFilePath)
                    }
                }
                result.success(savedPath)
            } catch (e: Exception) {
                result.error("SAVE_FAILED", e.message, null)
            }
        }
    }

    // MediaStore.Downloads path (Android 10+).
    private fun saveToDownloadsQ(srcPath: String, relativeFilePath: String, mimeType: String): String {
        val parts = relativeFilePath.replace('\\', '/').split('/')
        val fileName = parts.last()
        val subDir = if (parts.size > 1) parts.dropLast(1).joinToString("/") else ""
        val relativePath = "Download/Wisp${if (subDir.isNotEmpty()) "/$subDir" else ""}"

        val contentValues = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, fileName)
            put(MediaStore.Downloads.MIME_TYPE, mimeType)
            put(MediaStore.Downloads.RELATIVE_PATH, relativePath)
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = contentResolver.insert(
            MediaStore.Downloads.EXTERNAL_CONTENT_URI, contentValues,
        ) ?: throw java.io.IOException("Could not create MediaStore entry for $fileName")

        try {
            contentResolver.openOutputStream(uri)?.use { output ->
                File(srcPath).inputStream().use { input ->
                    input.copyTo(output, bufferSize = 65_536)
                }
            }
            contentResolver.update(
                uri,
                ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) },
                null, null,
            )
        } catch (e: Exception) {
            contentResolver.delete(uri, null, null)
            throw e
        }
        return uri.toString()
    }

    // Fallback for Android 9 and below: write to app-specific external downloads.
    // No storage permission required for the app's own external directory.
    private fun saveToDownloadsLegacy(srcPath: String, relativeFilePath: String): String {
        val parts = relativeFilePath.replace('\\', '/').split('/')
        val fileName = parts.last()
        val subDir = if (parts.size > 1) parts.dropLast(1).joinToString(File.separator) else ""
        val baseDir = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
            ?: context.cacheDir  // last resort fallback
        val destDir = if (subDir.isNotEmpty()) File(File(baseDir, "Wisp"), subDir) else File(baseDir, "Wisp")
        destDir.mkdirs()
        val destFile = File(destDir, fileName)
        File(srcPath).copyTo(destFile, overwrite = true)
        return destFile.absolutePath
    }

    // Saves [srcPath] into a user-chosen folder identified by a SAF tree URI.
    // Intermediate sub-directories from [relativeFilePath] are created as needed.
    // Returns the final DocumentFile URI string on success.
    fun saveToSafUri(call: MethodCall, result: MethodChannel.Result) {
        val srcPath = call.argument<String>("srcPath")
            ?: return result.error("INVALID", "srcPath required", null)
        val relativeFilePath = call.argument<String>("relativeFilePath")
            ?: return result.error("INVALID", "relativeFilePath required", null)
        val treeUriStr = call.argument<String>("treeUri")
            ?: return result.error("INVALID", "treeUri required", null)

        // Same reason as saveToDownloads: one call per received file, each a
        // whole-file copy plus several SAF queries, so it cannot run on the
        // platform thread.
        //
        // One cost deliberately left in place: DocumentFile.findFile
        // enumerates the directory, so saving N files into one folder is
        // O(N^2) queries.  Off the main thread that is slow rather than fatal,
        // and only the user-chosen-folder path pays it — the default Downloads
        // target writes straight into pending MediaStore entries and never
        // reaches here.
        scope.launch {
            try {
                val savedUri = withContext(Dispatchers.IO) {
                    val treeUri = Uri.parse(treeUriStr)
                    var dir = DocumentFile.fromTreeUri(context, treeUri)
                        ?: throw IOException("Cannot open folder URI")

                    val parts = relativeFilePath.replace('\\', '/').split('/')
                    val fileName = parts.last()
                    val dirParts = if (parts.size > 1) parts.dropLast(1) else emptyList()

                    // Navigate / create subdirectories
                    for (segment in dirParts) {
                        val existingDir = dir.findFile(segment)
                        dir = if (existingDir != null && existingDir.isDirectory) {
                            existingDir
                        } else {
                            dir.createDirectory(segment)
                                ?: throw IOException("Cannot create directory: $segment")
                        }
                    }

                    // Create or overwrite the target file
                    val mimeType = _guessMimeType(fileName)
                    val existing = dir.findFile(fileName)
                    val docFile = if (existing != null && existing.isFile) {
                        existing  // overwrite by writing to the existing URI
                    } else {
                        dir.createFile(mimeType, fileName)
                            ?: throw IOException("Cannot create file: $fileName")
                    }

                    contentResolver.openOutputStream(docFile.uri, "wt")?.use { out ->
                        File(srcPath).inputStream().use { input ->
                            input.copyTo(out, bufferSize = 65_536)
                        }
                    } ?: throw IOException("Cannot open output stream for $fileName")

                    docFile.uri.toString()
                }
                result.success(savedUri)
            } catch (e: Exception) {
                result.error("SAVE_FAILED", e.message, null)
            }
        }
    }

    private fun _guessMimeType(fileName: String): String {
        return when (fileName.substringAfterLast('.', "").lowercase()) {
            "jpg", "jpeg" -> "image/jpeg"
            "png" -> "image/png"
            "gif" -> "image/gif"
            "webp" -> "image/webp"
            "mp4" -> "video/mp4"
            "mov" -> "video/quicktime"
            "mp3" -> "audio/mpeg"
            "pdf" -> "application/pdf"
            "txt" -> "text/plain"
            "zip" -> "application/zip"
            else -> "application/octet-stream"
        }
    }
}
