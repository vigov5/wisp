package dev.vigov5.wisp

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/// Foreground service that keeps Wisp running when it is not on screen, in two
/// independent states:
///
///  * **transferring** — a transfer is active. Holds a partial wake lock and a
///    Wi-Fi low-latency lock.
///  * **listening** — the user asked to receive in the background. Holds a
///    partial wake lock, watches for network changes, and comes back after the
///    process is killed, starting Dart with no activity.
///
/// It stops when neither applies. One service rather than two because Android 12+
/// refuses to start a foreground service from the background, which is where an
/// incoming transfer finds a listening app; here that is only a state change.
class TransferKeepaliveService : Service() {

    companion object {
        private const val NOTIFICATION_ID = 4711
        private const val CHANNEL_ID = "wisp_transfer"
        private const val ACTION_STOP = "dev.vigov5.wisp.TRANSFER_STOP"
        private const val ACTION_SYNC = "dev.vigov5.wisp.SYNC"
        private const val ACTION_DISABLE_LISTENING = "dev.vigov5.wisp.DISABLE_LISTENING"
        private const val TAG = "WispKeepalive"

        // Written by Dart's shared_preferences plugin (SettingsRepository), read
        // here because a restart by the system or by a reboot has no Dart yet.
        private const val FLUTTER_PREFS = "FlutterSharedPreferences"
        private const val LISTENING_PREF = "flutter.settings.receive_in_background"

        private class TransferText(val title: String, val body: String)

        // The service once `onStartCommand` has run, until it asks to stop.
        private var instance: TransferKeepaliveService? = null

        // What the service should be doing. Kept here rather than passed in the
        // start intent, so a transfer that ends before `onStartCommand` runs is
        // simply gone by the time it does.
        private var transfer: TransferText? = null

        /// Whether background receiving is on in this process.
        var listening = false
            private set

        val transferring: Boolean
            get() = transfer != null

        fun isListeningEnabled(context: Context): Boolean =
            context.getSharedPreferences(FLUTTER_PREFS, Context.MODE_PRIVATE)
                .getBoolean(LISTENING_PREF, false)

        /// Turns background receiving on or off. Returns false when the platform
        /// refused to start the service.
        fun setListening(context: Context, enabled: Boolean): Boolean {
            if (enabled == listening) return true
            listening = enabled
            if (!enabled) {
                instance?.applyState()
                return true
            }
            // Started even when already running for a transfer: only the return
            // value of `onStartCommand` makes it sticky.
            return start(context).also { if (!it) listening = false }
        }

        fun showTransfer(context: Context, title: String, body: String) {
            transfer = TransferText(title, body)
            val running = instance
            if (running != null) running.applyState() else start(context)
        }

        /// Never `stopService()`: the framework's "must call startForeground()
        /// within ~5s" deadline is armed at `startForegroundService()`, and
        /// destroying the service before `onStartCommand` has satisfied it is
        /// still a miss: a hard process kill with
        /// ForegroundServiceDidNotStartInTimeException. It bites when a transfer
        /// starts and stops almost at once: accepting an offer whose sender had
        /// already cancelled crashed the receiver on the tap. With a start still
        /// pending there is nothing to do here; `onStartCommand` enters the
        /// foreground, finds no transfer, and stops itself.
        fun endTransfer() {
            transfer = null
            instance?.applyState()
        }

        private fun start(context: Context): Boolean = try {
            ContextCompat.startForegroundService(
                context,
                Intent(context, TransferKeepaliveService::class.java).setAction(ACTION_SYNC),
            )
            true
        } catch (e: IllegalStateException) {
            // ForegroundServiceStartNotAllowedException: asked from the
            // background without an exemption.
            Log.w(TAG, "foreground service refused: ${e.message}")
            false
        }

        private fun ensureNotificationChannel(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE)
                as NotificationManager
            if (nm.getNotificationChannel(CHANNEL_ID) != null) return
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Wisp transfer",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "Shown while files are transferring or Wisp is receiving in the background."
                setShowBadge(false)
            }
            nm.createNotificationChannel(channel)
        }

        private fun buildNotification(context: Context): Notification {
            val active = transfer
            val (label, action) = if (active == null && listening) {
                "Turn off" to ACTION_DISABLE_LISTENING
            } else {
                "Stop" to ACTION_STOP
            }
            val actionIntent = PendingIntent.getService(
                context,
                0,
                Intent(context, TransferKeepaliveService::class.java).setAction(action),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )

            val builder = NotificationCompat.Builder(context, CHANNEL_ID)
                .setContentTitle(active?.title ?: "Wisp")
                .setContentText(active?.body ?: if (listening) "Ready to receive files" else "")
                .setSmallIcon(R.drawable.ic_stat_wisp)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setContentIntent(TransferNotifications.openAppIntent(context))
                .addAction(0, label, actionIntent)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                builder.setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            }
            return builder.build()
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    // Null until startForeground() has succeeded.
    private var foregroundType: Int? = null

    override fun onCreate() {
        super.onCreate()
        ensureNotificationChannel(this)
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> transfer = null
            ACTION_DISABLE_LISTENING -> disableListening()
            // The system restarted a listening service after killing the process.
            null -> listening = isListeningEnabled(this)
        }
        // Android 12+ kills the process with ForegroundServiceDidNotStartInTime
        // if `startForegroundService()` is followed by anything other than
        // `startForeground()` within ~5s, so this has to happen even when the
        // command is about to stop the service.
        if (!enterForeground()) {
            listening = false
            transfer = null
        }
        instance = this
        applyState()
        return if (listening) START_STICKY else START_NOT_STICKY
    }

    // "Turn off" on the notification. The setting is written here as well as by
    // Dart: with no activity the engine goes away before Dart could save it.
    private fun disableListening() {
        listening = false
        getSharedPreferences(FLUTTER_PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(LISTENING_PREF, false).apply()
        WispEngine.bridge?.notifyListeningDisabled()
        WispEngine.releaseIfUnused()
    }

    private fun applyState() {
        if (listening || transferring) {
            // Re-posting is a plain notify unless the type has to change: every
            // `startForegroundService()` would arm a fresh ~5s deadline, once a
            // second for the life of a transfer (field crash, v2.1.0).
            if (foregroundType != wantedType()) enterForeground() else postNotification()
        }
        setWakeLockHeld(listening || transferring)
        setWifiLockHeld(transferring)
        setWatchingNetwork(listening)
        if (listening) {
            WispEngine.startDart(this)
        } else if (!transferring) {
            instance = null
            stopSelf()
        }
    }

    // `dataSync` is capped at 6 h a day and barred from boot on Android 15+, so
    // listening runs as `connectedDevice`: it exists to talk to other devices
    // over the network.
    private fun wantedType(): Int = when {
        Build.VERSION.SDK_INT < Build.VERSION_CODES.Q -> 0
        listening -> ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
        else -> ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
    }

    private fun enterForeground(): Boolean = try {
        val type = wantedType()
        ServiceCompat.startForeground(this, NOTIFICATION_ID, buildNotification(this), type)
        foregroundType = type
        true
    } catch (e: Exception) {
        // A sticky restart happens in the background, where Android 12+ may
        // refuse; the battery-optimisation exemption is what lifts that.
        Log.w(TAG, "could not enter the foreground: ${e.message}")
        false
    }

    private fun postNotification() {
        try {
            (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
                .notify(NOTIFICATION_ID, buildNotification(this))
        } catch (_: SecurityException) {
            // POST_NOTIFICATIONS denied.
        }
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        setWakeLockHeld(false)
        setWifiLockHeld(false)
        setWatchingNetwork(false)
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    // iroh does not detect network changes on Android. Without this it keeps
    // using the old network's sockets and senders cannot reach the device.
    private fun setWatchingNetwork(watch: Boolean) {
        val manager = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val current = networkCallback
        if (watch && current == null) {
            val callback = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) = WispNative.onNetworkChanged()

                override fun onLinkPropertiesChanged(
                    network: Network,
                    linkProperties: LinkProperties,
                ) = WispNative.onNetworkChanged()

                override fun onLost(network: Network) = WispNative.onNetworkChanged()
            }
            manager.registerDefaultNetworkCallback(callback)
            networkCallback = callback
        } else if (!watch && current != null) {
            manager.unregisterNetworkCallback(current)
            networkCallback = null
        }
    }

    private fun setWakeLockHeld(held: Boolean) {
        if (held && wakeLock == null) {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "wisp:transfer-cpu").apply {
                setReferenceCounted(false)
                acquire()
            }
        } else if (!held) {
            wakeLock?.takeIf { it.isHeld }?.release()
            wakeLock = null
        }
    }

    private fun setWifiLockHeld(held: Boolean) {
        if (!held) {
            wifiLock?.takeIf { it.isHeld }?.release()
            wifiLock = null
            return
        }
        if (wifiLock != null) return
        // Null on devices without Wi-Fi (android.hardware.wifi is optional);
        // the wake lock is then the whole keepalive.
        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return
        // WIFI_MODE_FULL_HIGH_PERF is deprecated at API 29 in favour of
        // WIFI_MODE_FULL_LOW_LATENCY. Both branches here used to name the
        // deprecated constant, so on every device Wisp actually ships to the
        // modern mode was never requested at all.
        //
        // Low latency is not a substitute for keeping the screen awake: the
        // platform only honours it while the app is foreground *with the screen
        // on*. A sleeping screen costs ~4x throughput no matter which lock is
        // held - see AppSettings.keepScreenOnDuringTransfer.
        val wifiMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            WifiManager.WIFI_MODE_FULL_LOW_LATENCY
        } else {
            @Suppress("DEPRECATION")
            WifiManager.WIFI_MODE_FULL_HIGH_PERF
        }
        wifiLock = wm.createWifiLock(wifiMode, "wisp:transfer-wifi").apply {
            setReferenceCounted(false)
            acquire()
        }
    }
}
