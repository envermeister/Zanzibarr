import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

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
  MediaDownloadTask({
    @visibleForTesting this.beforeFinalize,
    @visibleForTesting int chunkSize = _defaultChunkSize,
    @visibleForTesting this.retryDelay = const Duration(milliseconds: 250),
    @visibleForTesting this.stallTimeout = const Duration(minutes: 5),
  }) : assert(chunkSize > 0),
       _chunkSize = chunkSize;

  static const _defaultChunkSize = 8 * 1024 * 1024;
  static const _maxAttempts = 3;

  @visibleForTesting
  final Future<void> Function()? beforeFinalize;
  final int _chunkSize;
  final Duration retryDelay;
  final Duration stallTimeout;
  HttpClient? _client;
  Timer? _retryTimer;
  Completer<void>? _retryCompleter;
  bool _started = false;
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _client?.close(force: true);
    final retry = _retryCompleter;
    if (retry != null && !retry.isCompleted) retry.complete();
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
      final sink = partial.openWrite();
      try {
        while (received < total) {
          if (_cancelled) throw const MediaDownloadCancelled();
          final endExclusive = math.min(received + _chunkSize, total);
          final chunk = await _downloadChunkWithRetries(
            client: client,
            uri: uri,
            start: received,
            endExclusive: endExclusive,
            total: total,
          );
          // A chunk reaches disk only after its complete HTTP body has passed
          // the exact Range and length checks. Flush applies disk backpressure
          // before progress advances, and a partial chunk is never appended.
          sink.add(chunk);
          await sink.flush();
          received += chunk.length;
          onProgress?.call(
            MediaDownloadProgress(receivedBytes: received, totalBytes: total),
          );
        }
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
      if (_cancelled) throw const MediaDownloadCancelled();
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
      _retryTimer?.cancel();
      _retryTimer = null;
      _retryCompleter = null;
      if (!hadPrevious && await temporaryDirectory.exists()) {
        try {
          await temporaryDirectory.delete(recursive: true);
        } catch (_) {
          // Cleanup failure must not mask the actual download result.
        }
      }
    }
  }

  Future<List<int>> _downloadChunkWithRetries({
    required HttpClient client,
    required Uri uri,
    required int start,
    required int endExclusive,
    required int total,
  }) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return await _fetchChunk(
          client: client,
          uri: uri,
          start: start,
          endExclusive: endExclusive,
          total: total,
        );
      } on _RetryableChunkException {
        if (attempt >= _maxAttempts || _cancelled) {
          if (_cancelled) throw const MediaDownloadCancelled();
          rethrow;
        }
      } on SocketException {
        if (attempt >= _maxAttempts || _cancelled) {
          if (_cancelled) throw const MediaDownloadCancelled();
          rethrow;
        }
      } on TimeoutException {
        if (attempt >= _maxAttempts || _cancelled) {
          if (_cancelled) throw const MediaDownloadCancelled();
          rethrow;
        }
      }
      if (_cancelled) throw const MediaDownloadCancelled();
      await _waitForRetry();
    }
  }

  Future<List<int>> _fetchChunk({
    required HttpClient client,
    required Uri uri,
    required int start,
    required int endExclusive,
    required int total,
  }) async {
    final expectedLength = endExclusive - start;
    late final HttpClientResponse response;
    try {
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      request.headers
        ..set(HttpHeaders.rangeHeader, 'bytes=$start-${endExclusive - 1}')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity');
      httpUserAgentHeaders.forEach(request.headers.set);
      response = await request.close().timeout(stallTimeout);
    } on HttpException catch (error) {
      if (_isEarlyEof(error)) throw _RetryableChunkException(error);
      throw _ProtocolException(error.message, uri: error.uri ?? uri);
    } on SocketException catch (error) {
      throw _RetryableChunkException(error);
    } on TimeoutException catch (error) {
      throw _RetryableChunkException(error);
    }
    if (_cancelled) throw const MediaDownloadCancelled();
    if (_retryableStatuses.contains(response.statusCode)) {
      throw _RetryableChunkException(
        HttpException('temporary HTTP ${response.statusCode}', uri: uri),
      );
    }
    if (response.statusCode != HttpStatus.partialContent) {
      throw _ProtocolException(
        'unexpected HTTP ${response.statusCode}; expected 206',
        uri: uri,
      );
    }
    final contentRange = response.headers
        .value(HttpHeaders.contentRangeHeader)
        ?.toLowerCase()
        .replaceAll(' ', '');
    if (contentRange != 'bytes$start-${endExclusive - 1}/$total') {
      throw _ProtocolException('unexpected Content-Range', uri: uri);
    }
    if (response.contentLength != expectedLength) {
      throw _ProtocolException(
        'content length ${response.contentLength} does not match '
        '$expectedLength',
        uri: uri,
      );
    }

    final bytes = BytesBuilder(copy: false);
    try {
      await for (final chunk in response.timeout(stallTimeout)) {
        if (_cancelled) throw const MediaDownloadCancelled();
        if (bytes.length + chunk.length > expectedLength) {
          throw _ProtocolException('response exceeds the requested range');
        }
        bytes.add(chunk);
      }
    } on _ProtocolException {
      rethrow;
    } on HttpException catch (error) {
      if (_isEarlyEof(error)) throw _RetryableChunkException(error);
      throw _ProtocolException(error.message, uri: error.uri ?? uri);
    } on SocketException catch (error) {
      throw _RetryableChunkException(error);
    } on TimeoutException catch (error) {
      throw _RetryableChunkException(error);
    }
    if (bytes.length != expectedLength) {
      throw _RetryableChunkException(
        HttpException(
          'connection closed at byte ${start + bytes.length} while receiving '
          'range $start-${endExclusive - 1}',
          uri: uri,
        ),
      );
    }
    return bytes.takeBytes();
  }

  Future<void> _waitForRetry() async {
    if (_cancelled) throw const MediaDownloadCancelled();
    if (retryDelay <= Duration.zero) return;
    final completer = Completer<void>();
    _retryCompleter = completer;
    _retryTimer = Timer(retryDelay, () {
      if (!completer.isCompleted) completer.complete();
    });
    try {
      await completer.future;
    } finally {
      _retryTimer?.cancel();
      _retryTimer = null;
      _retryCompleter = null;
    }
    if (_cancelled) throw const MediaDownloadCancelled();
  }

  static bool _isEarlyEof(HttpException error) {
    final message = error.message.toLowerCase();
    return message.contains('connection closed while receiving data') ||
        message.contains('connection closed');
  }

  static const _retryableStatuses = {
    HttpStatus.requestTimeout,
    HttpStatus.internalServerError,
    HttpStatus.badGateway,
    HttpStatus.serviceUnavailable,
    HttpStatus.gatewayTimeout,
  };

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

class _ProtocolException extends HttpException {
  const _ProtocolException(super.message, {super.uri});
}

class _RetryableChunkException implements Exception {
  const _RetryableChunkException(this.cause);

  final Object cause;

  @override
  String toString() => cause.toString();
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
