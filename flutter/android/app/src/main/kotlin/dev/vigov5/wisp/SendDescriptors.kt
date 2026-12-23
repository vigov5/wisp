package dev.vigov5.wisp

import android.content.Context
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.system.Os
import android.system.OsConstants
import android.util.Log
import java.io.IOException

private const val PICK_TAG = "WispPick"

// Floor and ceiling for [openFdBudget], the number of descriptors either
// direction of a transfer may hold open at once.
//
// The floor is what this used to be, fixed: 256.  That was chosen against an
// assumed ~1024-descriptor table, and on a 1911-file folder it left 1655 files
// copying into the cache — the exact cost the descriptor path exists to remove.
// The budget is now read from the process's real limit, with 256 kept as the
// value we never go below and 4096 as the point past which more descriptors buy
// nothing.
private const val MIN_OPEN_FD_BUDGET = 256
private const val MAX_OPEN_FD_BUDGET = 4096

// How many descriptors one direction of a transfer may hold open.
//
// A quarter of the process's table, not half: send descriptors, receive
// destinations, the Flutter engine, every socket and the blob store all
// draw on the same limit, and exhausting it does not fail *here* — it
// fails the next unrelated open anywhere in the app.  A quarter of the
// common 1024-entry table is exactly the 256 this replaced, so no device
// gets a smaller budget than before; a device with a larger table gets
// proportionally more files sent without a copy.
//
// Logged once because it decides whether a large folder copies at all,
// and the limit is not the same on every ROM.
internal val openFdBudget: Int by lazy {
    val limit = try {
        Os.sysconf(OsConstants._SC_OPEN_MAX)
    } catch (e: Exception) {
        Log.w(PICK_TAG, "cannot read the descriptor limit: ${e.message}")
        0L
    }
    val budget = (if (limit > 0L) limit / 4 else 0L)
        .coerceIn(MIN_OPEN_FD_BUDGET.toLong(), MAX_OPEN_FD_BUDGET.toLong())
        .toInt()
    Log.i(PICK_TAG, "descriptor limit $limit, budget $budget per direction")
    budget
}

// Descriptors held open for sources the core reads straight from their
// `content://` URI instead of a cache copy.  The core sees each one as
// `/proc/self/fd/<n>` and the blob store references that path rather than
// duplicating the bytes — but it reopens the path lazily every time it serves,
// so the descriptor has to outlive the whole transfer, not just the import.
// Released together with the cache copies when the draft is cleared.
//
// Process-scoped, like the engine: a send can outlive the activity that picked
// its files.
internal object SendDescriptors {
    // Guarded by [sendFdLock]: resolves run on Dispatchers.IO (a share intent
    // can land while a pick is still resolving) while the release comes in on
    // the main thread.
    private val sendFdLock = Any()
    private val openSendFds = mutableListOf<ParcelFileDescriptor>()

    // Opens [uri] for a copy-free send and returns the `/proc/self/fd/<n>`
    // path the core should use, or null when this source has to be copied.
    //
    // The descriptor must point at a plain regular file: cloud providers
    // (Drive, Dropbox) answer `openFileDescriptor` with a pipe, which has no
    // length and cannot be read at an offset, so those still need a copy.
    //
    // What is deliberately *not* required is that the path reopen.  It mostly
    // does not: opening `/proc/self/fd/<n>` is a fresh path walk that lands in
    // MediaProvider's FUSE daemon, which re-checks permission against our uid,
    // and the grant we hold covers the descriptor rather than the name.  On
    // Android 17 that refused every provider tried, which used to send every
    // external-storage file down the copy path.  The core reads the descriptor
    // by duplicating it instead of reopening the path — see the core's
    // `blobs::descriptor` — so the refusal no longer matters.
    fun openForSend(context: Context, uri: Uri): String? {
        // A soft budget: two concurrent resolves can overshoot it by the
        // handful they have in flight, which is well inside the headroom.
        if (synchronized(sendFdLock) { openSendFds.size } >= openFdBudget) return null
        val pfd = try {
            context.contentResolver.openFileDescriptor(uri, "r")
        } catch (e: Exception) {
            Log.i(PICK_TAG, "cannot open $uri as a descriptor: ${e.message}")
            null
        } ?: return null
        val regular = try {
            OsConstants.S_ISREG(Os.fstat(pfd.fileDescriptor).st_mode)
        } catch (e: Exception) {
            Log.i(PICK_TAG, "cannot stat descriptor for $uri, copying instead: ${e.message}")
            false
        }
        if (!regular) {
            try {
                pfd.close()
            } catch (_: IOException) {
            }
            return null
        }
        synchronized(sendFdLock) { openSendFds.add(pfd) }
        return "/proc/self/fd/${pfd.fd}"
    }

    // Size of the file behind a `/proc/self/fd/<n>` path, measured through the
    // descriptor.  `File(path).length()` would stat the path, which is the walk
    // the platform refuses for a granted file, and would quietly report 0.
    fun descriptorLength(fdPath: String): Long {
        val fd = fdPath.substringAfterLast('/').toIntOrNull() ?: return 0L
        val pfd = synchronized(sendFdLock) { openSendFds.lastOrNull { it.fd == fd } } ?: return 0L
        return try {
            Os.fstat(pfd.fileDescriptor).st_size
        } catch (e: Exception) {
            Log.w(PICK_TAG, "cannot measure descriptor $fdPath: ${e.message}")
            0L
        }
    }

    // Releases every descriptor held for a copy-free send.  Dart calls this
    // when it clears the draft, alongside deleting the `wisp_picked` cache.
    fun release() {
        val held = synchronized(sendFdLock) {
            if (openSendFds.isEmpty()) return
            openSendFds.toList().also { openSendFds.clear() }
        }
        Log.i(PICK_TAG, "releasing ${held.size} send descriptor(s)")
        for (pfd in held) {
            try {
                pfd.close()
            } catch (_: IOException) {
            }
        }
    }
}
