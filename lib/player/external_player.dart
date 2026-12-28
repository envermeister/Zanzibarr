import 'package:flutter/services.dart';

const _channel = MethodChannel('zanzibarr/external_player');

/// Android application capable of handling an HTTP `video/*` intent.
class ExternalPlayerApp {
  const ExternalPlayerApp({required this.label, required this.packageName});

  final String label;
  final String packageName;
}

typedef ExternalPlayerLauncher =
    Future<bool> Function(Uri uri, {String? packageName});
typedef ExternalPlayerListLoader = Future<List<ExternalPlayerApp>> Function();

Future<bool> _launchExternalPlayer(Uri uri, {String? packageName}) async =>
    await _channel.invokeMethod<bool>('openExternalPlayer', {
      'url': uri.toString(),
      if (packageName != null && packageName.isNotEmpty)
        'packageName': packageName,
    }) ??
    false;

Future<List<ExternalPlayerApp>> _loadExternalPlayers() async {
  final result = await _channel.invokeListMethod<Map<dynamic, dynamic>>(
    'listExternalPlayers',
  );
  if (result == null) return const [];
  return [
    for (final item in result)
      if (item['label'] is String && item['packageName'] is String)
        ExternalPlayerApp(
          label: item['label'] as String,
          packageName: item['packageName'] as String,
        ),
  ];
}

/// Lists only Android apps that currently accept HTTP `video/*` intents. No
/// package names are persisted by this call; the user chooses in Settings.
Future<List<ExternalPlayerApp>> listInstalledExternalPlayers({
  ExternalPlayerListLoader loader = _loadExternalPlayers,
}) => loader();

/// Hands only the active unauthenticated loopback stream to Android's native
/// video-player resolver. LAN/cast tokens and arbitrary URLs are rejected.
///
/// When [packageName] is supplied, Android targets that app directly after
/// revalidating that it still handles `video/*`; no chooser is shown. Empty or
/// null package names preserve the chooser behavior.
Future<bool> openStreamInExternalPlayer({
  required String? streamUrl,
  String? packageName,
  ExternalPlayerLauncher? launcher,
}) async {
  if (streamUrl == null) return false;
  final uri = Uri.tryParse(streamUrl);
  if (uri == null || uri.scheme != 'http' || uri.host != '127.0.0.1') {
    return false;
  }
  final opened = await (launcher ?? _launchExternalPlayer)(
    uri,
    packageName: packageName,
  );
  if (!opened) throw StateError('external player launch returned false');
  return true;
}
