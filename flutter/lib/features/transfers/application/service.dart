import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../platform/android/transfer_keepalive_channel.dart';
import '../../../platform/rust/receiver/fake_source.dart';
import '../../../platform/rust/receiver/source.dart';
import '../../../src/rust/api/error.dart' as rust_error;
import '../../../src/rust/api/receiver.dart' as rust_receiver;
import '../../../src/rust/api/transfer.dart' as rust_transfer;
import '../../saved_devices/application/saved_devices_controller.dart';
import '../../settings/application/controller.dart';
import 'connection_path.dart';
import 'format_utils.dart';
import 'identity.dart';
import 'manifest.dart';
import 'state.dart';

final transfersServiceSourceProvider = Provider<ReceiverServiceSource>(
  (ref) => FakeReceiverServiceSource(),
);

final transfersServiceProvider =
    NotifierProvider<TransfersServiceController, TransferSessionState>(
      TransfersServiceController.new,
    );

class TransfersServiceController extends Notifier<TransferSessionState> {
  StreamSubscription<rust_receiver.ReceiverTransferEvent>? _subscription;
  TransferIncomingOffer? _incomingOffer;
  DateTime? _transferStartTime;

  /// True from the moment an accept is taken until it has been answered.
  /// See [acceptOffer] for what a second one used to do.

  /// The accept being carried out, if any. Cleared when its offer ends first,
  /// so the next sender's offer is not mistaken for part of this one.
  Object? _acceptInFlight;

  /// Shows the finish screen that is being held back. Null when none is.
  void Function()? _showCompleted;
  DateTime? _lastKeepaliveAt;

  /// How the in-flight inline-text offer was accepted (Copy/Save), or `null`
  /// for a file transfer. Set in [acceptOffer] and consumed when the `completed`
  /// event lands, to skip the progress screen and route the finish state.
  TransferTextDelivery? _textDelivery;

  /// Saved file name + folder for a "Save .txt" delivery, surfaced on the finish
  /// screen. Set alongside [_textDelivery]; `null` for Copy and file transfers.
  SavedTextLocation? _savedText;

