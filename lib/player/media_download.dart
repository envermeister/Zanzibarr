import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../settings/http_user_agent.dart';

/// The native save dialog and direct file writes used by the desktop player.
/// Android/iOS need a platform storage flow and are deliberately not shown as
/// supported by this implementation.
bool get mediaDownloadSupported =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.linux);

@immutable
class MediaDownloadProgress {
  const MediaDownloadProgress({
    required this.receivedBytes,
    required this.totalBytes,
  });

  final int receivedBytes;
  final int totalBytes;

  double? get fraction =>
      totalBytes <= 0 ? null : (receivedBytes / totalBytes).clamp(0.0, 1.0);
}

class MediaDownloadCancelled implements Exception {
  const MediaDownloadCancelled();

  @override
  String toString() => 'media download canceled';
}

/// Streams the decoded video from the active engine session to a local file.
/// This is an explicit full-download action, separate from lazy playback.
class MediaDownloadTask {
  MediaDownloadTask({@visibleForTesting this.beforeFinalize});

  @visibleForTesting
  final Future<void> Function()? beforeFinalize;
  HttpClient? _client;
  bool _started = false;
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    _client?.close(force: true);
  }

  Future<void> download({
    required String streamUrl,
    required String destinationPath,
    required BigInt expectedSize,
    ValueChanged<MediaDownloadProgress>? onProgress,
  }) async {
    if (_started) throw StateError('download task already started');
    _started = true;
    if (_cancelled) throw const MediaDownloadCancelled();
    final uri = _loopbackUri(streamUrl);
    final total = _checkedSize(expectedSize);
    final target = File(destinationPath);
    final targetType = (await target.stat()).type;
    if (targetType != FileSystemEntityType.notFound &&
        targetType != FileSystemEntityType.file) {
      throw ArgumentError('destination must be a regular file');
    }
    final temporaryDirectory = await target.parent.createTemp(
      '.zanzibarr-download-',
    );
    final partial = File('${temporaryDirectory.path}/payload.part');
    final previous = File('${temporaryDirectory.path}/previous');
    var received = 0;
    var hadPrevious = false;
    try {
      if (_cancelled) throw const MediaDownloadCancelled();
      final client = HttpClient()..autoUncompress = false;
      _client = client;
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      request.headers
        ..set(HttpHeaders.rangeHeader, 'bytes=0-')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity');
      httpUserAgentHeaders.forEach(request.headers.set);
      final response = await request.close();
      if (_cancelled) throw const MediaDownloadCancelled();
      if (response.statusCode != HttpStatus.ok &&
          response.statusCode != HttpStatus.partialContent) {
        throw HttpException('unexpected HTTP ${response.statusCode}', uri: uri);
      }
      if (response.statusCode == HttpStatus.partialContent) {
        final contentRange = response.headers
            .value(HttpHeaders.contentRangeHeader)
            ?.toLowerCase()
            .replaceAll(' ', '');
        if (contentRange != 'bytes0-${total - 1}/$total') {
          throw HttpException('unexpected Content-Range', uri: uri);
        }
      }
      if (response.contentLength != total) {
        throw HttpException(
          'content length ${response.contentLength} does not match $total',
          uri: uri,
        );
      }
      final sink = partial.openWrite();
      try {
        await for (final chunk in response) {
          if (_cancelled) throw const MediaDownloadCancelled();
          sink.add(chunk);
          received += chunk.length.toInt();
          onProgress?.call(
            MediaDownloadProgress(receivedBytes: received, totalBytes: total),
          );
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (_cancelled) throw const MediaDownloadCancelled();
      if (received != total || await partial.length() != total) {
        throw HttpException(
          'downloaded $received of $total bytes; target was not replaced',
          uri: uri,
        );
      }

      // Keep an existing destination recoverable until the completed download
      // has been moved into place. Everything remains on the same filesystem.
      if (await target.exists()) {
        await target.rename(previous.path);
        hadPrevious = true;
      }
      await beforeFinalize?.call();
      await partial.rename(target.path);
      // The completed target is now committed. A backup left behind by a best-
      // effort cleanup is harmless; it must never turn into a false failure.
      hadPrevious = false;
    } catch (error) {
      if (hadPrevious && !await target.exists() && await previous.exists()) {
        try {
          await previous.rename(target.path);
          hadPrevious = false;
        } catch (_) {
          // Keep the temporary directory and its previous file for recovery.
        }
      }
      if (error is MediaDownloadCancelled || _cancelled) {
        throw const MediaDownloadCancelled();
      }
      rethrow;
    } finally {
      _client?.close(force: true);
      _client = null;
      if (!hadPrevious && await temporaryDirectory.exists()) {
        try {
          await temporaryDirectory.delete(recursive: true);
        } catch (_) {
          // Cleanup failure must not mask the actual download result.
        }
      }
    }
  }

  static Uri _loopbackUri(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        uri.port <= 0 ||
        uri.userInfo.isNotEmpty) {
      throw ArgumentError('only the active 127.0.0.1 stream can be downloaded');
    }
    return uri;
  }

  static int _checkedSize(BigInt value) {
    final maximum = BigInt.from(0x7fffffffffffffff);
    if (value <= BigInt.zero || value > maximum) {
      throw ArgumentError('invalid media size');
    }
    return value.toInt();
  }
}

String formatMediaDownloadBytes(int bytes) {
  if (bytes >= 1000000000) {
    return '${(bytes / 1000000000).toStringAsFixed(2)} GB';
  }
  if (bytes >= 1000000) {
    return '${(bytes / 1000000).toStringAsFixed(1)} MB';
  }
  if (bytes >= 1000) {
    return '${(bytes / 1000).toStringAsFixed(1)} KB';
  }
  return '$bytes B';
}
