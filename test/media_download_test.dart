import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zanzibarr/player/media_download.dart';

void main() {
  late Directory temporary;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('media-download-test-');
  });

  tearDown(() async {
    if (await temporary.exists()) {
      await temporary.delete(recursive: true);
    }
  });

  test('rejects a non-loopback URL before creating files', () async {
    final destination = '${temporary.path}/video.mkv';
    final task = MediaDownloadTask();

    await expectLater(
      task.download(
        streamUrl: 'https://example.com/video.mkv',
        destinationPath: destination,
        expectedSize: BigInt.from(10),
      ),
      throwsArgumentError,
    );
    expect(await File(destination).exists(), isFalse);
    expect(await temporary.list().isEmpty, isTrue);
  });

  test(
    'streams the complete decoded payload and replaces the target safely',
    () async {
      final payload = List<int>.generate(256 * 1024, (index) => index % 251);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      String? range;
      final subscription = server.listen((request) async {
        range = request.headers.value(HttpHeaders.rangeHeader);
        request.response
          ..statusCode = HttpStatus.partialContent
          ..contentLength = payload.length
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 0-${payload.length - 1}/${payload.length}',
          );
        request.response.add(payload);
        await request.response.close();
      });
      addTearDown(() async {
        await subscription.cancel();
        await server.close(force: true);
      });

      final destination = '${temporary.path}/video.mkv';
      await File(destination).writeAsString('previous content');
      final progress = <MediaDownloadProgress>[];
      await MediaDownloadTask().download(
        streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
        destinationPath: destination,
        expectedSize: BigInt.from(payload.length),
        onProgress: progress.add,
      );

      expect(range, 'bytes=0-');
      expect(await File(destination).readAsBytes(), payload);
      expect(progress, isNotEmpty);
      expect(progress.last.receivedBytes, payload.length);
      expect(progress.last.totalBytes, payload.length);
      expect(progress.last.fraction, 1.0);
      expect(await temporary.list().length, 1);
    },
  );

  test(
    'a short response removes temporary data and preserves an old target',
    () async {
      final payload = List<int>.generate(4096, (index) => index % 253);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        request.response.contentLength = payload.length + 100;
        try {
          request.response.add(payload);
          await request.response.close();
        } catch (_) {
          // The server deliberately terminates a short response.
        }
      });
      addTearDown(() async {
        await subscription.cancel();
        await server.close(force: true);
      });

      final destination = '${temporary.path}/video.mkv';
      await File(destination).writeAsString('keep me');
      await expectLater(
        MediaDownloadTask().download(
          streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
          destinationPath: destination,
          expectedSize: BigInt.from(payload.length + 100),
        ),
        throwsA(isNot(isA<MediaDownloadCancelled>())),
      );

      expect(await File(destination).readAsString(), 'keep me');
      expect(await temporary.list().length, 1);
    },
  );

  test('a mismatched Content-Range is rejected before writing', () async {
    final payload = List<int>.filled(4096, 3);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      request.response
        ..statusCode = HttpStatus.partialContent
        ..contentLength = payload.length
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 100-4195/4196');
      request.response.add(payload);
      await request.response.close();
    });
    addTearDown(() async {
      await subscription.cancel();
      await server.close(force: true);
    });

    final destination = '${temporary.path}/video.mkv';
    await expectLater(
      MediaDownloadTask().download(
        streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
        destinationPath: destination,
        expectedSize: BigInt.from(payload.length),
      ),
      throwsA(isA<HttpException>()),
    );
    expect(await File(destination).exists(), isFalse);
    expect(await temporary.list().isEmpty, isTrue);
  });

  test(
    'a recreated destination never deletes the previous-file backup',
    () async {
      final payload = List<int>.filled(4096, 4);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        request.response
          ..statusCode = HttpStatus.partialContent
          ..contentLength = payload.length
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 0-${payload.length - 1}/${payload.length}',
          );
        request.response.add(payload);
        await request.response.close();
      });
      addTearDown(() async {
        await subscription.cancel();
        await server.close(force: true);
      });

      final destination = '${temporary.path}/video.mkv';
      await File(destination).writeAsString('keep me');
      await expectLater(
        MediaDownloadTask(
          beforeFinalize: () async {
            // Simulate another process recreating the target after the old
            // file was moved into the recovery directory.
            Directory(destination).createSync();
          },
        ).download(
          streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
          destinationPath: destination,
          expectedSize: BigInt.from(payload.length),
        ),
        throwsA(isA<FileSystemException>()),
      );

      final recoveryDirectories = await temporary
          .list()
          .where(
            (entity) =>
                entity is Directory &&
                entity.path.contains('.zanzibarr-download-'),
          )
          .toList();
      expect(recoveryDirectories, hasLength(1));
      expect(
        await File(
          '${recoveryDirectories.single.path}/previous',
        ).readAsString(),
        'keep me',
      );
    },
  );

  test('a directory destination is rejected before any HTTP request', () async {
    final destination = '${temporary.path}/video.mkv';
    await Directory(destination).create();

    await expectLater(
      MediaDownloadTask().download(
        streamUrl: 'http://127.0.0.1:1/video.mkv',
        destinationPath: destination,
        expectedSize: BigInt.from(100),
      ),
      throwsArgumentError,
    );
    expect(
      await temporary.list().where((entity) {
        return entity.path.contains('.zanzibarr-download-');
      }).isEmpty,
      isTrue,
    );
  });

  test(
    'cancellation closes the request and removes the partial payload',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final firstChunkSent = Completer<void>();
      final subscription = server.listen((request) async {
        request.response.contentLength = 1024 * 1024;
        try {
          request.response.add(List<int>.filled(256 * 1024, 7));
          await request.response.flush();
          if (!firstChunkSent.isCompleted) firstChunkSent.complete();
          await Future<void>.delayed(const Duration(seconds: 30));
          await request.response.close();
        } catch (_) {
          // Cancellation closes the server side of the response as well.
        }
      });
      addTearDown(() async {
        await subscription.cancel();
        await server.close(force: true);
      });

      final destination = '${temporary.path}/video.mkv';
      final task = MediaDownloadTask();
      final download = task.download(
        streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
        destinationPath: destination,
        expectedSize: BigInt.from(1024 * 1024),
      );
      await firstChunkSent.future.timeout(const Duration(seconds: 5));
      task.cancel();

      await expectLater(download, throwsA(isA<MediaDownloadCancelled>()));
      expect(task.isCancelled, isTrue);
      expect(await File(destination).exists(), isFalse);
      expect(await temporary.list().isEmpty, isTrue);
    },
  );

  test('the save action is exposed only on desktop targets', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    for (final platform in const [
      TargetPlatform.windows,
      TargetPlatform.macOS,
      TargetPlatform.linux,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(mediaDownloadSupported, isTrue, reason: '$platform');
    }
    for (final platform in const [
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.fuchsia,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(mediaDownloadSupported, isFalse, reason: '$platform');
    }
  });

  test('formatMediaDownloadBytes uses readable decimal units', () {
    expect(formatMediaDownloadBytes(999), '999 B');
    expect(formatMediaDownloadBytes(1500), '1.5 KB');
    expect(formatMediaDownloadBytes(2500000), '2.5 MB');
    expect(formatMediaDownloadBytes(4000000000), '4.00 GB');
  });
}
