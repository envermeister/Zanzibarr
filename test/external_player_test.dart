import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zanzibarr/player/external_player.dart';

void main() {
  test('external player receives only the active loopback stream', () async {
    final targets = <(Uri, String?)>[];
    final opened = await openStreamInExternalPlayer(
      streamUrl: 'http://127.0.0.1:8123/video.mkv',
      launcher: (uri, {packageName}) async {
        targets.add((uri, packageName));
        return true;
      },
    );
    expect(opened, isTrue);
    expect(targets.single.$1.toString(), 'http://127.0.0.1:8123/video.mkv');
    expect(targets.single.$2, isNull);
  });

  test(
    'saved package is forwarded for a chooser-free targeted launch',
    () async {
      final targets = <(Uri, String?)>[];
      await openStreamInExternalPlayer(
        streamUrl: 'http://127.0.0.1:8123/video.mkv',
        packageName: 'com.example.justplayer',
        launcher: (uri, {packageName}) async {
          targets.add((uri, packageName));
          return true;
        },
      );
      expect(targets.single.$2, 'com.example.justplayer');
    },
  );

  test(
    'external player rejects LAN tokens, other hosts and non-http URLs',
    () async {
      var launches = 0;
      for (final url in [
        'http://192.168.1.20/cast/secret/video.mkv',
        'https://127.0.0.1/video.mkv',
        'file:///tmp/video.mkv',
        'not-a-url',
      ]) {
        final opened = await openStreamInExternalPlayer(
          streamUrl: url,
          launcher: (_, {packageName}) async {
            launches++;
            return true;
          },
        );
        expect(opened, isFalse);
      }
      expect(launches, 0);
      expect(
        await openStreamInExternalPlayer(
          streamUrl: null,
          launcher: (_, {packageName}) async => true,
        ),
        isFalse,
      );
    },
  );

  test(
    'installed-player discovery parses only labelled package records',
    () async {
      final apps = await listInstalledExternalPlayers(
        loader: () async => const [
          ExternalPlayerApp(
            label: 'Just Player',
            packageName: 'com.example.justplayer',
          ),
        ],
      );
      expect(apps.single.label, 'Just Player');
      expect(apps.single.packageName, 'com.example.justplayer');
    },
  );

  test(
    'Android intent validates loopback, targets packages and stays scoped',
    () {
      final source = File(
        'android/app/src/main/kotlin/com/zanzibarr/zanzibarr/MainActivity.kt',
      ).readAsStringSync();
      expect(source, contains('zanzibarr/external_player'));
      expect(source, contains('listExternalPlayers'));
      expect(source, contains('queryExternalPlayers'));
      expect(source, contains('setDataAndType(uri, "video/*")'));
      expect(source, contains('intent.setPackage(targetPackage)'));
      expect(source, contains('stillAvailable'));
      expect(
        source,
        contains('Intent.createChooser(intent, "Open video with")'),
      );
      expect(
        source,
        contains('uri.scheme != "http" || uri.host != "127.0.0.1"'),
      );

      final manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      expect(manifest, contains('android:scheme="http"'));
      expect(manifest, contains('android:mimeType="video/*"'));
      expect(
        manifest,
        isNot(contains('android.permission.QUERY_ALL_PACKAGES')),
      );
    },
  );
}
