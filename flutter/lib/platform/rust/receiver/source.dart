import '../../../features/receive/application/state.dart';
import '../../../features/transfers/application/state.dart';
import '../../../src/rust/api/receiver.dart' as rust_receiver;

abstract class ReceiverServiceSource {
  ReceiverServiceState get currentState;

  Stream<ReceiverServiceState> watchState();

  Stream<rust_receiver.ReceiverTransferEvent> watchIncomingTransfers();

  Future<void> setup({String? serverUrl});

  Future<void> ensureRegistered({String? serverUrl});

  /// Runs the confirm-or-rotate poll against the discovery server now rather
  /// than waiting for the receiver's next maintenance tick.
  ///
  /// Unlike [ensureRegistered], which mints a fresh code every time, this
  /// keeps a code the server still vouches for — so it is safe to call
  /// automatically, without invalidating a code the user already shared.
  /// Never throws: callers are automatic triggers, not user actions.
  Future<void> pollRegistration();

  Future<void> updateIdentity({
    required String deviceName,
    required String downloadRoot,
    String? serverUrl,
  });

  Future<void> setDiscoverable({required bool enabled});

  /// Accepts or declines the pending offer.
  ///
  /// [transferPaths] is the offer's file list. Android uses it to create each
  /// destination before the transfer starts, so the bytes land in their final
  /// home rather than being staged and copied; other platforms ignore it.
  ///
  /// Creating those destinations can take seconds. [isWithdrawn] is asked
  /// afterwards, because the receiver core accepts whichever offer is pending
  /// by then: if the sender has left, that may be somebody else's.
  Future<void> respondToOffer({
    required bool accept,
    List<String> transferPaths = const [],
    String? collectionHash,
    bool Function()? isWithdrawn,
  });

  /// Saves received inline text as a `.txt` to the user-visible destination and
  /// returns the saved name + folder. On desktop the Rust download root is
  /// already the real folder; on Android the text is written to the receive
  /// cache then exported to the chosen SAF folder / Downloads via MediaStore —
  /// mirroring how files land after a transfer, so text doesn't get stranded in
  /// the cache.
  Future<SavedTextLocation> saveInlineText({
    required String suggestedName,
    required String contents,
  });

  Future<void> cancelTransfer();

  Future<List<NearbyReceiver>> scanNearby({required Duration timeout});

  Future<void> shutdown();
}
