package dev.vigov5.wisp

import android.app.KeyguardManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat

/// Alerts for transfers that arrive while Wisp is not on screen.
internal object TransferNotifications {
    private const val CHANNEL_ID = "wisp_incoming"
    private const val OFFER_NOTIFICATION_ID = 4712
    private const val RESULT_NOTIFICATION_ID = 4713

    // The receiver core stops waiting for an answer after 120 s.
    private const val OFFER_TIMEOUT_MS = 120_000L

    fun showOffer(context: Context, id: Int, title: String, body: String, withActions: Boolean) {
        val builder = builder(context, title, body)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setTimeoutAfter(OFFER_TIMEOUT_MS)
        if (withActions) {
            builder
                .addAction(0, "Decline", action(context, id, accept = false))
                .addAction(
                    NotificationCompat.Action.Builder(
                        0, "Accept", action(context, id, accept = true),
                    )
                        // Files must not be accepted from the lock screen.
                        .setAuthenticationRequired(true)
                        .build(),
                )
        }
        post(context, OFFER_NOTIFICATION_ID, builder)
    }

    fun cancelOffer(context: Context) = manager(context).cancel(OFFER_NOTIFICATION_ID)

    fun showResult(context: Context, title: String, body: String) =
        post(context, RESULT_NOTIFICATION_ID, builder(context, title, body))

    fun openAppIntent(context: Context): PendingIntent? =
        context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
            PendingIntent.getActivity(
                context,
                1,
                it,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
        }

    private fun action(context: Context, id: Int, accept: Boolean): PendingIntent =
        PendingIntent.getBroadcast(
            context,
            if (accept) 1 else 0,
            Intent(context, OfferActionReceiver::class.java)
                .putExtra(OfferActionReceiver.EXTRA_ID, id)
                .putExtra(OfferActionReceiver.EXTRA_ACCEPT, accept),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )

    private fun builder(context: Context, title: String, body: String) =
        NotificationCompat.Builder(context, CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(body)
            .setSmallIcon(R.drawable.ic_stat_wisp)
            // Android bundles an app's ungrouped notifications, which would
            // hide the Accept and Decline buttons.
            .setGroup(CHANNEL_ID)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setAutoCancel(true)
            .setContentIntent(openAppIntent(context))

    private fun post(context: Context, id: Int, builder: NotificationCompat.Builder) {
        val manager = manager(context)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "Incoming files",
                    NotificationManager.IMPORTANCE_HIGH,
                ).apply { description = "Asks you to accept incoming files and tells you when they arrive." },
            )
        }
        manager.notify(id, builder.build())
    }

    private fun manager(context: Context) =
        context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
}

class OfferActionReceiver : BroadcastReceiver() {
    companion object {
        const val EXTRA_ID = "id"
        const val EXTRA_ACCEPT = "accept"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val accept = intent.getBooleanExtra(EXTRA_ACCEPT, false)
        // Before Android 12 the system ignores setAuthenticationRequired.
        if (accept && Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            val keyguard = context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
            if (keyguard.isDeviceLocked) return
        }
        TransferNotifications.cancelOffer(context)
        WispEngine.bridge?.deliverOfferAction(
            intent.getIntExtra(EXTRA_ID, 0),
            accept,
        )
    }
}