  @override
  TransferSessionState build() {
    final source = ref.watch(transfersServiceSourceProvider);
    _subscription?.cancel();
    _subscription = source.watchIncomingTransfers().listen((event) {
      switch (event.phase) {
        case rust_receiver.ReceiverTransferPhase.offerReady:
          // The bridge re-emits the *cached* offer event every time the
          // connection path changes — `api/receiver.rs` handles
          // `ConnectionPathChanged` by cloning `last_event` with the new path —
          // and until the transfer starts that cached event is still the
          // OfferReady one. Applied unconditionally it put the Save card back
          // on screen seconds after the user had tapped it: accepting a
          // 1911-file folder spends ~8 s creating destinations before Rust even
          // hears the answer, and the path watcher polls throughout. The user
          // tapped Save again, and only `_acceptInFlight` stopped that second
          // accept from tearing down the transfer the first had started.
          //
          // Same reasoning as the `connecting` guard below: a late offer event
          // must never regress a decision the user has already made. The path
          // itself is not lost — the `receiving` case refreshes it from every
          // progress event.
          _showCompleted?.call();
          // Without a held offer, the past decision was for a finished transfer
          // and this offer is new.
          if (_acceptInFlight != null ||
              (_incomingOffer != null && state.phase.isPastDecision)) {
            return;
          }
          final mapped = _mapIncomingOffer(event);
          // Trusted device + master switch on → skip the Accept/Decline card
          // and accept straight away. Pass the offer explicitly so the accept
          // uses this full manifest (not a stale, manifest-less connecting
          // offer). The `autoAccepted` flag rides along to the receiving screen
          // banner and the desktop toast.
          if (_shouldAutoAccept(mapped)) {
            _incomingOffer = mapped.copyWith(autoAccepted: true);
            unawaited(acceptOffer(offer: _incomingOffer));
            return;
          }
          _incomingOffer = mapped;
          state = TransferSessionState.offerPending(offer: _incomingOffer!);
          return;
        case rust_receiver.ReceiverTransferPhase.connecting:
          // A sender connected and identified itself, but its offer hasn't
          // arrived yet. Show a "connecting from <X>" screen built from the
          // sender identity (empty manifest). Ignore late/duplicate connecting
          // events once a real offer is in hand so we never regress a confirm
          // or receiving screen back to "connecting".
          _showCompleted?.call();
          if (_incomingOffer == null) {
            var connecting = _mapIncomingOffer(event);
            // The connecting event already carries the sender's endpointId, so
            // we can tell a trusted device apart before the offer lands and mark
            // the offer auto-accepted now. That makes the desktop toast render
            // button-less from the very first transition instead of briefly
            // showing Accept/Decline. The real accept still waits for OfferReady
            // (that's when the manifest/destinations exist).
            if (_shouldAutoAccept(connecting)) {
              connecting = connecting.copyWith(autoAccepted: true);
            }
            _incomingOffer = connecting;
            state = TransferSessionState.connecting(offer: connecting);
          }
          return;
        case rust_receiver.ReceiverTransferPhase.receiving:
          final freshPath = ConnectionPathInfo.fromReceiver(
            event.connectionPath,
          );
          if (_incomingOffer == null) {
            _incomingOffer = _mapIncomingOffer(event);
          } else if (freshPath != _incomingOffer!.connectionPath) {
            _incomingOffer = _incomingOffer!.copyWith(
              connectionPath: freshPath,
            );
          }
          if (_transferStartTime == null) {
            _transferStartTime = DateTime.now();
            _startKeepalive(senderName: _incomingOffer!.sender.displayName);
          }
          _maybeUpdateKeepalive(event: event);
          state = TransferSessionState.receiving(
            offer: _incomingOffer!,
            progress: _mapProgress(event),
          );
          return;
        case rust_receiver.ReceiverTransferPhase.completed:
          final offer = _mapIncomingOffer(event);
          final result = _mapResult(event);
          _stopKeepalive();
          final endpointId = offer.senderEndpointId;
          // Don't remember browser / ephemeral peers: their key is fresh each
          // session, so a saved entry is dead on arrival (and clutters Recent
          // with a "browser" that can never be re-dialed).
          if (endpointId != null &&
              endpointId.isNotEmpty &&
              !offer.sender.web &&
              !offer.sender.ephemeral) {
            unawaited(
              ref
                  .read(savedDevicesProvider.notifier)
                  .recordTransfer(
                    endpointId: endpointId,
                    label: offer.sender.displayName,
                    deviceType: offer.sender.deviceType.name,
                    bytesTransferred: result.bytesTransferred,
                    lastTicket: event.senderTicket,
                  ),
            );
          }
          final textDelivery = _textDelivery;
          final savedText = _savedText;
          _textDelivery = null;
          _savedText = null;
          if (textDelivery == TransferTextDelivery.copy) {
            // The snippet is already on the clipboard and the toast confirmed
            // it — dismiss straight back to idle, no finish screen.
            state = const TransferSessionState.idle();
            _incomingOffer = null;
            _transferStartTime = null;
            return;
          }
          if (textDelivery == TransferTextDelivery.save) {
            // Nothing actually streamed, so skip the 1s smoothing delay and
            // show the finish screen at once. Prefer the original offer, which
            // still carries `inlineText` so the result card renders the text
            // variant, and pass the saved name/folder for the message.
            state = TransferSessionState.completed(
              offer: _incomingOffer ?? offer,
              result: result,
              savedText: savedText,
            );
            _incomingOffer = null;
            _transferStartTime = null;
            return;
          }
          // The Rust `Completed` event ships an empty file list (see
          // completed_offer_event in crates/app/src/receiver/session.rs), so
          // the freshly mapped `offer` has no manifest items. Prefer the offer
          // retained from `offerReady`, which carries the full file list, so
          // the finish screen shows the same manifest the sender does. Capture
          // it now — the 1s delay below could see an intervening event mutate
          // `_incomingOffer`.
          final completedOffer = _incomingOffer ?? offer;
          // Released now, not after the delay: the next sender may already be
          // connecting, and its offer would be taken for a late event of this
          // transfer and dropped.
          _incomingOffer = null;
          _transferStartTime = null;
          void show() {
            _showCompleted = null;
            state = TransferSessionState.completed(
              offer: completedOffer,
              result: result,
            );
          }
          _showCompleted = show;
          unawaited(
            Future.delayed(const Duration(milliseconds: 1000)).then((_) {
              if (identical(_showCompleted, show)) show();
            }),
          );
          return;
        case rust_receiver.ReceiverTransferPhase.cancelled:
          _acceptInFlight = null;
          final offer = _mapIncomingOffer(event);
          _stopKeepalive();
          // Persist a recent-device entry even though the transfer didn't
          // finish — the peer was reachable and the user may want to retry
          // later.  Uses bytesReceived (partial) for the totalBytes counter.
          // Browser / ephemeral peers are skipped (their key won't survive).
          final endpointId = offer.senderEndpointId;
          if (endpointId != null &&
              endpointId.isNotEmpty &&
              !offer.sender.web &&
              !offer.sender.ephemeral) {
            unawaited(
              ref
                  .read(savedDevicesProvider.notifier)
                  .recordTransfer(
                    endpointId: endpointId,
                    label: offer.sender.displayName,
                    deviceType: offer.sender.deviceType.name,
                    bytesTransferred: offer.bytesReceived,
                    lastTicket: event.senderTicket,
                  ),
            );
          }
          // Like the completed event, the cancelled event carries no file
          // list, so prefer the offer retained from `offerReady` to keep the
          // manifest on the finish screen. recordTransfer above still uses the
          // fresh `offer` for its accurate partial bytesReceived / ticket.
          state = TransferSessionState.cancelled(
            offer: _incomingOffer ?? offer,
            errorMessage: event.error?.message ?? event.statusMessage,
          );
          _incomingOffer = null;
          _transferStartTime = null;
          return;
        case rust_receiver.ReceiverTransferPhase.failed:
          _acceptInFlight = null;
          final offer = _mapIncomingOffer(event);
          _stopKeepalive();
          state = TransferSessionState.failed(
            offer: offer,
            errorMessage: event.error?.message ?? event.statusMessage,
            errorTitle: event.error?.title,
            errorRecovery: event.error?.recovery,
          );
          _incomingOffer = null;
          _transferStartTime = null;
          return;
        case rust_receiver.ReceiverTransferPhase.declined:
          _acceptInFlight = null;
          _stopKeepalive();
          state = const TransferSessionState.idle();
          _incomingOffer = null;
          _transferStartTime = null;
          return;
      }
    });
    ref.onDispose(() => _subscription?.cancel());
    return const TransferSessionState.idle();
  }

