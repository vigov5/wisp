import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../features/receive/application/resume_poll.dart';
import '../features/receive/application/service.dart';
import '../features/send/application/controller.dart';
import '../features/send/application/model.dart';
import '../features/send/application/state.dart';
import '../features/transfers/application/controller.dart';
import '../features/transfers/application/service.dart';
import '../features/transfers/application/state.dart' as transfer_state;
import '../features/update/application/update_providers.dart';
import '../features/update/domain/update_status.dart';
import '../features/update/presentation/update_available_dialog.dart';
import 'app_router.dart';
import '../theme/wisp_theme.dart';
import '../features/settings/settings_providers.dart';
import '../features/settings/application/controller.dart';
import '../platform/android/keepalive_lifecycle_observer.dart';
import '../platform/android/multicast_lock_channel.dart';
import '../features/usb_cable/application/usb_cable_controller.dart';
import '../platform/share_intent.dart';
import '../features/send/application/send_selection_picker.dart';
import '../features/send/application/source_rejections.dart';
import '../platform/native_source.dart';
import '../platform/android_file_picker.dart';
import '../platform/desktop_integration.dart';
import '../platform/platform_features.dart';
import '../platform/windows_context_menu.dart';
import '../platform/rust/receiver/source.dart';

class WispApp extends ConsumerStatefulWidget {
  const WispApp({super.key, this.initialSendPaths = const []});

  /// Process launch arguments. On Windows this carries a "Send via Wisp"
  /// file/folder path when the app is cold-started from the context menu.
  final List<String> initialSendPaths;

  @override
  ConsumerState<WispApp> createState() => _WispAppState();
}

class _WispAppState extends ConsumerState<WispApp> with WidgetsBindingObserver {
  late final GoRouter _router;
  late final ReceiverServiceSource _receiverService;
  late final KeepaliveLifecycleObserver _keepaliveObserver;
  StreamSubscription<SharedFiles>? _shareIntentSub;
  StreamSubscription<String>? _shareTextSub;
  StreamSubscription<List<SourceRejection>>? _pickRejectionSub;
  StreamSubscription<List<String>>? _windowsSendSub;
  StreamSubscription<void>? _windowsSurfaceSub;

  // A cold-start share can finish resolving before any route is on screen to
  // host a SnackBar, so the messenger sits above the router rather than
  // inside whichever page happens to be showing.
  final GlobalKey<ScaffoldMessengerState> _messengerKey =
      GlobalKey<ScaffoldMessengerState>();
  bool _discoverableEnabled = false;
  // False when Android started the engine with no activity (after a reboot).
  bool _isForeground =
      WidgetsBinding.instance.lifecycleState != AppLifecycleState.detached;
  // True while the USB-cable IP tunnel is up. Forces discoverability on so the
  // device advertises over the cable and EITHER phone can send to the other
  // (the cable peer is found via unicast discovery to the tunnel gateway).
  // Sourced from usbCableControllerProvider (single AOA event subscription).
  bool _usbCableTunnelUp = false;

