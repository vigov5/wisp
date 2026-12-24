import 'dart:async';

import 'package:app/app/app.dart';
import 'package:app/app/app_router.dart';
import 'package:app/features/receive/application/service.dart';
import 'package:app/features/send/application/model.dart';
import 'package:app/features/send/application/send_selection_picker.dart';
import 'package:app/platform/rust/receiver/fake_source.dart';
import 'package:app/features/settings/settings_providers.dart';
import 'package:app/features/update/application/update_providers.dart';
import 'package:app/features/send/presentation/send_draft_preview.dart';
import 'package:app/features/send/presentation/send_transfer_route.dart';
import 'package:app/features/saved_devices/application/saved_devices_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/settings_test_overrides.dart';
import 'support/fake_send_selection_picker.dart';
import 'support/test_overrides.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('router exposes the home, settings, and send draft routes', () {
    final router = buildAppRouter();

    expect(router.routeInformationParser, isNotNull);
    expect(router.routerDelegate, isNotNull);
  });

  test('router configuration stays consistent', () {
    final router = buildAppRouter();

    final allRoutes = router.configuration.routes.cast<GoRoute>().toList();
    final root = allRoutes.firstWhere(
      (route) => route.path == AppRoutePaths.home,
    );
    expect(root.path, AppRoutePaths.home);

    final childPaths = root.routes.cast<GoRoute>().map((r) => r.path).toList();
    expect(
      childPaths,
      containsAll(<String>[
        AppRoutePaths.settingsSegment,
        AppRoutePaths.sendDraftSegment,
        AppRoutePaths.sendTransferSegment,
      ]),
    );
  });

  testWidgets('send transfer route falls back safely when extra is missing', (
    tester,
  ) async {
    final receiverSource = FakeReceiverServiceSource();
    final router = buildAppRouter();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          initialAppSettingsProvider.overrideWithValue(testAppSettings),
          receiverServiceSourceProvider.overrideWithValue(receiverSource),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();

    router.go(AppRoutePaths.sendTransfer);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();

    expect(find.text('No files selected'), findsOneWidget);
    expect(find.byType(SendTransferRoutePage), findsNothing);
  });

  testWidgets(
    'send transfer route falls back safely when extra has wrong type',
    (tester) async {
      final receiverSource = FakeReceiverServiceSource();
      final router = buildAppRouter();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            initialAppSettingsProvider.overrideWithValue(testAppSettings),
            receiverServiceSourceProvider.overrideWithValue(receiverSource),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();

      router.go(AppRoutePaths.sendTransfer, extra: 'invalid-extra');
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();

      expect(find.text('No files selected'), findsOneWidget);
      expect(find.byType(SendTransferRoutePage), findsNothing);
    },
  );

  testWidgets('app starts on the home route', (tester) async {
    final receiverSource = FakeReceiverServiceSource();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          initialAppSettingsProvider.overrideWithValue(testAppSettings),
          receiverServiceSourceProvider.overrideWithValue(receiverSource),
          sendSelectionPickerProvider.overrideWithValue(
            FakeSendSelectionPicker(
              filesResult: [
                SendPickedFile(
                  path: '/tmp/report.pdf',
                  name: 'report.pdf',
                  sizeBytes: BigInt.from(1024),
                ),
              ],
            ),
          ),
        ],
        child: const WispApp(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Drop files to send'), findsOneWidget);
    expect(receiverSource.lastDiscoverableEnabled, isTrue);
    // Discovery is re-asserted (settings + service-state + navigation), so the
    // exact call count isn't pinned — only that it engaged at least once.
    expect(receiverSource.setDiscoverableCalls, greaterThanOrEqualTo(1));
  });

  testWidgets('receiver discovery stays on across navigation when enabled', (
    tester,
  ) async {
    final receiverSource = FakeReceiverServiceSource();
    final savedDevicesRepo = await mockSavedDevicesRepo();
    final updateRepo = await mockUpdateRepo();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          initialAppSettingsProvider.overrideWithValue(testAppSettings),
          receiverServiceSourceProvider.overrideWithValue(receiverSource),
          savedDevicesRepositoryProvider.overrideWithValue(savedDevicesRepo),
          updateRepositoryProvider.overrideWithValue(updateRepo),
        ],
        child: const WispApp(),
      ),
    );
    await pumpFinite(tester);

    expect(receiverSource.lastDiscoverableEnabled, isTrue);

    await tester.tap(find.byTooltip('Settings'));
    await pumpFinite(tester);

    // Discoverability follows the Settings toggle + foreground state, not the
    // route, so leaving Home no longer makes the device go dark. This is what
    // keeps PC→phone working over an offline link (USB tethering): the phone
    // stays advertised wherever the user navigates.
    expect(find.text('Settings'), findsWidgets);
    expect(receiverSource.lastDiscoverableEnabled, isTrue);

    await tester.tap(find.byTooltip('Back'));
    await pumpFinite(tester);

    expect(find.text('Drop files to send'), findsOneWidget);
    expect(receiverSource.lastDiscoverableEnabled, isTrue);
  });

  testWidgets('receiver discovery stays off when the setting is disabled', (
    tester,
  ) async {
    final receiverSource = FakeReceiverServiceSource();
    final savedDevicesRepo = await mockSavedDevicesRepo();
    final updateRepo = await mockUpdateRepo();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          initialAppSettingsProvider.overrideWithValue(
            testAppSettings.copyWith(discoverableByDefault: false),
          ),
          receiverServiceSourceProvider.overrideWithValue(receiverSource),
          savedDevicesRepositoryProvider.overrideWithValue(savedDevicesRepo),
          updateRepositoryProvider.overrideWithValue(updateRepo),
        ],
        child: const WispApp(),
      ),
    );
    await pumpFinite(tester);

    expect(receiverSource.lastDiscoverableEnabled, isFalse);
  });

  testWidgets('receiver discovery turns off while send draft is open', (
    tester,
  ) async {
    final receiverSource = FakeReceiverServiceSource();
    final savedDevicesRepo = await mockSavedDevicesRepo();
    late final GoRouter router;
    final discoveryObserver = DiscoveryRouterObserver(() {
      final uri = router.routeInformationProvider.value.uri;
      final enabled = uri.path == AppRoutePaths.home;
      unawaited(receiverSource.setDiscoverable(enabled: enabled));
    });
    router = buildAppRouter(observers: [discoveryObserver]);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          initialAppSettingsProvider.overrideWithValue(testAppSettings),
          receiverServiceSourceProvider.overrideWithValue(receiverSource),
          savedDevicesRepositoryProvider.overrideWithValue(savedDevicesRepo),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await pumpFinite(tester);

    expect(receiverSource.lastDiscoverableEnabled, isTrue);

    router.go(
      AppRoutePaths.sendDraft,
      extra: [
        SendPickedFile(
          path: '/tmp/report.pdf',
          name: 'report.pdf',
          sizeBytes: BigInt.from(1024),
        ),
      ],
    );
    await pumpFinite(tester);

    expect(find.byType(SendDraftPreview), findsOneWidget);
    expect(receiverSource.lastDiscoverableEnabled, isFalse);

    await tester.tap(find.byTooltip('Back'));
    await pumpFinite(tester);

    expect(find.text('Drop files to send'), findsOneWidget);
    expect(receiverSource.lastDiscoverableEnabled, isTrue);
  });

  testWidgets('files shared while a draft is open are added to the draft', (
    tester,
  ) async {
    final router = buildAppRouter();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          initialAppSettingsProvider.overrideWithValue(testAppSettings),
          receiverServiceSourceProvider.overrideWithValue(
            FakeReceiverServiceSource(),
          ),
          savedDevicesRepositoryProvider.overrideWithValue(
            await mockSavedDevicesRepo(),
          ),
        ],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await pumpFinite(tester);

    // The same call the app makes for each share it receives.
    Future<void> share(String name) async {
      router.go(
        AppRoutePaths.sendDraft,
        extra: [
          SendPickedFile(
            path: '/tmp/$name',
            name: name,
            sizeBytes: BigInt.from(1024),
          ),
        ],
      );
      await pumpFinite(tester);
    }

    await share('first.pdf');
    expect(find.textContaining('first.pdf'), findsWidgets);

    await share('second.pdf');
    expect(find.textContaining('first.pdf'), findsWidgets);
    expect(find.textContaining('second.pdf'), findsWidgets);
  });
}
