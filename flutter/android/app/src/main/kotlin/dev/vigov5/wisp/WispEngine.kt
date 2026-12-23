package dev.vigov5.wisp

import android.content.Context
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

/// The one FlutterEngine of the process.
///
/// Not owned by [MainActivity], because Dart answers offers and saves the files,
/// and has to keep running after the activity is closed. There cannot be a
/// second engine for background work: the Rust bridge has one transfer listener,
/// and the last engine to attach would get all the offers.
///
/// Main thread only.
internal object WispEngine {
    const val CACHE_ID = "wisp"

    private var engine: FlutterEngine? = null

    var bridge: PlatformBridge? = null
        private set

    private fun obtain(context: Context, shellArgs: Array<String>? = null): FlutterEngine {
        engine?.let { return it }
        val app = context.applicationContext
        // Before Dart can reach the network: without the Android context iroh's
        // resolver cannot read the system DNS config and sends every lookup to
        // Google's public servers instead.
        WispNative.install(app)
        WispNative.onEngineStarting()
        val created = FlutterEngine(app, shellArgs)
        bridge = PlatformBridge(app, created.dartExecutor.binaryMessenger)
        engine = created
        FlutterEngineCache.getInstance().put(CACHE_ID, created)
        return created
    }

    /// Runs Dart if it is not running yet. An activity does not do that itself
    /// for a cached engine.
    fun startDart(context: Context, shellArgs: Array<String>? = null) {
        val executor = obtain(context, shellArgs).dartExecutor
        if (!executor.isExecutingDart) {
            executor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        }
    }

    fun attach(activity: MainActivity, shellArgs: Array<String>): PlatformBridge {
        startDart(activity, shellArgs)
        val bridge = checkNotNull(bridge)
        // A share starts a second MainActivity inside the sharing app's task. An
        // engine renders into one activity, so the older one would come back
        // blank if it stayed around.
        bridge.host?.takeIf { it !== activity }?.finish()
        bridge.host = activity
        return bridge
    }

    fun detach(activity: MainActivity) {
        val bridge = bridge ?: return
        if (bridge.host !== activity) return
        bridge.host = null
        releaseIfUnused()
    }

    /// Destroys the engine when there is no activity and background receiving is
    /// off. It is kept during a transfer, and not destroyed when that ends either,
    /// because Dart still has to save the files.
    fun releaseIfUnused() {
        if (bridge?.host != null) return
        if (TransferKeepaliveService.listening || TransferKeepaliveService.transferring) return
        destroy()
    }

    private fun destroy() {
        bridge?.dispose()
        bridge = null
        FlutterEngineCache.getInstance().remove(CACHE_ID)
        engine?.destroy()
        WispNative.onEngineDestroyed()
        engine = null
    }
}
