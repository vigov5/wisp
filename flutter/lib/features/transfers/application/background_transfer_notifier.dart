import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../platform/android/transfer_notifications_channel.dart';
import 'format_utils.dart';
import 'service.dart';
import 'state.dart';

/// Turns incoming transfers into system notifications while Wisp is not on
/// screen, and answers offers from their Accept / Decline buttons.
///
/// Listens to [transfersServiceProvider] on the container instead of from a
/// widget: a background engine draws no frames, so nothing that waits for a
/// rebuild runs there.
class BackgroundTransferNotifier with WidgetsBindingObserver {
  BackgroundTransferNotifier({
    required ProviderContainer container,
    TransferNotifications notifications = const TransferNotifications(),
  }) : _container = container,
       _notifications = notifications;

  final ProviderContainer _container;
  final TransferNotifications _notifications;
  ProviderSubscription<TransferSessionState>? _subscription;

  int _lastOfferId = 0;

  /// The offer waiting for an answer, or null. Notifications can be tapped long
  /// after they were posted, so every tap is checked against this.
  int? _pendingOfferId;

  bool get _onScreen =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  void start() {
    WidgetsBinding.instance.addObserver(this);
    // A killed process can leave a notification whose id this run will reuse.
    unawaited(_notifications.cancelOffer());
    _notifications.onOfferAction(handleOfferAction);
    _subscription = _container.listen(
      transfersServiceProvider,
      _onTransferChanged,
    );
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _subscription?.close();
    _subscription = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_pendingOfferId == null) return;
    if (state == AppLifecycleState.resumed) {
      unawaited(_notifications.cancelOffer());
    } else if (state == AppLifecycleState.paused) {
      _showPendingOffer();
    }
  }

  void _onTransferChanged(
    TransferSessionState? previous,
    TransferSessionState next,
  ) {
    final wasPending = previous?.phase == TransferSessionPhase.offerPending;
    final isPending = next.phase == TransferSessionPhase.offerPending;
    if (isPending && !wasPending) {
      _pendingOfferId = ++_lastOfferId;
      if (!_onScreen) _showPendingOffer();
      return;
    }
    if (wasPending && !isPending) {
      _pendingOfferId = null;
      unawaited(_notifications.cancelOffer());
    }
    if (previous?.phase != next.phase && !_onScreen) _showResult(next);
  }

  void _showPendingOffer() {
    final id = _pendingOfferId;
    final offer = _container.read(transfersServiceProvider).offer;
    if (id == null || offer == null) return;
    final sender = offer.displaySenderName;
    unawaited(
      _notifications.showOffer(
        id: id,
        title: offer.isTextOffer
            ? '$sender is sending you text'
            : '$sender is sending you files',
        body: offer.isTextOffer
            ? 'Open Wisp to copy or save it.'
            : '${_fileCount(offer.manifest.itemCount)} · '
                  '${formatBytes(offer.manifest.totalSizeBytes)}',
        // Accepting text needs a Copy-or-Save choice only the app can offer.
        withActions: !offer.isTextOffer,
      ),
    );
  }

  void _showResult(TransferSessionState state) {
    final sender = state.offer?.displaySenderName;
    if (sender == null) return;
    switch (state.phase) {
      case TransferSessionPhase.completed:
        unawaited(
          _notifications.showResult(
            title: 'Received from $sender',
            body: _fileCount(state.offer!.manifest.itemCount),
          ),
        );
      case TransferSessionPhase.cancelled || TransferSessionPhase.failed:
        unawaited(
          _notifications.showResult(
            title: 'Transfer from $sender did not finish',
            body: state.errorMessage ?? '',
          ),
        );
      case _:
    }
  }

  void handleOfferAction(int id, bool accept) {
    if (id != _pendingOfferId) return;
    final service = _container.read(transfersServiceProvider.notifier);
    unawaited(
      (accept ? service.acceptOffer() : service.declineOffer()).catchError(
        (Object error) =>
            debugPrint('[notifications] could not answer the offer: $error'),
      ),
    );
  }

  static String _fileCount(int count) => count == 1 ? '1 file' : '$count files';
}