  Future<void> acceptOffer({
    TransferTextDelivery? textDelivery,
    SavedTextLocation? savedText,
    TransferIncomingOffer? offer,
  }) async {
    // A second Accept destroys the transfer the first one started, so the
    // second is dropped.
    //
    // Measured on a device, 1911 files: tap 1 spent 18.5 s creating
    // destinations, sent the accept, and the transfer began. Tap 2 had been
    // waiting on the platform lock all that time; it got it 1 ms later and
    // began, as every accept does, by releasing the previously held
    // destinations — the 1911 descriptors tap 1's transfer was writing into.
    // The transfer died 140 ms after starting, always on the first file, and
    // tap 2 then failed with "no pending offer" because tap 1 had consumed the
    // offer. That looked like an intermittent fetch bug for hours; it was two
    // taps.
    //
    // Guarded here rather than in the platform layer: nothing down there can
    // tell a stale batch from a live one, while up here a second accept has no
    // meaning at all.
    if (_acceptInFlight != null) {
      debugPrint('[receiver] ignoring a second accept while one is in flight');
      return;
    }
    final attempt = Object();
    _acceptInFlight = attempt;
    try {
      await _acceptOffer(
        isWithdrawn: () => !identical(_acceptInFlight, attempt),
        textDelivery: textDelivery,
        savedText: savedText,
        offer: offer,
      );
    } finally {
      if (identical(_acceptInFlight, attempt)) _acceptInFlight = null;
    }
  }

