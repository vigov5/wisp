package dev.vigov5.wisp

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

/// Every platform channel Dart talks to, for the life of the engine.
///
/// Calls that need a screen are forwarded to [host]; everything a receive needs
/// is answered here, so it works with no activity.
internal class PlatformBridge(
    private val context: Context,
    messenger: BinaryMessenger,
) {
    companion object {
        private const val TAG = "WispBridge"
        private const val MULTICAST_TAG = "WispMdns"
        private const val FILE_CHANNEL = "dev.vigov5.wisp/file_picker"
        private const val KEEPALIVE_CHANNEL = "dev.vigov5.wisp/transfer_keepalive"
        private const val SHARE_CHANNEL = "dev.vigov5.wisp/share_intent"
        private const val USB_TETHER_CHANNEL = "dev.vigov5.wisp/usb_tether"
        private const val MULTICAST_CHANNEL = "dev.vigov5.wisp/multicast_lock"
        private const val NOTIFICATION_CHANNEL = "dev.vigov5.wisp/transfer_notifications"

        // Its own channel rather than a second handler on [FILE_CHANNEL]:
        // `setMethodCallHandler` replaces whatever was there, so wiring receive
        // progress onto the picker's channel would silently kill the picker's
        // own progress events.
        private const val RECEIVE_PROGRESS_CHANNEL = "dev.vigov5.wisp/receive_progress"
    }

    var host: MainActivity? = null
        set(value) {
            field = value
            usb.activity = value
            if (keepScreenOn) value?.applyKeepScreenOn(true)
        }

    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val usb = UsbAoaChannel(context)

    private val mainHandler = Handler(Looper.getMainLooper())
    private val fileChannel = MethodChannel(messenger, FILE_CHANNEL)
    private val keepaliveChannel = MethodChannel(messenger, KEEPALIVE_CHANNEL)
    private val shareChannel = MethodChannel(messenger, SHARE_CHANNEL)
    private val notificationChannel = MethodChannel(messenger, NOTIFICATION_CHANNEL)

    // Outbound only: Dart listens, nothing calls in.
    private val receiveProgressChannel = MethodChannel(messenger, RECEIVE_PROGRESS_CHANNEL)

    private val storage = ReceiveStorage(context, scope, ::emitReceivePrepareProgress)

    private var keepScreenOn = false

    // Files of the ACTION_SEND / ACTION_SEND_MULTIPLE that launched the app.
    // The copy itself runs on Dispatchers.IO, and Flutter awaits this when
    // calling getInitialSharedFiles, so a multi-hundred-megabyte share never
    // blocks the main thread (or the launch screen).
    var initialSharedFiles: Deferred<Map<String, Any?>>? = null

    // Cold-start stash for an ACTION_SEND text/plain share (EXTRA_TEXT, no
    // EXTRA_STREAM).  Handed to Flutter once via getInitialSharedText.
    var initialSharedText: String? = null

    /// Dart asks for the launch share once per engine. From then on shares have
    /// to be pushed to it.
    var sharesPulled = false
        private set

    // Wi-Fi multicast lock, held while LAN discovery is wanted.
    //
    // Android's Wi-Fi driver filters inbound multicast when no app holds this
    // lock, to save power. Sending is unaffected, which is what made the bug
    // confusing: this device's mDNS announcements reached the desktop fine
    // while it never saw the desktop's queries or announcements, so LAN
    // discovery worked in neither direction. CHANGE_WIFI_MULTICAST_STATE was
    // already declared in the manifest for this; nothing had ever taken the
    // lock.
    //
    // Not reference counted: `setMulticastLockHeld` is idempotent so repeated
    // lifecycle callbacks cannot leak or over-release it.
    private var multicastLock: WifiManager.MulticastLock? = null

    init {
        fileChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                // All of these are binder round trips or whole-file copies per
                // file, so [ReceiveStorage] runs them off the platform thread:
                // a 1911-file folder spent tens of seconds here and ANR'd.
                "createReceiveDestinations" -> storage.createReceiveDestinations(call, result)
                "finishReceiveDestinations" -> storage.finishReceiveDestinations(call, result)
                "saveToDownloads" -> storage.saveToDownloads(call, result)
                "saveToSafUri" -> storage.saveToSafUri(call, result)
                "releaseSendSources" -> {
                    SendDescriptors.release()
                    result.success(null)
                }
                else -> withHost(result) { it.handleFileCall(call, result) }
            }
        }
        keepaliveChannel.setMethodCallHandler(::handleKeepaliveCall)
        shareChannel.setMethodCallHandler(::handleShareCall)
        notificationChannel.setMethodCallHandler(::handleNotificationCall)
        MethodChannel(messenger, USB_TETHER_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "openTetherSettings" -> withHost(result) { it.openTetherSettings(result) }
                "isCableConnected" -> result.success(isUsbCableConnected())
                else -> result.notImplemented()
            }
        }
        MethodChannel(messenger, MULTICAST_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "setHeld" -> {
                    val held = call.argument<Boolean>("held") ?: false
                    result.success(setMulticastLockHeld(held))
                }
                else -> result.notImplemented()
            }
        }
        usb.configure(messenger)
    }

    fun dispose() {
        usb.dispose()
        setMulticastLockHeld(false)
        TransferNotifications.cancelOffer(context)
        // The draft dies with the engine, so nothing will send through these
        // descriptors again; leaving them open would just hold the underlying
        // files (and the fd slots) for the life of the process.
        SendDescriptors.release()
        // A transfer cannot outlive the engine either, so any destination still
        // pending here belongs to one that will never finish.
        storage.releaseReceiveDestinations(ReceiveStorage.ReceiveOutcome.KEEP_FOR_RESUME)
        scope.cancel()
    }

    fun deliverSharedText(text: String) {
        if (sharesPulled) {
            shareChannel.invokeMethod("onSharedText", text)
        } else {
            initialSharedText = text
        }
    }

    fun deliverSharedFiles(files: Map<String, Any?>) {
        if (sharesPulled) {
            shareChannel.invokeMethod("onSharedFiles", files)
        } else {
            initialSharedFiles = CompletableDeferred(files)
        }
    }

    fun deliverOfferAction(id: Int, accept: Boolean) {
        notificationChannel.invokeMethod("onOfferAction", mapOf("id" to id, "accept" to accept))
    }

    fun notifyListeningDisabled() {
        keepaliveChannel.invokeMethod("onListeningDisabled", null)
    }

    // Posts a copy-progress event to Flutter on the main thread.  A
    // [totalBytes] of 0 means "unknown" (folder picks), so the Dart side
    // renders an indeterminate bar.
    fun emitPickProgress(bytesCopied: Long, totalBytes: Long, index: Int, count: Int) {
        mainHandler.post {
            fileChannel.invokeMethod(
                "onPickProgress",
                mapOf(
                    "bytesCopied" to bytesCopied,
                    "totalBytes" to totalBytes,
                    "index" to index,
                    "count" to count,
                ),
            )
        }
    }

    // Posts destination-creation progress to Flutter on the main thread.
    //
    // Files, not bytes: nothing is being copied here, each one is a MediaStore
    // insert plus an open, and the cost is per file whatever its size.
    private fun emitReceivePrepareProgress(created: Int, total: Int) {
        mainHandler.post {
            receiveProgressChannel.invokeMethod(
                "onPrepareProgress",
                mapOf("created" to created, "total" to total),
            )
        }
    }

    private fun withHost(result: MethodChannel.Result, block: (MainActivity) -> Unit) {
        val activity = host
        if (activity == null) {
            result.error("NO_ACTIVITY", "Wisp has no screen open", null)
        } else {
            block(activity)
        }
    }

    private fun handleKeepaliveCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start", "update" -> {
                val title = call.argument<String>("title").orEmpty()
                val body = call.argument<String>("body").orEmpty()
                if (call.method == "start") {
                    host?.ensureNotificationPermission()
                    // Only "start" carries the flag. "update" fires ~1/s for the
                    // whole transfer and must not touch the window.
                    applyKeepScreenOn(call.argument<Boolean>("keepScreenOn") == true)
                }
                TransferKeepaliveService.showTransfer(context, title, body)
                result.success(null)
            }
            "stop" -> {
                applyKeepScreenOn(false)
                TransferKeepaliveService.endTransfer()
                result.success(null)
            }
            "setListening" -> {
                val enabled = call.argument<Boolean>("enabled") == true
                result.success(TransferKeepaliveService.setListening(context, enabled))
            }
            "requestIgnoreBatteryOptimizations" -> withHost(result) {
                requestIgnoreBatteryOptimizations(it)
                result.success(null)
            }
            "isIgnoringBatteryOptimizations" -> {
                val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
                result.success(pm.isIgnoringBatteryOptimizations(context.packageName))
            }
            else -> result.notImplemented()
        }
    }

    private fun applyKeepScreenOn(enabled: Boolean) {
        keepScreenOn = enabled
        host?.applyKeepScreenOn(enabled)
    }

    private fun requestIgnoreBatteryOptimizations(activity: MainActivity) {
        try {
            activity.startActivity(
                Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                    .setData(Uri.parse("package:${context.packageName}")),
            )
        } catch (_: ActivityNotFoundException) {
            try {
                activity.startActivity(
                    Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
                )
            } catch (_: ActivityNotFoundException) {
                // System lacks the settings panel; nothing to surface.
            }
        }
    }

    private fun handleShareCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getInitialSharedFiles" -> {
                sharesPulled = true
                val job = initialSharedFiles
                initialSharedFiles = null
                if (job == null) {
                    result.success(null)
                    return
                }
                scope.launch {
                    try {
                        result.success(job.await())
                    } catch (_: Exception) {
                        // Activity destroyed mid-resolve (job cancelled) or it
                        // threw — surface as empty rather than failing the
                        // channel call.
                        result.success(null)
                    }
                }
            }
            "getInitialSharedText" -> {
                val text = initialSharedText
                initialSharedText = null
                result.success(text)
            }
            else -> result.notImplemented()
        }
    }

    private fun handleNotificationCall(call: MethodCall, result: MethodChannel.Result) {
        val title = call.argument<String>("title").orEmpty()
        val body = call.argument<String>("body").orEmpty()
        when (call.method) {
            "showOffer" -> TransferNotifications.showOffer(
                context,
                id = call.argument<Int>("id") ?: 0,
                title = title,
                body = body,
                withActions = call.argument<Boolean>("withActions") == true,
            )
            "cancelOffer" -> TransferNotifications.cancelOffer(context)
            "showResult" -> TransferNotifications.showResult(context, title, body)
            else -> {
                result.notImplemented()
                return
            }
        }
        result.success(null)
    }

    // Raw "is a USB cable physically attached" check, independent of whether
    // tethering is on yet. The platform keeps ACTION_USB_STATE as a sticky
    // broadcast, so a null-receiver register returns the last value without
    // actually subscribing; its `connected` extra is true whenever a cable is
    // plugged. Lets the tether checklist tick "Connect the cable" before the
    // user flips tethering on (which is the only thing that creates the
    // 192.168.42.x interface detect_usb_link keys off).
    private fun isUsbCableConnected(): Boolean {
        return try {
            val sticky = context.registerReceiver(
                null,
                IntentFilter("android.hardware.usb.action.USB_STATE"),
            )
            sticky?.getBooleanExtra("connected", false) ?: false
        } catch (_: Exception) {
            false
        }
    }

    /// Acquires or releases the Wi-Fi multicast lock. Idempotent: acquiring an
    /// already-held lock, or releasing one that is not held, does nothing.
    /// Returns whether the lock is held afterwards.
    private fun setMulticastLockHeld(held: Boolean): Boolean {
        if (held) {
            if (multicastLock == null) {
                // Null on devices without Wi-Fi (android.hardware.wifi is optional).
                val wm = context.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                    ?: return false
                multicastLock = wm.createMulticastLock(MULTICAST_TAG).apply {
                    setReferenceCounted(false)
                }
            }
            val lock = multicastLock ?: return false
            if (!lock.isHeld) {
                try {
                    lock.acquire()
                } catch (e: SecurityException) {
                    // CHANGE_WIFI_MULTICAST_STATE missing or denied by policy.
                    // LAN discovery degrades to short codes; nothing else breaks.
                    Log.w(TAG, "multicast lock acquire failed: ${e.message}")
                    return false
                }
            }
            return lock.isHeld
        }
        multicastLock?.let { if (it.isHeld) it.release() }
        return false
    }
}