  @override
  void initState() {
    super.initState();
    _router = buildAppRouter(
      observers: [DiscoveryRouterObserver(_applyDiscoverability)],
    );
    _receiverService = ref.read(receiverServiceSourceProvider);
    _keepaliveObserver = KeepaliveLifecycleObserver(
      hasActiveTransfer: _hasActiveTransfer,
    );
    WidgetsBinding.instance.addObserver(_keepaliveObserver);
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _applyDiscoverability();
        _wireShareIntent();
        _wireWindowsSendIntent();
        // Fire-and-forget startup side-effects. Guard each so a failure (a
        // missing plugin/bridge under widget tests, or a transient runtime
        // error) stays contained instead of surfacing as an unhandled async
        // error — neither is essential to a usable first frame.
        unawaited(
          _maybePromptContextMenu().catchError(
            (Object error) =>
                debugPrint('[app] context-menu prompt skipped: $error'),
          ),
        );
        // Compiled out of the F-Droid build, which must not reach
        // api.github.com for releases it does not ship. See hasInAppUpdates.
        if (hasInAppUpdates) {
          unawaited(
            ref
                .read(updateControllerProvider.notifier)
                .checkForUpdates()
                .catchError(
                  (Object error) =>
                      debugPrint('[app] update check skipped: $error'),
                ),
          );
        }
      }
    });
  }

  // Wires OS-level shares into the Send draft route: Android's ACTION_SEND /
  // ACTION_SEND_MULTIPLE, and iOS files opened via the share sheet / "Open in
  // Wisp".  On cold start the cached files are pulled once; on warm start they
  // arrive via the broadcast stream.  No-op on desktop.
  void _wireShareIntent() {
    if (!ShareIntent.isSupported) return;
    unawaited(
      ShareIntent.getInitialSharedFiles().then((shared) {
        if (!mounted) return;
        _handleShare(shared);
      }),
    );
    unawaited(
      ShareIntent.getInitialSharedText().then((text) {
        if (!mounted || text == null) return;
        _openSendTextDraftWith(text);
      }),
    );
    _shareIntentSub = ShareIntent.onSharedFiles.listen((shared) {
      if (!mounted) return;
      _handleShare(shared);
    });
    _shareTextSub = ShareIntent.onSharedText.listen((text) {
      if (!mounted) return;
      _openSendTextDraftWith(text);
    });
    // A pick reports the same way a share does: fewer files than the user
    // chose, and one line saying which ones the platform would not hand over.
    if (Platform.isAndroid) {
      _pickRejectionSub = AndroidFilePicker.onRejected.listen((rejected) {
        if (!mounted) return;
        _showRejections(rejected);
      });
    }
  }

  // Wires the Windows "Send via Wisp" context-menu integration.  Cold-start
  // paths arrive as launch arguments (widget.initialSendPaths); warm-start
  // paths (forwarded from a second launch via WM_COPYDATA) arrive on the
  // broadcast stream and aggregate into the current draft.  No-op off Windows.
  void _wireWindowsSendIntent() {
    if (!Platform.isWindows) return;
    _handleWindowsSendPaths(widget.initialSendPaths);
    _windowsSendSub = WindowsContextMenu.onSendViaWisp.listen((paths) {
      if (!mounted) return;
      _handleWindowsSendPaths(paths);
    });
    // A plain relaunch of an already-running instance (double-click / taskbar)
    // asks the window to surface instead of opening a second one. Bring it back
    // to the front — otherwise a tray-hidden window appears to do nothing.
    _windowsSurfaceSub = WindowsContextMenu.onSurfaceRequested.listen((_) {
      if (!mounted) return;
      unawaited(DesktopIntegration.instance.bringToFront());
    });
  }

  // Opens or extends the Send draft with the given file/folder paths.  When a
  // draft is already in progress the items are appended (multi-select and
  // forwarded launches aggregate into one draft); otherwise a fresh draft is
  // opened.
  void _handleWindowsSendPaths(List<String> paths) {
    final files = _sendPickedFilesFromSources(
      paths
          .where((path) => path.trim().isNotEmpty)
          .map(NativeSource.fromPath)
          .toList(growable: false),
    );
    if (files.isEmpty) return;
    // Surface the window: on a warm-start forward it may be minimized to the
    // taskbar or hidden in the tray, and opening the draft alone won't show it.
    unawaited(DesktopIntegration.instance.bringToFront());
    // Drive the controller state ourselves rather than relying on the draft
    // route's builder to seed via `beginDraft`: when the draft route already
    // sits in the stack, navigating back to it reuses the existing page and its
    // `initState` never re-runs, so the forwarded file would be dropped.
    final notifier = ref.read(sendControllerProvider.notifier);
    if (ref.read(sendControllerProvider) is SendStateDrafting) {
      // Already drafting — the draft screen is up. Fold the items in; only
      // navigate if we've somehow drifted off it. (Guard avoids churning the
      // route on rapid multi-select forwards.)
      notifier.appendDraftItems(files);
      final currentPath = _router.routeInformationProvider.value.uri.path;
      if (currentPath != AppRoutePaths.sendDraft) {
        _router.go(AppRoutePaths.sendDraft, extra: const <SendPickedFile>[]);
      }
    } else {
      // Idle / transferring / a finished result. Start a fresh draft and
      // navigate UNCONDITIONALLY. The transfer route is reached via `push`, and
      // with go_router's optionURLReflectsImperativeAPIs = false the reported
      // path still reads `/send/draft` while that pushed route is on top — so a
      // path-guarded `go` would be skipped and strand us on the transfer route
      // (stuck on "Gathering transfer details…"). `go` rebuilds the stack from
      // the URL and drops the imperatively-pushed route. Empty `extra` so the
      // draft route reuses the state we just set instead of re-seeding.
      notifier.beginDraft(files);
      _router.go(AppRoutePaths.sendDraft, extra: const <SendPickedFile>[]);
    }
  }

  // Shows the one-time "add Wisp to the right-click menu?" prompt on first
  // launch (Windows only), unless already prompted or already registered.
  Future<void> _maybePromptContextMenu() async {
    if (!Platform.isWindows) return;
    final repository = ref.read(settingsRepositoryProvider);
    if (repository.contextMenuPrompted()) return;
    if (await WindowsContextMenu.isRegistered()) {
      await repository.markContextMenuPrompted();
      return;
    }
    final navContext = _router.routerDelegate.navigatorKey.currentContext;
    if (navContext == null || !navContext.mounted) return;

    final add = await showDialog<bool>(
      context: navContext,
      builder: (context) => AlertDialog(
        title: const Text('Add "Send via Wisp" to the right-click menu?'),
        content: const Text(
          'Right-click any file or folder in File Explorer to send it '
          'instantly with Wisp. You can change this later in Settings.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: FilledButton.styleFrom(backgroundColor: kAccentCyanStrong),
            child: const Text('Add'),
          ),
        ],
      ),
    );

    if (add == true) {
      await WindowsContextMenu.register();
    }
    await repository.markContextMenuPrompted();
  }

  // Opens the draft for whatever the share produced, and says what it
  // could not.  A file the platform refused is worth a sentence even when the
  // rest of the share went through: dropping it silently is how a share of one
  // large file used to look like the app doing nothing at all.
  void _handleShare(SharedFiles shared) {
    _openSendDraftWith(shared.sources);
    if (shared.rejected.isNotEmpty) {
      _showRejections(shared.rejected);
    }
  }

  void _showRejections(List<SourceRejection> rejected) {
    final messenger = _messengerKey.currentState;
    if (messenger == null) {
      // A cold-start share can resolve before the first frame — an instant
      // refusal costs no I/O at all. Wait one frame for the messenger rather
      // than dropping the only explanation the user gets.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _messengerKey.currentState != null) {
          _showRejections(rejected);
        }
      });
      return;
    }
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(describeSourceRejections(rejected)),
          duration: const Duration(seconds: 6),
        ),
      );
  }

  void _openSendDraftWith(List<NativeSource> sources) {
    final files = _sendPickedFilesFromSources(sources);
    if (files.isEmpty) return;
    _router.go(AppRoutePaths.sendDraft, extra: files);
  }

  // Converts platform-provided sources into Send draft entries, using the
  // directory factory for folders so recursive sends are planned correctly.
  // A descriptor-backed source is never a directory and has no path to stat,
  // so the folder check is skipped for it.
  List<SendPickedFile> _sendPickedFilesFromSources(List<NativeSource> sources) {
    return sources
        .map((source) {
          if (!source.fromDescriptor &&
              FileSystemEntity.isDirectorySync(source.path)) {
            return SendPickedFile.directory(source.path);
          }
          return sendPickedFileFromNativeSource(source);
        })
        .toList(growable: false);
  }

  // Routes a shared text/plain payload into the Share-text flow: seed a text
  // draft, then open the draft/destination screen (no files attached).
  void _openSendTextDraftWith(String text) {
    if (text.trim().isEmpty) return;
    ref.read(sendControllerProvider.notifier).beginTextDraft(text);
    _router.go(AppRoutePaths.sendDraft, extra: const <SendPickedFile>[]);
  }

  bool _hasActiveTransfer() {
    final sendState = ref.read(sendControllerProvider);
    final sendActive =
        sendState is SendStateTransferring && !sendState.transfer.isTerminal;
    final receiveActive =
        ref.read(transfersServiceProvider).phase ==
        transfer_state.TransferSessionPhase.receiving;
    return sendActive || receiveActive;
  }

  // Receiver LAN discovery follows the Settings "discoverable" toggle and the
  // app's foreground state — NOT the current route. As long as the user keeps
  // discovery on and the app is foreground (or receiving in the background is
  // on), this device advertises on every
  // screen (Home, Send composer, Settings…), so a sender can always find it.
  // This is what makes PC→phone work over an offline link like USB tethering:
  // the phone stays discoverable instead of going dark the moment it leaves
  // Home.
  //
  // Re-applied (not set once) on settings change, lifecycle resume, navigation,
  // and whenever the receiver service (re)starts. The re-apply matters: the
  // Rust bridge silently no-ops `setDiscoverable` until the receiver service is
  // registered, so a single startup call can race ahead of service init and be
  // lost. Re-asserting on the service-state stream closes that gap. Repeated
  // `setDiscoverable(true)` is cheap — Rust keeps an existing advertisement
  // alive instead of rebuilding it.
  void _applyDiscoverability() {
    final settings = ref.read(settingsControllerProvider).settings;
    final reachable = _isForeground || settings.receiveInBackground;
    // The cable tunnel forces discoverability (even if the Settings default is
    // off, or the app isn't foreground) so a freshly-plugged cable lets either
    // side send without the user toggling anything.
    final wanted =
        (settings.discoverableByDefault && reachable) || _usbCableTunnelUp;
    if (wanted != _discoverableEnabled) {
      _discoverableEnabled = wanted;
      debugPrint('[app] receiver discovery ${wanted ? 'enabled' : 'disabled'}');
    }
    unawaited(_receiverService.setDiscoverable(enabled: wanted));
    // Android filters inbound multicast unless an app holds the Wi-Fi
    // multicast lock, so without it this device can announce itself but never
    // hear a peer's query or announcement — LAN discovery fails in both
    // directions. Tied to `reachable` rather than to `wanted`, because browsing
    // for other devices needs it just as much as answering queries does, and a
    // user who turned off "discoverable" can still scan from the send screen.
    unawaited(MulticastLock.setHeld(held: reachable));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (foreground == _isForeground) return;
    _isForeground = foreground;
    _applyDiscoverability();
    if (foreground) _reconfirmStalePairingCode();
  }

  DateTime? _lastResumePoll;

  /// A code marked "Local only" usually describes a network the device has
  /// since left: Android freezes the process in the background, so the
  /// receiver's 15s maintenance tick does not run while we are away and the
  /// badge still reflects whatever was true minutes ago. Worse, a backoff
  /// earned back then can hold it there for another two minutes after we
  /// return.
  ///
  /// So on resume, ask the receiver to re-confirm. This polls rather than
  /// re-registers — a code the server still vouches for survives, which is
  /// what makes it safe to do without the user asking. The outcome arrives on
  /// the pairing stream; there is nothing to await here.
  void _reconfirmStalePairingCode() {
    final now = DateTime.now();
    final poll = shouldPollOnResume(
      isStale: ref.read(receiverServiceProvider).pairingCode.isStale,
      now: now,
      lastPoll: _lastResumePoll,
    );
    if (!poll) return;

    _lastResumePoll = now;
    unawaited(_receiverService.pollRegistration());
  }

  @override
  void dispose() {
    unawaited(_shareIntentSub?.cancel());
    unawaited(_pickRejectionSub?.cancel());
    unawaited(_shareTextSub?.cancel());
    unawaited(_windowsSendSub?.cancel());
    unawaited(_windowsSurfaceSub?.cancel());
    WidgetsBinding.instance.removeObserver(_keepaliveObserver);
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_receiverService.setDiscoverable(enabled: false));
    unawaited(MulticastLock.setHeld(held: false));
    super.dispose();
  }

  // Surfaces the "update available" dialog when a check (startup or manual)
  // transitions into the `available` phase. This is the single source of truth
  // for the prompt — the Settings/About manual check only shows inline
  // feedback for the up-to-date / error outcomes.
  void _maybeShowUpdateDialog(UpdateState? prev, UpdateState next) {
    final becameAvailable =
        prev?.phase != UpdatePhase.available &&
        next.phase == UpdatePhase.available;
    if (!becameAvailable || next.release == null) return;
    final navContext = _router.routerDelegate.navigatorKey.currentContext;
    if (navContext == null || !navContext.mounted) return;
    unawaited(showUpdateAvailableDialog(navContext, ref, next.release!));
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<UpdateState>(updateControllerProvider, _maybeShowUpdateDialog);

    // Keep LAN discoverability in sync with the Settings toggle, and re-assert
    // it whenever the receiver service (re)starts so a startup race can't leave
    // the device silently un-advertised. See `_applyDiscoverability`.
    ref.listen(
      settingsControllerProvider.select(
        (s) =>
            (s.settings.discoverableByDefault, s.settings.receiveInBackground),
      ),
      (_, _) => _applyDiscoverability(),
    );
    ref.listen(receiverServiceProvider, (_, _) => _applyDiscoverability());

    // Keep the USB-cable controller alive (single AOA event subscription +
    // auto-establish) and force discoverability while its tunnel is up so
    // either phone can send over the cable.
    ref.listen(usbCableControllerProvider.select((s) => s.tunnelUp), (_, up) {
      _usbCableTunnelUp = up;
      _applyDiscoverability();
    });

    // When an incoming offer arrives while the user is on any other screen
    // (Settings, Saved devices, QR pairing/scan, deep dialogs, etc.), pop
    // anything stacked on top of the GoRouter and push the receive-transfer
    // route so the user sees the confirm prompt immediately.
    ref.listen<transfer_state.TransferSessionState>(
      transfersViewStateProvider,
      (prev, next) {
        // Desktop: once the offer is no longer awaiting the user's decision
        // (accepted in-app, declined, or the session ended), pull down any
        // incoming-transfer toast. A delayed OS notification could otherwise
        // fire a stale Accept/Decline against a finished transfer.
        if (DesktopIntegration.isSupported) {
          const awaitingDecision = {
            transfer_state.TransferSessionPhase.connecting,
            transfer_state.TransferSessionPhase.offerPending,
          };
          // Terminal phases where any incoming toast — a decision one or the
          // button-less auto-accept info one — has outlived its purpose.
          const settled = {
            transfer_state.TransferSessionPhase.completed,
            transfer_state.TransferSessionPhase.cancelled,
            transfer_state.TransferSessionPhase.failed,
            transfer_state.TransferSessionPhase.idle,
          };
          final wasAwaiting =
              prev != null && awaitingDecision.contains(prev.phase);
          final leftAwaiting =
              wasAwaiting && !awaitingDecision.contains(next.phase);
          // An auto-accepted offer's toast carries no Accept/Decline to go
          // stale, so keep it up as the transfer moves connecting → receiving;
          // it's cleared only once the transfer finishes (settled, below). A
          // normal decision toast is still pulled the moment the offer stops
          // awaiting a decision.
          final prevAutoAccepted = prev?.offer?.autoAccepted ?? false;
          if ((leftAwaiting && !prevAutoAccepted) ||
              settled.contains(next.phase)) {
            unawaited(DesktopIntegration.instance.dismissIncomingTransfer());
          }
        }

        final wasIdle =
            prev == null ||
            prev.phase == transfer_state.TransferSessionPhase.idle;
        final nowActive =
            next.phase != transfer_state.TransferSessionPhase.idle;
        if (!wasIdle || !nowActive) return;

        // Desktop: alert the user with a native toast when an offer arrives
        // while Wisp isn't focused (hidden in the tray, minimized, or behind
        // another window). Clicking the toast brings the window forward to the
        // confirm prompt. No-op when the window is already focused.
        if (DesktopIntegration.isSupported) {
          final offer = next.offer;
          final sender = offer?.displaySenderName ?? 'Someone';
          final isText = offer?.isTextOffer ?? false;
          // A trusted-device auto-accept still deserves a heads-up, but with no
          // Accept/Decline — the decision is already made. The toast just
          // announces the incoming transfer and opens the window on click.
          final autoAccepted = offer?.autoAccepted ?? false;
          // File offers get one-tap Accept / Decline buttons on the toast.
          // Text offers omit them — accepting text needs a Copy-vs-Save choice
          // that only makes sense in the in-app prompt, so the toast just
          // opens the window. Auto-accepted offers omit them for the same
          // "nothing to decide" reason.
          final withButtons = !isText && !autoAccepted;
          final notifier = ref.read(transfersServiceProvider.notifier);
          // The OS can surface a toast late (or keep it in the Action Center),
          // so guard the one-tap actions: only respond if the offer is still
          // pending when the button is actually tapped, otherwise a stale tap
          // would fire Accept/Decline against a finished transfer.
          bool offerStillPending() =>
              ref.read(transfersViewStateProvider).phase ==
              transfer_state.TransferSessionPhase.offerPending;
          unawaited(
            DesktopIntegration.instance.notifyIncomingTransfer(
              title: isText
                  ? '$sender is sending you text'
                  : '$sender is sending you files',
              body: autoAccepted
                  ? 'Trusted device — accepting automatically.'
                  : 'Click to review and accept in Wisp.',
              onAccept: withButtons
                  ? () {
                      if (offerStillPending()) {
                        unawaited(notifier.acceptOffer());
                      }
                    }
                  : null,
              onDecline: withButtons
                  ? () {
                      if (offerStillPending()) {
                        unawaited(notifier.declineOffer());
                      }
                    }
                  : null,
            ),
          );
        }

        final currentPath = _router.routeInformationProvider.value.uri.path;
        if (currentPath == AppRoutePaths.receiveTransfer) return;

        // Dismiss any modal routes pushed via Navigator (QrPairingPage,
        // QrScanPage, etc.) so the receive-transfer route lands on top.
        final navContext = _router.routerDelegate.navigatorKey.currentContext;
        if (navContext != null) {
          Navigator.of(navContext).popUntil((route) => route.isFirst);
        }
        _router.push(AppRoutePaths.receiveTransfer);
      },
    );

    final themeMode = ref.watch(
      settingsControllerProvider.select((s) => s.settings.themeMode),
    );

    return MaterialApp.router(
      title: 'Wisp',
      debugShowCheckedModeBanner: false,
      scaffoldMessengerKey: _messengerKey,
      theme: buildWispTheme(Brightness.light),
      darkTheme: buildWispTheme(Brightness.dark),
      themeMode: themeMode,
      routerConfig: _router,
    );
  }
}

class DiscoveryRouterObserver extends NavigatorObserver {
  DiscoveryRouterObserver(this._sync);

  final VoidCallback _sync;

  void _scheduleSync() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    _scheduleSync();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    _scheduleSync();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didRemove(route, previousRoute);
    _scheduleSync();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    _scheduleSync();
  }
}