  Future<void> _acceptOffer({
    required bool Function() isWithdrawn,
    TransferTextDelivery? textDelivery,
    SavedTextLocation? savedText,
    TransferIncomingOffer? offer,
  }) async {
    final source = ref.read(transfersServiceSourceProvider);
    // An explicit [offer] wins: the auto-accept path passes the freshly-mapped
    // OfferReady offer (full manifest + autoAccepted flag). Falling back to
    // `state.offer` there would risk the manifest-less `connecting` offer, whose
    // empty file list would starve Android's destination creation.
    offer ??= state.offer ?? _incomingOffer ?? _offerFromFakeSource(source);
    _textDelivery = textDelivery;
    _savedText = savedText;
    // Inline text already arrived in the offer — there's nothing to transfer,
    // so we skip the progress screen and let the `completed` event route the
    // finish state (idle for Copy, result card for Save). File transfers still
    // show the optimistic `receiving` state while bytes stream in.
    if (offer != null && textDelivery == null) {
      state = TransferSessionState.receiving(
        offer: offer,
        progress: TransferTransferProgress(
          bytesTransferred: offer.bytesReceived,
          totalBytes: offer.manifest.totalSizeBytes,
          completedFiles: 0,
          totalFiles: offer.manifest.itemCount,
        ),
      );
    }
    try {
      await source.respondToOffer(
        accept: true,
        transferPaths:
            offer?.manifest.items
                .map((item) => item.path)
                .toList(growable: false) ??
            const <String>[],
        collectionHash: offer?.collectionHash,
        isWithdrawn: isWithdrawn,
      );
    } catch (error) {
      // The offer's own ending is already on screen, and the state may belong
      // to the next sender by now.
      if (isWithdrawn()) return;
      _textDelivery = null;
      _savedText = null;
      // Deliberately not rethrown. Both callers drop the future — one is an
      // expression-bodied VoidCallback, the other an `unawaited` — so a
      // rethrow could only ever land as `Unhandled Exception: Instance of
      // 'UserFacingErrorData'`, which is what a device log showed: the reason
      // the accept failed never reached the user *or* the log.
      final detail = error is rust_error.UserFacingErrorData
          ? '${error.kind} ${error.title}: ${error.message}'
                '${error.recovery == null ? '' : ' — ${error.recovery}'} '
                '(retryable=${error.retryable})'
          : '$error';
      debugPrint('[receiver] accept failed: $detail');
      if (offer == null) {
        _incomingOffer = null;
        state = const TransferSessionState.idle();
        return;
      }
      // A retryable failure keeps the offer on screen, which is what this
      // path always did: the sender is still waiting and Accept can be tapped
      // again. Anything else now says what went wrong — the failed phase
      // renders title, message and recovery — instead of bouncing the user
      // back to an unchanged offer card with no explanation.
      final userFacing = error is rust_error.UserFacingErrorData ? error : null;
      final isFinal = userFacing != null && !userFacing.retryable;
      _incomingOffer = isFinal ? null : offer;
      state = isFinal
          ? TransferSessionState.failed(
              offer: offer,
              errorMessage: userFacing.message,
              errorTitle: userFacing.title,
              errorRecovery: userFacing.recovery,
            )
          : TransferSessionState.offerPending(offer: offer);
    }
  }

  Future<void> declineOffer() async {
    final source = ref.read(transfersServiceSourceProvider);
    final offer = state.offer ?? _incomingOffer ?? _offerFromFakeSource(source);
    state = const TransferSessionState.idle();
    _incomingOffer = null;
    try {
      await source.respondToOffer(accept: false);
    } catch (_) {
      if (offer != null) {
        _incomingOffer = offer;
        state = TransferSessionState.offerPending(offer: offer);
      }
      rethrow;
    }
  }

