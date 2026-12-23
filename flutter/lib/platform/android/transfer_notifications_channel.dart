import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Android-only system notifications for transfers that arrive while Wisp is
/// not on screen. No-op on every other platform.
class TransferNotifications {
  const TransferNotifications();

  static const _channel = MethodChannel(
    'dev.vigov5.wisp/transfer_notifications',
  );

  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Posts the notification for a pending offer, replacing any earlier one.
  /// [id] comes back through [onOfferAction] when Accept or Decline is tapped.
  Future<void> showOffer({
    required int id,
    required String title,
    required String body,
    required bool withActions,
  }) => _invoke('showOffer', {
    'id': id,
    'title': title,
    'body': body,
    'withActions': withActions,
  });

  Future<void> cancelOffer() => _invoke('cancelOffer');

  Future<void> showResult({required String title, required String body}) =>
      _invoke('showResult', {'title': title, 'body': body});

  /// Sets the handler for a tapped Accept / Decline.
  void onOfferAction(void Function(int id, bool accept) handler) {
    if (!isSupported) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'onOfferAction') return;
      final arguments = call.arguments as Map;
      handler(arguments['id'] as int, arguments['accept'] as bool);
    });
  }

  Future<void> _invoke(String method, [Map<String, Object?>? arguments]) async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on PlatformException catch (error) {
      debugPrint('[notifications] $method failed: $error');
    } on MissingPluginException {
      debugPrint('[notifications] $method has no platform handler');
    }
  }
}
