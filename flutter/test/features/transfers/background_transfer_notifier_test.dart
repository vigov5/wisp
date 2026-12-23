import 'package:app/features/saved_devices/application/saved_devices_controller.dart';
import 'package:app/features/saved_devices/application/saved_devices_repository.dart';
import 'package:app/features/settings/application/state.dart';
import 'package:app/features/settings/settings_providers.dart';
import 'package:app/features/transfers/application/background_transfer_notifier.dart';
import 'package:app/features/transfers/feature.dart';
import 'package:app/platform/android/transfer_notifications_channel.dart';
import 'package:app/platform/rust/receiver/fake_source.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeNotifications extends TransferNotifications {
  final offers = <({int id, String title, String body, bool withActions})>[];
  final results = <({String title, String body})>[];
  bool offerVisible = false;
  int cancelCalls = 0;

  @override
  Future<void> showOffer({
    required int id,
    required String title,
    required String body,
    required bool withActions,
  }) async {
    offers.add((id: id, title: title, body: body, withActions: withActions));
    offerVisible = true;
  }

  @override
  Future<void> cancelOffer() async {
    offerVisible = false;
    cancelCalls++;
  }

  @override
  Future<void> showResult({required String title, required String body}) async {
    results.add((title: title, body: body));
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  late FakeReceiverServiceSource source;
  late ProviderContainer container;
  late _FakeNotifications notifications;
  late BackgroundTransferNotifier notifier;

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  void setLifecycle(AppLifecycleState state) =>
      binding.handleAppLifecycleStateChanged(state);

  Future<void> start({bool trusted = false}) async {
    SharedPreferences.setMockInitialValues({});
    final repo = SavedDevicesRepository(
      prefs: await SharedPreferences.getInstance(),
    );
    if (trusted) {
      await repo.recordTransfer(
        endpointId: 'maya-key',
        label: 'Maya',
        deviceType: 'laptop',
        bytesTransferred: BigInt.one,
      );
      await repo.setAutoAccept('maya-key', true);
    }
    source = FakeReceiverServiceSource();
    container = ProviderContainer(
      overrides: [
        transfersServiceSourceProvider.overrideWithValue(source),
        savedDevicesRepositoryProvider.overrideWithValue(repo),
        initialAppSettingsProvider.overrideWithValue(
          const AppSettings(
            deviceName: 'Phone',
            downloadRoot: '/tmp',
            discoverableByDefault: true,
            discoveryServerUrl: null,
          ),
        ),
      ],
    );
    notifications = _FakeNotifications();
    notifier = BackgroundTransferNotifier(
      container: container,
      notifications: notifications,
    )..start();
    addTearDown(() {
      notifier.dispose();
      container.dispose();
      setLifecycle(AppLifecycleState.resumed);
    });
    setLifecycle(AppLifecycleState.paused);
  }

  test('an offer in the background asks with Accept and Decline', () async {
    await start();

    source.emitIncomingOffer(senderName: 'Maya');
    await settle();

    expect(notifications.offers, hasLength(1));
    expect(notifications.offers.single.title, contains('Maya'));
    expect(notifications.offers.single.body, contains('2 files'));
    expect(notifications.offers.single.withActions, isTrue);
  });

  test('an offer on screen posts nothing until the user leaves', () async {
    await start();
    setLifecycle(AppLifecycleState.resumed);

    source.emitIncomingOffer(senderName: 'Maya');
    await settle();
    expect(notifications.offers, isEmpty);

    setLifecycle(AppLifecycleState.paused);
    await settle();
    expect(notifications.offers, hasLength(1));

    setLifecycle(AppLifecycleState.resumed);
    await settle();
    expect(notifications.offerVisible, isFalse);
  });

  test('a repeated offer event does not alert again', () async {
    await start();

    source.emitIncomingOffer(senderName: 'Maya');
    await settle();
    source.emitIncomingOffer(senderName: 'Maya');
    await settle();

    expect(notifications.offers, hasLength(1));
  });

  test('Accept answers the offer and clears the notification', () async {
    await start();
    source.emitIncomingOffer(senderName: 'Maya');
    await settle();

    notifier.handleOfferAction(notifications.offers.single.id, true);
    await settle();

    expect(source.lastRespondToOfferAccept, isTrue);
    expect(notifications.offerVisible, isFalse);
  });

  test('a notification left by a killed process is taken down', () async {
    await start();

    expect(notifications.cancelCalls, 1);
  });

  test('Decline answers the offer', () async {
    await start();
    source.emitIncomingOffer(senderName: 'Maya');
    await settle();

    notifier.handleOfferAction(notifications.offers.single.id, false);
    await settle();

    expect(source.lastRespondToOfferAccept, isFalse);
  });

  test('a tap on an old notification cannot answer a newer offer', () async {
    await start();
    source.emitIncomingOffer(senderName: 'Maya');
    await settle();
    source.emitCancelledTransfer(senderName: 'Maya');
    await settle();
    source.emitConnecting(senderName: 'Stranger');
    source.emitIncomingOffer(senderName: 'Stranger');
    await settle();
    expect(notifications.offers, hasLength(2));

    notifier.handleOfferAction(notifications.offers.first.id, true);
    await settle();

    expect(source.respondToOfferCalls, 0);
  });

  test('a trusted device is received without asking', () async {
    await start(trusted: true);

    source.emitConnecting(senderName: 'Maya', senderEndpointId: 'maya-key');
    source.emitIncomingOffer(senderName: 'Maya', senderEndpointId: 'maya-key');
    await settle();

    expect(source.lastRespondToOfferAccept, isTrue);
    expect(notifications.offers, isEmpty);

    source.emitCompletedTransfer(
      senderName: 'Maya',
      senderEndpointId: 'maya-key',
    );
    await Future<void>.delayed(const Duration(milliseconds: 1100));

    expect(notifications.results, hasLength(1));
    expect(notifications.results.single.title, contains('Maya'));
  });

  test('a second offer alerts with the first result still on screen', () async {
    await start();
    source.emitIncomingOffer(senderName: 'Maya');
    await settle();
    notifier.handleOfferAction(notifications.offers.single.id, true);
    await settle();
    source.emitCompletedTransfer(senderName: 'Maya');
    await Future<void>.delayed(const Duration(milliseconds: 1100));

    source.emitConnecting(senderName: 'Noor');
    source.emitIncomingOffer(senderName: 'Noor');
    await settle();

    expect(notifications.offers, hasLength(2));
  });
}