  Future<void> cancelTransfer() {
    final source = ref.read(transfersServiceSourceProvider);
    return source.cancelTransfer();
  }

  void dismissTransferResult() {
    state = const TransferSessionState.idle();
    _incomingOffer = null;
  }

  /// Whether an incoming [offer] should be accepted automatically: the app-wide
  /// master switch is on, the sender is a trusted (`autoAccept`) saved device,
  /// and its identity is a stable, re-matchable key. Web / ephemeral peers are
  /// excluded (their key is fresh each session, so trust can't attach to it),
  /// as are text offers (accepting text needs a Copy-vs-Save choice that only
  /// the in-app prompt can make).
  bool _shouldAutoAccept(TransferIncomingOffer offer) {
    final ep = offer.senderEndpointId;
    if (ep == null || ep.isEmpty) return false;
    if (offer.sender.web || offer.sender.ephemeral) return false;
    if (offer.isTextOffer) return false;
    // Fail closed: any error reading the settings / saved-devices providers
    // (unavailable, mid-rebuild, or unwired in a test harness) means we fall
    // back to the safe default of prompting the user rather than accepting
    // silently.
    try {
      final master = ref
          .read(settingsControllerProvider)
          .settings
          .autoAcceptTrustedDevices;
      if (!master) return false;
      return ref.read(trustedEndpointIdsProvider).contains(ep);
    } catch (_) {
      return false;
    }
  }

  TransferIncomingOffer _mapIncomingOffer(
    rust_receiver.ReceiverTransferEvent event,
  ) {
    return TransferIncomingOffer(
      sender: TransferIdentity(
        role: TransferRole.sender,
        // The current Flutter bridge does not surface endpoint IDs on transfer events yet.
        endpointId: '',
        deviceName: event.senderName,
        deviceType: _mapDeviceType(event.senderDeviceType),
        web: event.senderWeb,
        ephemeral: event.senderEphemeral,
      ),
      manifest: TransferManifest(
        items: event.files
            .map(
              (file) =>
                  TransferManifestItem(path: file.path, sizeBytes: file.size),
            )
            .toList(growable: false),
      ),
      destinationLabel: event.destinationLabel,
      saveRootLabel: event.saveRootLabel,
      statusMessage: event.statusMessage,
      bytesReceived: event.bytesReceived,
      connectionPath: ConnectionPathInfo.fromReceiver(event.connectionPath),
      senderEndpointId: event.senderEndpointId,
      inlineText: event.inlineText,
      collectionHash: event.collectionHash,
    );
  }

  TransferTransferProgress _mapProgress(
    rust_receiver.ReceiverTransferEvent event,
  ) {
    final snapshot = event.snapshot;
    return TransferTransferProgress(
      bytesTransferred: snapshot == null
          ? event.bytesReceived
          : snapshot.bytesTransferred,
      totalBytes: snapshot == null ? event.totalSizeBytes : snapshot.totalBytes,
      completedFiles: snapshot == null ? 0 : snapshot.completedFiles,
      totalFiles: snapshot == null
          ? event.itemCount.toInt()
          : snapshot.totalFiles,
      activeFileIndex: snapshot?.activeFileId,
      activeFileBytesTransferred: snapshot?.activeFileBytes,
      speedLabel: snapshot == null ? null : _formatRate(snapshot.bytesPerSec),
      etaLabel: snapshot == null ? null : _formatEta(snapshot.etaSeconds),
      connectionPath: ConnectionPathInfo.fromReceiver(event.connectionPath),
      isFinalizing:
          snapshot?.phase == rust_transfer.TransferPhaseData.finalizing,
    );
  }

