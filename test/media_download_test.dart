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

      expect(range, 'bytes=0-${payload.length - 1}');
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
      var attempts = 0;
      final subscription = server.listen((request) async {
        attempts++;
        request.response
          ..statusCode = HttpStatus.partialContent
          ..contentLength = payload.length + 100
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 0-${payload.length + 99}/${payload.length + 100}',
          );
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

      expect(attempts, 3);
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
        request.response
          ..statusCode = HttpStatus.partialContent
          ..contentLength = 1024 * 1024
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 0-1048575/1048576',
          );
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

  test(
    'retries only the interrupted bounded range and commits exact bytes',
    () async {
      final payload = List<int>.generate(160, (index) => index % 241);
      final ranges = <String>[];
      var failedSecondRange = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        final range = request.headers.value(HttpHeaders.rangeHeader)!;
        ranges.add(range);
        final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!);
        final body = payload.sublist(start, end + 1);
        request.response
          ..statusCode = HttpStatus.partialContent
          ..contentLength = body.length
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${payload.length}',
          );
        if (start == 64 && !failedSecondRange) {
          failedSecondRange = true;
          request.response.add(body.take(20).toList());
        } else {
          request.response.add(body);
        }
        try {
          await request.response.close();
        } catch (_) {}
      });
      addTearDown(() async {
        await subscription.cancel();
        await server.close(force: true);
      });

      final destination = '${temporary.path}/video.mkv';
      final progress = <int>[];
      await MediaDownloadTask(
        chunkSize: 64,
        retryDelay: Duration.zero,
      ).download(
        streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
        destinationPath: destination,
        expectedSize: BigInt.from(payload.length),
        onProgress: (value) => progress.add(value.receivedBytes),
      );

      expect(ranges, [
        'bytes=0-63',
        'bytes=64-127',
        'bytes=64-127',
        'bytes=128-159',
      ]);
      expect(progress, [64, 128, 160]);
      expect(await File(destination).readAsBytes(), payload);
    },
  );

  test(
    'an HTTP 200 response during resume is fatal and is not retried',
    () async {
      final payload = List<int>.generate(128, (index) => index % 239);
      var attempts = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        attempts++;
        final range = request.headers.value(HttpHeaders.rangeHeader)!;
        final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!);
        request.response.statusCode = attempts == 1
            ? HttpStatus.partialContent
            : HttpStatus.ok;
        request.response.contentLength = end - start + 1;
        if (attempts == 1) {
          request.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${payload.length}',
          );
        }
        request.response.add(payload.sublist(start, end + 1));
        await request.response.close();
      });
      addTearDown(() async {
        await subscription.cancel();
        await server.close(force: true);
      });

      final destination = '${temporary.path}/video.mkv';
      await File(destination).writeAsString('keep me');
      await expectLater(
        MediaDownloadTask(chunkSize: 64, retryDelay: Duration.zero).download(
          streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
          destinationPath: destination,
          expectedSize: BigInt.from(payload.length),
        ),
        throwsA(isA<HttpException>()),
      );
      expect(attempts, 2);
      expect(await File(destination).readAsString(), 'keep me');
    },
  );

  test('a changed total during resume is fatal and is not retried', () async {
    final payload = List<int>.generate(128, (index) => index % 233);
    var attempts = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      attempts++;
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      final body = payload.sublist(start, end + 1);
      request.response
        ..statusCode = HttpStatus.partialContent
        ..contentLength = body.length
        ..headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${attempts == 1 ? payload.length : 999}',
        );
      request.response.add(body);
      await request.response.close();
    });
    addTearDown(() async {
      await subscription.cancel();
      await server.close(force: true);
    });

    final destination = '${temporary.path}/video.mkv';
    await File(destination).writeAsString('keep me');
    await expectLater(
      MediaDownloadTask(chunkSize: 64, retryDelay: Duration.zero).download(
        streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
        destinationPath: destination,
        expectedSize: BigInt.from(payload.length),
      ),
      throwsA(isA<HttpException>()),
    );
    expect(attempts, 2);
    expect(await File(destination).readAsString(), 'keep me');
  });

  test('a mismatched Content-Length during resume is fatal', () async {
    final payload = List<int>.generate(128, (index) => index % 229);
    var attempts = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      attempts++;
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      final body = payload.sublist(start, end + 1);
      request.response
        ..statusCode = HttpStatus.partialContent
        ..contentLength = body.length + (attempts == 1 ? 0 : 1)
        ..headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${payload.length}',
        );
      request.response.add(body);
      try {
        await request.response.close();
      } catch (_) {}
    });
    addTearDown(() async {
      await subscription.cancel();
      await server.close(force: true);
    });

    final destination = '${temporary.path}/video.mkv';
    await File(destination).writeAsString('keep me');
    await expectLater(
      MediaDownloadTask(chunkSize: 64, retryDelay: Duration.zero).download(
        streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
        destinationPath: destination,
        expectedSize: BigInt.from(payload.length),
      ),
      throwsA(isA<HttpException>()),
    );
    expect(attempts, 2);
    expect(await File(destination).readAsString(), 'keep me');
  });

  test('cancellation during retry backoff prevents another request', () async {
    final payload = List<int>.generate(128, (index) => index % 227);
    var attempts = 0;
    final firstRequest = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      attempts++;
      if (!firstRequest.isCompleted) firstRequest.complete();
      request.response
        ..statusCode = HttpStatus.partialContent
        ..contentLength = 64
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-63/128');
      request.response.add(payload.take(10).toList());
      try {
        await request.response.close();
      } catch (_) {}
    });
    addTearDown(() async {
      await subscription.cancel();
      await server.close(force: true);
    });

    final task = MediaDownloadTask(
      chunkSize: 64,
      retryDelay: const Duration(seconds: 30),
    );
    final destination = '${temporary.path}/video.mkv';
    final download = task.download(
      streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
      destinationPath: destination,
      expectedSize: BigInt.from(payload.length),
    );
    await firstRequest.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    task.cancel();
    task.cancel();

    await expectLater(download, throwsA(isA<MediaDownloadCancelled>()));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(attempts, 1);
    expect(await File(destination).exists(), isFalse);
  });

  test('cancellation in beforeFinalize restores the previous target', () async {
    final payload = List<int>.generate(64, (index) => index % 223);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      request.response
        ..statusCode = HttpStatus.partialContent
        ..contentLength = payload.length
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-63/64');
      request.response.add(payload);
      await request.response.close();
    });
    addTearDown(() async {
      await subscription.cancel();
      await server.close(force: true);
    });

    late MediaDownloadTask task;
    final destination = '${temporary.path}/video.mkv';
    await File(destination).writeAsString('keep me');
    task = MediaDownloadTask(
      chunkSize: 64,
      beforeFinalize: () async => task.cancel(),
    );
    await expectLater(
      task.download(
        streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
        destinationPath: destination,
        expectedSize: BigInt.from(payload.length),
      ),
      throwsA(isA<MediaDownloadCancelled>()),
    );
    expect(await File(destination).readAsString(), 'keep me');
    expect(await temporary.list().length, 1);
  });

  test(
    'a stalled chunk retries while slow progress can still succeed',
    () async {
      final payload = List<int>.generate(64, (index) => index % 211);
      var attempts = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        attempts++;
        request.response
          ..statusCode = HttpStatus.partialContent
          ..contentLength = payload.length
          ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-63/64');
        if (attempts == 1) {
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
        try {
          request.response.add(payload.take(32).toList());
          await request.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 20));
          request.response.add(payload.skip(32).toList());
          await request.response.close();
        } catch (_) {}
      });
      addTearDown(() async {
        await subscription.cancel();
        await server.close(force: true);
      });

      final destination = '${temporary.path}/video.mkv';
      await MediaDownloadTask(
        chunkSize: 64,
        retryDelay: Duration.zero,
        stallTimeout: const Duration(milliseconds: 80),
      ).download(
        streamUrl: 'http://127.0.0.1:${server.port}/video.mkv',
        destinationPath: destination,
        expectedSize: BigInt.from(payload.length),
      );
      expect(attempts, 2);
      expect(await File(destination).readAsBytes(), payload);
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
