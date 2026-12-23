import 'dart:async';

import 'package:app/features/receive/application/state.dart';
import 'package:app/platform/rust/receiver/rust_source.dart';
import 'package:app/platform/rust/rendezvous_defaults.dart';
import 'package:app/src/rust/api/receiver.dart' as rust_receiver;
import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  rust_receiver.ReceiverTransferEvent transferEvent(String statusMessage) {
    return rust_receiver.ReceiverTransferEvent(
      phase: rust_receiver.ReceiverTransferPhase.receiving,
      senderName: 'Sender',
      senderDeviceType: 'laptop',
      senderWeb: false,
      senderEphemeral: false,
      destinationLabel: 'This Device',
      saveRootLabel: 'Downloads',
      statusMessage: statusMessage,
      itemCount: BigInt.one,
      totalSizeBytes: BigInt.from(1024),
      bytesReceived: BigInt.from(256),
      totalSizeLabel: '1 KB',
      files: const [],
    );
  }

  test('uses the shared rendezvous URL when none is provided', () async {
    final seenServerUrls = <String?>[];
    final source = RustReceiverServiceSource(
      deviceName: 'Old Device',
      downloadRoot: '/tmp/Wisp',
      pairingStreamFactory:
          ({
            serverUrl,
            required downloadRoot,
            required deviceName,
            required deviceType,
          }) {
            seenServerUrls.add(serverUrl);
            return const Stream<rust_receiver.ReceiverPairingState>.empty();
          },
      transferStreamFactory:
          ({
            serverUrl,
            required downloadRoot,
            required deviceName,
            required deviceType,
          }) {
            seenServerUrls.add(serverUrl);
            return const Stream<rust_receiver.ReceiverTransferEvent>.empty();
          },
    );

    final subscription = source.watchState().listen((_) {});
    addTearDown(subscription.cancel);

    await Future<void>.delayed(Duration.zero);

    expect(seenServerUrls, contains(defaultRendezvousUrl));
  });

  test(
    'an empty pairing event keeps the code but stops calling it Ready',
    () async {
      // The receiver saying it holds nothing, while a code is on screen, is
      // exactly the airplane-mode case: the code came from cache or from an
      // earlier session, and nothing can vouch for it now. Keeping it visible is
      // right; keeping the green badge is not.
      late StreamController<rust_receiver.ReceiverPairingState> pairing;
      final source = RustReceiverServiceSource(
        deviceName: 'Device',
        downloadRoot: '/tmp/Wisp',
        serverUrl: 'http://127.0.0.1:8787',
        pairingStreamFactory:
            ({
              serverUrl,
              required downloadRoot,
              required deviceName,
              required deviceType,
            }) {
              pairing =
                  StreamController<
                    rust_receiver.ReceiverPairingState
                  >.broadcast(sync: true);
              return pairing.stream;
            },
        transferStreamFactory:
            ({
              serverUrl,
              required downloadRoot,
              required deviceName,
              required deviceType,
            }) => const Stream<rust_receiver.ReceiverTransferEvent>.empty(),
      );

      final seen = <ReceiverServiceState>[];
      final subscription = source.watchState().listen(seen.add);
      addTearDown(() async {
        await subscription.cancel();
        await pairing.close();
      });
      await Future<void>.delayed(Duration.zero);

      pairing.add(
        const rust_receiver.ReceiverPairingState(code: 'ABC123', stale: false),
      );
      expect(source.currentState.pairingCode.isAvailable, isTrue);
      expect(source.currentState.pairingCode.isStale, isFalse);

      pairing.add(const rust_receiver.ReceiverPairingState(stale: false));

      expect(
        source.currentState.pairingCode.normalizedCode,
        'ABC123',
        reason: 'the only code the user has stays on screen',
      );
      expect(
        source.currentState.pairingCode.isStale,
        isTrue,
        reason: 'but nothing can vouch for it, so the badge must not say Ready',
      );
      expect(seen.last.pairingCode.isStale, isTrue);
    },
  );

  test('a receiver that cannot start does not keep saying Ready', () async {
    final pairing =
        StreamController<rust_receiver.ReceiverPairingState>.broadcast(
          sync: true,
        );
    final transfers =
        StreamController<rust_receiver.ReceiverTransferEvent>.broadcast(
          sync: true,
        );
    final source = RustReceiverServiceSource(
      deviceName: 'Device',
      downloadRoot: '/gone/Documents',
      serverUrl: 'http://127.0.0.1:8787',
      pairingStreamFactory:
          ({
            serverUrl,
            required downloadRoot,
            required deviceName,
            required deviceType,
          }) => pairing.stream,
      transferStreamFactory:
          ({
            serverUrl,
            required downloadRoot,
            required deviceName,
            required deviceType,
          }) => transfers.stream,
    );
    final states = source.watchState().listen((_) {});
    final events = source.watchIncomingTransfers().listen((_) {});
    addTearDown(() async {
      await states.cancel();
      await events.cancel();
      await pairing.close();
      await transfers.close();
    });
    await Future<void>.delayed(Duration.zero);
    pairing.add(
      const rust_receiver.ReceiverPairingState(code: 'ABC123', stale: false),
    );

    pairing.addError(AnyhowException('could not prepare save location'));
    expect(source.currentState.pairingCode.isStale, isTrue);

    transfers.addError(AnyhowException('could not prepare save location'));
    pairing.addError(AnyhowException('could not prepare save location'));
    expect(
      source.currentState.error?.message,
      'could not prepare save location',
    );
  });

  test(
    'updateIdentity restarts active receiver streams with new config',
    () async {
      final pairingDeviceNames = <String>[];
      final transferDeviceNames = <String>[];
      final pairingControllers =
          <StreamController<rust_receiver.ReceiverPairingState>>[];
      final transferControllers =
          <StreamController<rust_receiver.ReceiverTransferEvent>>[];

      final source = RustReceiverServiceSource(
        deviceName: 'Old Device',
        downloadRoot: '/tmp/Wisp',
        serverUrl: 'http://127.0.0.1:8787',
        pairingStreamFactory:
            ({
              serverUrl,
              required downloadRoot,
              required deviceName,
              required deviceType,
            }) {
              pairingDeviceNames.add(deviceName);
              final controller =
                  StreamController<
                    rust_receiver.ReceiverPairingState
                  >.broadcast(sync: true);
              pairingControllers.add(controller);
              return controller.stream;
            },
        transferStreamFactory:
            ({
              serverUrl,
              required downloadRoot,
              required deviceName,
              required deviceType,
            }) {
              transferDeviceNames.add(deviceName);
              final controller =
                  StreamController<
                    rust_receiver.ReceiverTransferEvent
                  >.broadcast(sync: true);
              transferControllers.add(controller);
              return controller.stream;
            },
      );

      final pairingSubscription = source.watchState().listen((_) {});
      final transferSubscription = source.watchIncomingTransfers().listen(
        (_) {},
      );
      addTearDown(() async {
        await pairingSubscription.cancel();
        await transferSubscription.cancel();
        for (final controller in pairingControllers) {
          await controller.close();
        }
        for (final controller in transferControllers) {
          await controller.close();
        }
      });

      await Future<void>.delayed(Duration.zero);

      expect(pairingDeviceNames, ['Old Device']);
      expect(transferDeviceNames, ['Old Device']);

      await source.updateIdentity(
        deviceName: 'New Device',
        downloadRoot: '/Users/maya/Downloads/Wisp',
        serverUrl: 'http://127.0.0.1:8787',
      );

      await Future<void>.delayed(Duration.zero);

      expect(pairingDeviceNames, ['Old Device', 'New Device']);
      expect(transferDeviceNames, ['Old Device', 'New Device']);
    },
  );

  test(
    'transfer events are delivered when transfer stream subscribes before pairing',
    () async {
      // Regression: previously _ensurePairingSubscription used `++_configGeneration`
      // while _ensureTransferSubscription used the current value. If the transfer
      // stream subscribed first (generation captured = 0), then the pairing stream
      // subscribed second and bumped _configGeneration to 1, every transfer event
      // would be filtered as "stale" because the closure-captured generation no
      // longer matched. The result was the receiver UI never seeing OfferPrepared
      // events. Both _ensure* helpers must use the same shared generation.
      final transferControllers =
          <StreamController<rust_receiver.ReceiverTransferEvent>>[];
      final seenStatuses = <String>[];

      final source = RustReceiverServiceSource(
        deviceName: 'Old Device',
        downloadRoot: '/tmp/Wisp',
        serverUrl: 'http://127.0.0.1:8787',
        pairingStreamFactory:
            ({
              serverUrl,
              required downloadRoot,
              required deviceName,
              required deviceType,
            }) => const Stream<rust_receiver.ReceiverPairingState>.empty(),
        transferStreamFactory:
            ({
              serverUrl,
              required downloadRoot,
              required deviceName,
              required deviceType,
            }) {
              final controller =
                  StreamController<
                    rust_receiver.ReceiverTransferEvent
                  >.broadcast(sync: true);
              transferControllers.add(controller);
              return controller.stream;
            },
      );

      // Subscribe transfer FIRST, pairing SECOND — the order that triggered the bug.
      final transferSubscription = source.watchIncomingTransfers().listen((
        event,
      ) {
        seenStatuses.add(event.statusMessage);
      });
      final pairingSubscription = source.watchState().listen((_) {});
      addTearDown(() async {
        await transferSubscription.cancel();
        await pairingSubscription.cancel();
        for (final controller in transferControllers) {
          await controller.close();
        }
      });

      await Future<void>.delayed(Duration.zero);
      expect(transferControllers, hasLength(1));

      transferControllers[0].add(transferEvent('offer-after-pairing-attached'));
      await Future<void>.delayed(Duration.zero);

      expect(seenStatuses, ['offer-after-pairing-attached']);
    },
  );

  test(
    'updateIdentity ignores stale transfer events when only transfer stream is active',
    () async {
      final transferControllers =
          <StreamController<rust_receiver.ReceiverTransferEvent>>[];
      final seenStatuses = <String>[];
      final logs = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) {
          logs.add(message);
        }
      };
      addTearDown(() {
        debugPrint = originalDebugPrint;
      });

      final source = RustReceiverServiceSource(
        deviceName: 'Old Device',
        downloadRoot: '/tmp/Wisp',
        serverUrl: 'http://127.0.0.1:8787',
        pairingStreamFactory:
            ({
              serverUrl,
              required downloadRoot,
              required deviceName,
              required deviceType,
            }) => const Stream<rust_receiver.ReceiverPairingState>.empty(),
        transferStreamFactory:
            ({
              serverUrl,
              required downloadRoot,
              required deviceName,
              required deviceType,
            }) {
              final isFirstController = transferControllers.isEmpty;
              final controller =
                  StreamController<
                    rust_receiver.ReceiverTransferEvent
                  >.broadcast(
                    sync: true,
                    onCancel: () async {
                      if (isFirstController) {
                        await Future<void>.delayed(
                          const Duration(milliseconds: 50),
                        );
                      }
                    },
                  );
              transferControllers.add(controller);
              return controller.stream;
            },
      );

      final transferSubscription = source.watchIncomingTransfers().listen((
        event,
      ) {
        seenStatuses.add(event.statusMessage);
      });
      addTearDown(() async {
        await transferSubscription.cancel();
        for (final controller in transferControllers) {
          await controller.close();
        }
      });

      await Future<void>.delayed(Duration.zero);
      expect(transferControllers, hasLength(1));

      await source.updateIdentity(
        deviceName: 'New Device',
        downloadRoot: '/Users/maya/Downloads/Wisp',
        serverUrl: 'http://127.0.0.1:8787',
      );
      await Future<void>.delayed(Duration.zero);
      expect(transferControllers, hasLength(2));
      expect(
        logs.where(
          (line) => line.contains('transfer stream generation=1 start'),
        ),
        hasLength(1),
      );

      transferControllers[0].add(transferEvent('stale-old-stream'));
      transferControllers[1].add(transferEvent('fresh-new-stream'));
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(seenStatuses, ['fresh-new-stream']);
    },
  );
}