  TransferTransferResult _mapResult(rust_receiver.ReceiverTransferEvent event) {
    final snapshot = event.snapshot;
    final totalBytes = snapshot == null
        ? event.totalSizeBytes
        : snapshot.totalBytes;
    final bytesTransferred = snapshot == null
        ? event.bytesReceived
        : snapshot.bytesTransferred;

    Duration? duration;
    String? avgSpeedLabel;

    if (_transferStartTime != null) {
      duration = DateTime.now().difference(_transferStartTime!);
      if (duration.inMilliseconds > 0) {
        final avgSpeed =
            (bytesTransferred.toDouble() / (duration.inMilliseconds / 1000.0))
                .round();
        avgSpeedLabel = '${formatBytes(BigInt.from(avgSpeed))}/s';
      }
    }

    return TransferTransferResult(
      bytesTransferred: bytesTransferred,
      totalBytes: totalBytes,
      completedFiles: snapshot == null
          ? event.itemCount.toInt()
          : snapshot.completedFiles,
      totalFiles: snapshot == null
          ? event.itemCount.toInt()
          : snapshot.totalFiles,
      duration: duration,
      averageSpeedLabel: avgSpeedLabel,
    );
  }

  DeviceType _mapDeviceType(String value) {
    switch (value.trim().toLowerCase()) {
      case 'phone':
        return DeviceType.phone;
      case 'laptop':
      default:
        return DeviceType.laptop;
    }
  }

  String? _formatRate(BigInt? bytesPerSec) {
    if (bytesPerSec == null) {
      return null;
    }
    return '${formatBytes(bytesPerSec)}/s';
  }

  String? _formatEta(BigInt? etaSeconds) {
    if (etaSeconds == null) {
      return null;
    }
    return formatEta(etaSeconds);
  }

  void _startKeepalive({required String senderName}) {
    _lastKeepaliveAt = DateTime.now();
    TransferKeepalive.start(
      title: 'Wisp receiving',
      body: senderName.isEmpty ? 'Incoming files' : 'from $senderName',
      keepScreenOn: ref
          .read(settingsControllerProvider)
          .settings
          .keepScreenOnDuringTransfer,
    ).ignore();
  }

  void _maybeUpdateKeepalive({
    required rust_receiver.ReceiverTransferEvent event,
  }) {
    final now = DateTime.now();
    final last = _lastKeepaliveAt;
    if (last != null && now.difference(last) < const Duration(seconds: 1)) {
      return;
    }
    _lastKeepaliveAt = now;
    final snapshot = event.snapshot;
    final transferred = snapshot?.bytesTransferred ?? event.bytesReceived;
    final total = snapshot?.totalBytes ?? event.totalSizeBytes;
    final body = total > BigInt.zero
        ? '${formatBytes(transferred)} / ${formatBytes(total)}'
        : event.senderName;
    TransferKeepalive.update(title: 'Wisp receiving', body: body).ignore();
  }

  void _stopKeepalive() {
    if (_lastKeepaliveAt == null) return;
    _lastKeepaliveAt = null;
    TransferKeepalive.stop().ignore();
  }

  TransferIncomingOffer? _offerFromFakeSource(ReceiverServiceSource source) {
    if (source is! FakeReceiverServiceSource) {
      return null;
    }

    final senderName = source.lastIncomingSenderName;
    if (senderName == null) {
      return null;
    }

    return TransferIncomingOffer(
      sender: TransferIdentity(
        role: TransferRole.sender,
        endpointId: source.lastIncomingSenderEndpointId ?? '',
        deviceName: senderName,
        deviceType: DeviceType.laptop,
      ),
      manifest: TransferManifest(
        items: (source.lastIncomingFiles ?? const [])
            .map(
              (file) =>
                  TransferManifestItem(path: file.path, sizeBytes: file.size),
            )
            .toList(growable: false),
      ),
      destinationLabel: 'Downloads',
      saveRootLabel: 'Downloads',
      statusMessage: 'Incoming offer',
      bytesReceived: source.lastIncomingBytesReceived ?? BigInt.zero,
    );
  }
}
