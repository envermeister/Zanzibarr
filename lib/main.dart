import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'app_shell.dart';
import 'player/local_video_player.dart';
import 'player/playback_tabs.dart';
import 'player/player_launcher.dart';
import 'player/player_screen.dart';
import 'settings/ui_preferences.dart';
import 'settings/web_settings_server.dart';

export 'app_shell.dart' show HomeScreen, ZanzibarrApp, ZanzibarrBootstrap;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  PlayerLauncher.register(
    ({key, required nzbPath, initialEntryKey, tabProfile, onRequestClose}) =>
        PlayerScreen(
          key: key,
          nzbPath: nzbPath,
          initialEntryKey: initialEntryKey,
          tabProfile: tabProfile,
          onRequestClose: onRequestClose,
        ),
    fileSelection: true,
    localVideoBuilder: (uri, onError) =>
        LocalVideoPlayer(uri: uri, onError: onError),
  );
  if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
    PlaybackTabsCoordinator.enable();
  }

  // Web'den ayar: ev ağında http://CIHAZ-IP:8099/?t=TOKEN adresinden
  // sunucu/indexer/TMDB/altyazı ayarları yazılır (TV'de klavye gerekmez).
  unawaited(
    WebSettingsServer.shared.start().catchError((Object error) {
      debugPrint('Web ayar sunucusu başlatılamadı: ' + error.toString());
    }),
  );

  // Developer diagnostics: open an NZB directly at startup.
  final debugNzb = Platform.environment['ZANZIBARR_DEBUG_NZB'];
  runApp(
    ZanzibarrBootstrap(
      uiPreferences: UiPreferencesController(UiPreferencesStore()),
      debugNzbPath: debugNzb?.isNotEmpty == true ? debugNzb : null,
    ),
  );
}
