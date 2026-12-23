import 'package:flutter/material.dart' show ThemeMode;
import 'package:shared_preferences/shared_preferences.dart';

import '../../../platform/rust/rendezvous_defaults.dart';
import 'state.dart';

const String _deviceNameKey = 'settings.device_name';
const String _downloadRootKey = 'settings.download_root';
const String _discoverableKey = 'settings.discoverable';
const String _serverUrlKey = 'settings.server_url';
const String _skipClipboardConfirmKey = 'settings.skip_clipboard_confirm';
const String _themeModeKey = 'settings.theme_mode';
const String _minimizeToTrayKey = 'settings.minimize_to_tray';
const String _launchAtStartupKey = 'settings.launch_at_startup';
const String _keepScreenOnKey = 'settings.keep_screen_on_transfer';
const String _autoAcceptTrustedKey = 'settings.auto_accept_trusted';
// Also read natively, by TransferKeepaliveService, to resume after a reboot.
const String _receiveInBackgroundKey = 'settings.receive_in_background';
const String _contextMenuPromptedKey = 'settings.context_menu_prompted';

class SettingsRepository {
  SettingsRepository({
    required this.prefs,
    required this.randomDeviceName,
    required this.defaultDownloadRoot,
  });

  final SharedPreferences prefs;
  final String Function() randomDeviceName;
  final String defaultDownloadRoot;

  Future<AppSettings> loadOrCreate() async {
    final existing = _readExisting();
    if (existing != null) {
      return existing;
    }

    final seeded = AppSettings(
      deviceName: randomDeviceName(),
      downloadRoot: defaultDownloadRoot,
      discoverableByDefault: true,
      discoveryServerUrl: defaultRendezvousUrl,
      skipClipboardConfirm: false,
      themeMode: ThemeMode.system,
      minimizeToTray: false,
      launchAtStartup: false,
      keepScreenOnDuringTransfer: true,
      autoAcceptTrustedDevices: true,
    );
    await save(seeded);
    return seeded;
  }

  Future<void> save(AppSettings settings) async {
    await prefs.setString(_deviceNameKey, settings.deviceName);
    await prefs.setString(_downloadRootKey, settings.downloadRoot);
    await prefs.setBool(_discoverableKey, settings.discoverableByDefault);
    if (settings.discoveryServerUrl == null ||
        settings.discoveryServerUrl!.trim().isEmpty) {
      await prefs.remove(_serverUrlKey);
    } else {
      await prefs.setString(_serverUrlKey, settings.discoveryServerUrl!.trim());
    }
    await prefs.setBool(
      _skipClipboardConfirmKey,
      settings.skipClipboardConfirm,
    );
    await prefs.setString(
      _themeModeKey,
      _themeModeToString(settings.themeMode),
    );
    await prefs.setBool(_minimizeToTrayKey, settings.minimizeToTray);
    await prefs.setBool(_launchAtStartupKey, settings.launchAtStartup);
    await prefs.setBool(_keepScreenOnKey, settings.keepScreenOnDuringTransfer);
    await prefs.setBool(
      _autoAcceptTrustedKey,
      settings.autoAcceptTrustedDevices,
    );
    await prefs.setBool(_receiveInBackgroundKey, settings.receiveInBackground);
  }

  /// Whether the one-time "add Wisp to the right-click menu?" prompt has been
  /// shown (Windows only). Tracked separately from [AppSettings] because the
  /// registry — not a stored flag — is the source of truth for the enabled
  /// state; this only prevents re-prompting on every launch.
  bool contextMenuPrompted() => prefs.getBool(_contextMenuPromptedKey) ?? false;

  Future<void> markContextMenuPrompted() =>
      prefs.setBool(_contextMenuPromptedKey, true);

  AppSettings? _readExisting() {
    if (!prefs.containsKey(_deviceNameKey) ||
        !prefs.containsKey(_downloadRootKey)) {
      return null;
    }

    return AppSettings(
      deviceName: prefs.getString(_deviceNameKey) ?? randomDeviceName(),
      downloadRoot: prefs.getString(_downloadRootKey) ?? defaultDownloadRoot,
      discoverableByDefault: prefs.getBool(_discoverableKey) ?? true,
      discoveryServerUrl:
          _normalizeUrl(prefs.getString(_serverUrlKey)) ?? defaultRendezvousUrl,
      skipClipboardConfirm: prefs.getBool(_skipClipboardConfirmKey) ?? false,
      themeMode: _themeModeFromString(prefs.getString(_themeModeKey)),
      minimizeToTray: prefs.getBool(_minimizeToTrayKey) ?? false,
      launchAtStartup: prefs.getBool(_launchAtStartupKey) ?? false,
      // Defaults true for installs that predate the key, matching a fresh
      // install: the slow-transfer trap it avoids is not opt-in behaviour.
      keepScreenOnDuringTransfer: prefs.getBool(_keepScreenOnKey) ?? true,
      // Defaults true for installs predating the key — the switch disables an
      // already opt-in-per-device behaviour, so an absent key means "not
      // disabled". No trusted devices exist on such installs anyway.
      autoAcceptTrustedDevices: prefs.getBool(_autoAcceptTrustedKey) ?? true,
      receiveInBackground: prefs.getBool(_receiveInBackgroundKey) ?? false,
    );
  }
}

String? _normalizeUrl(String? value) {
  final trimmed = value?.trim() ?? '';
  return trimmed.isEmpty ? null : trimmed;
}

String _themeModeToString(ThemeMode mode) {
  switch (mode) {
    case ThemeMode.light:
      return 'light';
    case ThemeMode.dark:
      return 'dark';
    case ThemeMode.system:
      return 'system';
  }
}

/// Maps the persisted string back to a [ThemeMode]. Unknown/absent values fall
/// back to [ThemeMode.system] so an older install (no stored key) follows the OS.
ThemeMode _themeModeFromString(String? value) {
  switch (value) {
    case 'light':
      return ThemeMode.light;
    case 'dark':
      return ThemeMode.dark;
    default:
      return ThemeMode.system;
  }
}
