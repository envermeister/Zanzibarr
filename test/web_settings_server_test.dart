import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zanzibarr/metadata/metadata_service.dart';
import 'package:zanzibarr/settings/indexer_settings.dart';
import 'package:zanzibarr/settings/opensubtitles_settings.dart';
import 'package:zanzibarr/settings/provider_settings.dart';
import 'package:zanzibarr/settings/settings_changes.dart';
import 'package:zanzibarr/settings/web_settings_server.dart';

const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
final _memoryStorage = <String, String>{};
String? _failWriteKeyOnce;
final _failWriteValues = <String, String>{};

void _mockSecureStorage() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_channel, (call) async {
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
        final key = args['key'] as String?;
        switch (call.method) {
          case 'read':
            return _memoryStorage[key];
          case 'write':
            if (_failWriteKeyOnce == key) {
              _failWriteKeyOnce = null;
              throw StateError('injected one-time write failure');
            }
            if (_failWriteValues[key] == args['value']) {
              throw StateError('injected persistent write failure');
            }
            _memoryStorage[key!] = args['value'] as String;
            return null;
          case 'delete':
            _memoryStorage.remove(key);
            return null;
          case 'deleteAll':
            _memoryStorage.clear();
            return null;
        }
        return null;
      });
}

class _HttpResult {
  const _HttpResult(this.status, this.body, this.headers);
  final int status;
  final String body;
  final HttpHeaders headers;

  int get statusCode => status;

  Map<String, dynamic> get json =>
      (jsonDecode(body) as Map).cast<String, dynamic>();
}

class _GatedProviderStore extends ProviderSettingsStore {
  final loadStarted = Completer<void>();
  final loadRelease = Completer<List<ProviderProfile>>();
  final replaceStarted = Completer<void>();
  final replaceRelease = Completer<void>();
  var gateNextLoad = false;

  @override
  Future<List<ProviderProfile>> loadProfiles() {
    if (!gateNextLoad) return super.loadProfiles();
    gateNextLoad = false;
    loadStarted.complete();
    return loadRelease.future;
  }

  @override
  Future<void> replaceProfiles(
    List<ProviderProfile> profiles, {
    String? activeProfileId,
  }) async {
    replaceStarted.complete();
    await replaceRelease.future;
  }
}

Future<_HttpResult> _request(
  WebSettingsServer server, {
  String method = 'GET',
  String path = '/api/settings',
  String? token,
  bool tokenInQuery = false,
  String? pairingCode,
  bool includePairingCode = true,
  Object? body,
  List<int>? rawBody,
  bool chunked = false,
  String? hostHeader,
  String? origin,
  String? acceptLanguage,
  String contentType = 'application/json',
}) async {
  final client = HttpClient();
  try {
    final uri = Uri(
      scheme: 'http',
      host: InternetAddress.loopbackIPv4.address,
      port: server.port,
      path: path,
      queryParameters: tokenInQuery ? {'t': token} : null,
    );
    final request = await client.openUrl(method, uri);
    if (token != null && !tokenInQuery) {
      request.headers.set('x-token', token);
    }
    if (includePairingCode) {
      request.headers.set(
        'x-pairing-code',
        pairingCode ?? server.activePairingCode ?? '',
      );
    }
    if (hostHeader != null) {
      request.headers.set(HttpHeaders.hostHeader, hostHeader);
    }
    if (origin != null) request.headers.set('origin', origin);
    if (acceptLanguage != null) {
      request.headers.set(HttpHeaders.acceptLanguageHeader, acceptLanguage);
    }
    final bytes =
        rawBody ?? (body == null ? null : utf8.encode(jsonEncode(body)));
    if (bytes != null) {
      request.headers.contentType = ContentType.parse(contentType);
      if (chunked) {
        request.contentLength = -1;
        request.headers.chunkedTransferEncoding = true;
      }
      request.add(bytes);
    }
    final response = await request.close();
    final text = await utf8.decoder.bind(response).join();
    return _HttpResult(response.statusCode, text, response.headers);
  } finally {
    client.close(force: true);
  }
}

Map<String, Object?> _provider({
  String id = '',
  String host = 'news.example.com',
  int port = 563,
  int maxConnections = 10,
}) => {
  'id': id,
  'label': 'Home',
  'host': host,
  'port': port,
  'username': 'test-user',
  'password': 'TESTPASS123',
  'maxConnections': maxConnections,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // This suite intentionally exercises a real loopback server. Flutter's
  // default widget-test override otherwise turns every request into fake 400.
  HttpOverrides.global = null;

  final servers = <WebSettingsServer>[];
  final appliedUserAgents = <String>[];

  WebSettingsServer createServer({
    String Function()? pairingCodeGenerator,
    ProviderSettingsStore? providerStore,
  }) {
    final server = WebSettingsServer(
      bindAddress: InternetAddress.loopbackIPv4,
      startPort: 0,
      providerStore: providerStore,
      pairingCodeGenerator: pairingCodeGenerator,
      httpApply: (value) async => appliedUserAgents.add(value),
    );
    servers.add(server);
    return server;
  }

  Future<void> seedRollbackData() async {
    await ProviderSettingsStore().replaceProfiles([
      ProviderProfile.fromJson(_provider(id: 'a'))!,
    ], activeProfileId: 'a');
    await MetadataSettingsStore().save(
      const MetadataSettings(
        tmdbApiKey: 'test-old-tmdb',
        omdbApiKey: 'test-old-omdb',
      ),
    );
    _memoryStorage['http.userAgent'] = 'Existing/1.0';
  }

  Map<String, Object?> rollbackBody() => {
    'providers': [_provider(id: 'a', host: 'changed.example.com')],
    'metadata': {
      'enabled': false,
      'tmdbApiKey': 'test-new-tmdb',
      'omdbApiKey': 'test-new-omdb',
    },
    'http': {'userAgent': 'Changed/2.4'},
    'opensubtitles': {
      'baseUrl': 'https://api.opensubtitles.com/api/v1',
      'languages': ['tr'],
    },
  };

  setUp(() {
    _memoryStorage.clear();
    _failWriteKeyOnce = null;
    _failWriteValues.clear();
    appliedUserAgents.clear();
    _mockSecureStorage();
  });

  tearDown(() async {
    for (final server in servers) {
      await server.stop();
    }
    servers.clear();
  });

  test(
    'startup is single-flight and every API/HTML route requires the token',
    () async {
      final server = createServer();
      expect(server.isRunning, isFalse);
      expect(server.activeUrl, isNull);
      expect(_memoryStorage, isEmpty);
      await Future.wait([server.start(), server.start(), server.start()]);
      addTearDown(() => server.stop());

      expect(server.isRunning, isTrue);
      expect(server.port, greaterThan(0));
      expect(server.token, hasLength(26));
      expect(server.token, matches(RegExp(r'^[A-Z2-9]+$')));
      expect(server.activePairingCode, matches(RegExp(r'^\d{6}$')));
      expect(server.activeUrl, isNot(contains(server.activePairingCode!)));
      expect(_memoryStorage.values, isNot(contains(server.activePairingCode)));
      expect(_memoryStorage['web.token'], server.token);
      expect(server.activeUrl, startsWith('http://127.0.0.1:${server.port}/'));

      for (final token in <String?>[null, 'wrong-token']) {
        final response = await _request(server, token: token);
        expect(response.statusCode, HttpStatus.forbidden);
        expect(response.body, isNot(contains(server.token)));
      }
      final htmlDenied = await _request(server, path: '/', tokenInQuery: true);
      expect(htmlDenied.statusCode, HttpStatus.forbidden);
      final queryTokenApi = await _request(
        server,
        token: server.token,
        tokenInQuery: true,
      );
      expect(queryTokenApi.statusCode, HttpStatus.forbidden);
      final wrongHost = await _request(
        server,
        token: server.token,
        hostHeader: 'attacker.example:${server.port}',
      );
      expect(wrongHost.statusCode, HttpStatus.forbidden);

      final api = await _request(server, token: server.token);
      expect(api.statusCode, HttpStatus.ok);
      expect(api.headers.value('x-content-type-options'), 'nosniff');
      expect(api.headers.value('x-frame-options'), 'DENY');
      expect(api.headers.value('referrer-policy'), 'no-referrer');

      final html = await _request(
        server,
        path: '/',
        token: server.token,
        tokenInQuery: true,
      );
      expect(html.statusCode, HttpStatus.ok);
      expect(html.body, contains('http_userAgent'));
      expect(html.body, contains('activeProvider'));
      expect(html.body, contains('id="pairing_gate"'));
      expect(html.body, contains('id="editor_main" hidden'));
      expect(html.body, isNot(contains(server.activePairingCode!)));
      expect(
        html.headers.value('content-security-policy'),
        contains("default-src 'self'"),
      );
    },
  );

  test(
    'pairing code gates API data and changes on refresh and restart',
    () async {
      final codes = <String>['123456', '654321', '111111', '222222'];
      var index = 0;
      String nextCode() => codes[index++ % codes.length];
      final server = createServer(pairingCodeGenerator: nextCode);
      await Future.wait([server.start(), server.start(), server.start()]);
      await server.start();

      expect(index, 1);
      expect(server.activePairingCode, '123456');
      expect(server.activeUrl, isNot(contains('123456')));
      final missing = await _request(
        server,
        token: server.token,
        includePairingCode: false,
      );
      expect(missing.statusCode, HttpStatus.forbidden);
      expect(missing.json['error'], 'pairing required');
      expect(missing.body, isNot(contains('news.example.com')));

      final queryToken = await _request(
        server,
        token: server.token,
        tokenInQuery: true,
        pairingCode: '123456',
      );
      expect(queryToken.statusCode, HttpStatus.forbidden);

      final wrong = await _request(
        server,
        token: server.token,
        pairingCode: '000000',
      );
      expect(wrong.statusCode, HttpStatus.forbidden);
      expect(wrong.json['error'], 'pairing failed');
      final valid = await _request(
        server,
        token: server.token,
        pairingCode: '123456',
      );
      expect(valid.statusCode, HttpStatus.ok);

      expect(await server.refreshPairingCode(), '654321');
      final oldCode = await _request(
        server,
        token: server.token,
        pairingCode: '123456',
      );
      expect(oldCode.statusCode, HttpStatus.forbidden);
      final refreshed = await _request(
        server,
        token: server.token,
        pairingCode: '654321',
      );
      expect(refreshed.statusCode, HttpStatus.ok);

      await server.stop();
      expect(server.activePairingCode, isNull);
      await server.start();
      expect(server.activePairingCode, '111111');
      final restarted = await _request(
        server,
        token: server.token,
        pairingCode: '111111',
      );
      expect(restarted.statusCode, HttpStatus.ok);
      expect(_memoryStorage.values, isNot(contains('654321')));
    },
  );

  test(
    'failed pairing attempts lock without allowing parallel bypass',
    () async {
      var refreshed = false;
      final server = createServer(
        pairingCodeGenerator: () => refreshed ? '654321' : '123456',
      );
      await server.start();
      for (var i = 0; i < 3; i++) {
        final missing = await _request(
          server,
          token: server.token,
          includePairingCode: false,
        );
        expect(missing.statusCode, HttpStatus.forbidden);
      }
      expect(server.isPairingLocked, isFalse);

      final responses = await Future.wait([
        for (var i = 0; i < 5; i++)
          _request(server, token: server.token, pairingCode: '000000'),
      ]);
      expect(
        responses.map((response) => response.statusCode),
        containsAllInOrder([
          ...List.filled(4, HttpStatus.forbidden),
          HttpStatus.tooManyRequests,
        ]),
      );
      expect(server.isPairingLocked, isTrue);
      final correctAfterLock = await _request(
        server,
        token: server.token,
        pairingCode: '123456',
      );
      expect(correctAfterLock.statusCode, HttpStatus.tooManyRequests);
      expect(correctAfterLock.body, isNot(contains(server.token)));
      expect(correctAfterLock.body, isNot(contains('123456')));

      for (var i = 0; i < 6; i++) {
        final wrongToken = await _request(
          server,
          token: 'wrong-token',
          pairingCode: '000000',
        );
        expect(wrongToken.statusCode, HttpStatus.forbidden);
      }
      expect(server.isPairingLocked, isTrue);

      // A local code refresh is the only recovery; successful API calls do not
      // reset the failure counter by themselves.
      refreshed = true;
      expect(await server.refreshPairingCode(), '654321');
      expect(server.isPairingLocked, isFalse);
      final validAfterRefresh = await _request(
        server,
        token: server.token,
        pairingCode: '654321',
      );
      expect(validAfterRefresh.statusCode, HttpStatus.ok);
    },
  );

  test(
    'wrong pairing PUT writes nothing and never publishes a revision',
    () async {
      await seedRollbackData();
      final server = createServer(pairingCodeGenerator: () => '123456');
      await server.start();
      final before = Map<String, String>.of(_memoryStorage);
      final revision = settingsRevision.value;
      final response = await _request(
        server,
        method: 'PUT',
        token: server.token,
        pairingCode: '000000',
        body: rollbackBody(),
      );

      expect(response.statusCode, HttpStatus.forbidden);
      expect(settingsRevision.value, revision);
      expect(_memoryStorage, before);
      expect(response.body, isNot(contains(server.token)));
      expect(response.body, isNot(contains('TESTPASS123')));
    },
  );

  test('a slow GET cannot return settings after pairing changes', () async {
    final providerStore = _GatedProviderStore();
    final codes = <String>['123456', '654321'];
    var index = 0;
    final server = createServer(
      providerStore: providerStore,
      pairingCodeGenerator: () => codes[index++ % codes.length],
    );
    await server.start();
    providerStore.gateNextLoad = true;
    final pending = _request(
      server,
      token: server.token,
      pairingCode: '123456',
    );
    await providerStore.loadStarted.future.timeout(const Duration(seconds: 5));
    expect(await server.refreshPairingCode(), '654321');
    providerStore.loadRelease.complete(const []);

    final stale = await pending;
    expect(stale.statusCode, HttpStatus.forbidden);
    expect(stale.json['error'], 'pairing changed');
    final current = await _request(
      server,
      token: server.token,
      pairingCode: '654321',
    );
    expect(current.statusCode, HttpStatus.ok);
  });

  test('a chunked PUT completed after pairing changes cannot write', () async {
    await seedRollbackData();
    final codes = <String>['123456', '654321'];
    var index = 0;
    final server = createServer(
      pairingCodeGenerator: () => codes[index++ % codes.length],
    );
    await server.start();
    final before = Map<String, String>.of(_memoryStorage);
    final revision = settingsRevision.value;
    final client = HttpClient();
    try {
      final request = await client.openUrl(
        'PUT',
        Uri(
          scheme: 'http',
          host: InternetAddress.loopbackIPv4.address,
          port: server.port,
          path: '/api/settings',
        ),
      );
      request.headers
        ..set('x-token', server.token)
        ..set('x-pairing-code', '123456')
        ..contentType = ContentType.json
        ..chunkedTransferEncoding = true;
      request.contentLength = -1;
      final bytes = utf8.encode(jsonEncode(rollbackBody()));
      request.add(bytes.take(bytes.length ~/ 2).toList());
      await request.flush();
      // Let the server accept the first half with the old code before rotating.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await server.refreshPairingCode(), '654321');
      request.add(bytes.skip(bytes.length ~/ 2).toList());
      final response = await request.close();
      final text = await utf8.decoder.bind(response).join();

      expect(response.statusCode, HttpStatus.forbidden);
      expect(jsonDecode(text)['error'], 'pairing changed');
      expect(settingsRevision.value, revision);
      expect(_memoryStorage, before);
    } finally {
      client.close(force: true);
    }
  });

  test(
    'pairing refresh waits for an authorized write before rotating',
    () async {
      await seedRollbackData();
      final providerStore = _GatedProviderStore();
      final codes = <String>['123456', '654321'];
      var index = 0;
      final server = createServer(
        providerStore: providerStore,
        pairingCodeGenerator: () => codes[index++ % codes.length],
      );
      await server.start();
      final revision = settingsRevision.value;
      final pendingPut = _request(
        server,
        method: 'PUT',
        token: server.token,
        pairingCode: '123456',
        body: rollbackBody(),
      );
      await providerStore.replaceStarted.future.timeout(
        const Duration(seconds: 5),
      );

      var refreshCompleted = false;
      final refresh = server.refreshPairingCode().then((code) {
        refreshCompleted = true;
        return code;
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(refreshCompleted, isFalse);
      providerStore.replaceRelease.complete();

      expect((await pendingPut).statusCode, HttpStatus.ok);
      expect(settingsRevision.value, revision + 1);
      expect(await refresh, '654321');
      expect(refreshCompleted, isTrue);
    },
  );

  test('HTML follows Accept-Language instead of the TV app locale', () async {
    _memoryStorage['ui.locale'] = 'tr';
    final server = createServer();
    await server.start();

    Future<void> expectLocale(String header, String expected) async {
      final response = await _request(
        server,
        path: '/',
        token: server.token,
        tokenInQuery: true,
        acceptLanguage: header,
      );
      expect(response.statusCode, HttpStatus.ok);
      expect(response.headers.value('content-language'), expected);
      expect(response.body, contains("const browserLocale = '$expected';"));
      expect(response.body, isNot(contains('__BROWSER_LOCALE__')));
    }

    await expectLocale('en-US,en;q=0.9,tr;q=0.8', 'en');
    await expectLocale('tr-TR,tr;q=0.9,en;q=0.7', 'tr');
    await expectLocale('en;q=0.2,tr;q=0.9', 'tr');
    await expectLocale('fr-FR,fr;q=0.9', 'en');
    await expectLocale('tr;q=0', 'en');
    await expectLocale('TR;q=1.0', 'tr');
  });

  test(
    'GET masks every secret and PUT preserves masks, active account and settings',
    () async {
      final providers = ProviderSettingsStore();
      await providers.replaceProfiles(const [
        ProviderProfile(
          id: 'a',
          label: 'First',
          host: 'one.example.com',
          username: 'one',
          password: 'TESTPASS123',
          maxConnections: 8,
        ),
        ProviderProfile(
          id: 'b',
          label: 'Second',
          host: 'two.example.com',
          username: 'two',
          password: 'TESTPASS123',
          maxConnections: 9,
        ),
      ], activeProfileId: 'a');
      await IndexerSettingsStore().replaceProfiles(const [
        IndexerProfile(
          id: 'indexer-a',
          label: 'Indexer',
          baseUrl: 'https://indexer.example/api',
          apiKey: 'test-indexer-key',
        ),
      ]);
      await MetadataSettingsStore().save(
        const MetadataSettings(
          tmdbApiKey: 'test-tmdb-key',
          omdbApiKey: 'test-omdb-key',
        ),
      );
      await OpenSubtitlesSettingsStore().save(
        const OpenSubtitlesSettings(
          baseUrl: 'https://api.opensubtitles.com/api/v1',
          apiKey: 'test-os-key',
          username: 'test-os-user',
          password: 'TESTPASS123',
          languages: ['tr', 'en'],
        ),
      );
      final server = createServer();
      await server.start();

      final get = await _request(server, token: server.token);
      expect(get.statusCode, HttpStatus.ok);
      expect(get.body, isNot(contains('TESTPASS123')));
      for (final secret in [
        'test-indexer-key',
        'test-tmdb-key',
        'test-omdb-key',
        'test-os-key',
      ]) {
        expect(get.body, isNot(contains(secret)));
      }
      expect(get.json['activeProviderId'], 'a');
      expect(get.json['providers'][0]['password'], '***');
      expect(get.json['indexers'][0]['apiKey'], '***');
      expect(get.json['metadata']['tmdbApiKey'], '***');
      expect(get.json['opensubtitles']['password'], '***');

      final updated = get.json;
      updated['activeProviderId'] = 'b';
      updated['providers'][1]['label'] = 'Updated';
      updated['providers'][1]['maxConnections'] = 12;
      updated['indexers'][0]['label'] = 'Updated indexer';
      updated['metadata']['enabled'] = false;
      updated['opensubtitles']['languages'] = ['en', 'tr', 'en'];
      updated['http'] = {'userAgent': 'ExampleTV/2.4 (LAN)'};
      updated['ui'] = {'themeMode': 'light', 'locale': 'tr'};
      final revisionBefore = settingsRevision.value;
      final put = await _request(
        server,
        method: 'PUT',
        token: server.token,
        body: updated,
      );
      expect(put.statusCode, HttpStatus.ok, reason: put.body);
      expect(put.json['providers'], 2);
      expect(put.json['indexers'], 1);
      expect(settingsRevision.value, greaterThan(revisionBefore));

      final savedProviders = await providers.loadProfiles();
      expect(await providers.activeProfileId(), 'b');
      expect(savedProviders[0].password, 'TESTPASS123');
      expect(savedProviders[1].password, 'TESTPASS123');
      expect(savedProviders[1].label, 'Updated');
      expect(savedProviders[1].maxConnections, 12);
      final savedIndexers = await IndexerSettingsStore().loadProfiles();
      expect(savedIndexers.single.apiKey, 'test-indexer-key');
      expect(savedIndexers.single.label, 'Updated indexer');
      final metadata = await MetadataSettingsStore().load();
      expect(metadata.enabled, isFalse);
      expect(metadata.tmdbApiKey, 'test-tmdb-key');
      expect(metadata.omdbApiKey, 'test-omdb-key');
      final os = await OpenSubtitlesSettingsStore().load();
      expect(os.apiKey, 'test-os-key');
      expect(os.password, 'TESTPASS123');
      expect(os.languages, ['en', 'tr']);
      expect(_memoryStorage['http.userAgent'], 'ExampleTV/2.4 (LAN)');
      expect(appliedUserAgents, contains('ExampleTV/2.4 (LAN)'));
      expect(_memoryStorage['ui.themeMode'], 'light');
      expect(_memoryStorage['ui.locale'], 'tr');
    },
  );

  test(
    'an omitted section never deletes or resets existing profiles',
    () async {
      await ProviderSettingsStore().replaceProfiles([
        ProviderProfile.fromJson(_provider(id: 'a'))!,
      ], activeProfileId: 'a');
      await IndexerSettingsStore().replaceProfiles(const [
        IndexerProfile(
          id: 'i',
          baseUrl: 'https://indexer.example',
          apiKey: 'test-indexer-key',
        ),
      ]);
      final server = createServer();
      await server.start();

      final response = await _request(
        server,
        method: 'PUT',
        token: server.token,
        body: {
          'metadata': {'enabled': false},
        },
      );
      expect(response.statusCode, HttpStatus.ok, reason: response.body);
      expect(response.json['providers'], 1);
      expect(response.json['indexers'], 1);
      expect(
        (await ProviderSettingsStore().loadProfiles()).single.host,
        'news.example.com',
      );
      expect(
        (await IndexerSettingsStore().loadProfiles()).single.apiKey,
        'test-indexer-key',
      );
      expect((await MetadataSettingsStore().load()).enabled, isFalse);
    },
  );

  test('deleting every profile does not resurrect legacy accounts', () async {
    _memoryStorage['provider.host'] = 'legacy.example.com';
    _memoryStorage['provider.username'] = 'legacy-user';
    _memoryStorage['provider.password'] = 'TESTPASS123';
    _memoryStorage['indexer.baseUrl'] = 'https://legacy.example';
    _memoryStorage['indexer.apiKey'] = 'test-legacy-key';
    final server = createServer();
    await server.start();

    final deleted = await _request(
      server,
      method: 'PUT',
      token: server.token,
      body: {'providers': <Object?>[], 'indexers': <Object?>[]},
    );
    expect(deleted.statusCode, HttpStatus.ok, reason: deleted.body);
    expect(deleted.json['providers'], 0);
    expect(deleted.json['indexers'], 0);

    final get = await _request(server, token: server.token);
    expect(get.json['providers'], isEmpty);
    expect(get.json['indexers'], isEmpty);
    expect(get.json['activeProviderId'], isNull);
    expect((await ProviderSettingsStore().load()).isComplete, isFalse);
    expect((await IndexerSettingsStore().load()).isComplete, isFalse);
  });

  test(
    'invalid input is rejected before any supplied section is written',
    () async {
      await ProviderSettingsStore().replaceProfiles([
        ProviderProfile.fromJson(_provider(id: 'a'))!,
      ], activeProfileId: 'a');
      final server = createServer();
      await server.start();

      final transactional = {
        'providers': [_provider(id: 'a', host: 'changed.example.com')],
        'http': {'userAgent': 'bad\r\nInjected: yes'},
      };
      final failed = await _request(
        server,
        method: 'PUT',
        token: server.token,
        body: transactional,
      );
      expect(failed.statusCode, HttpStatus.badRequest);
      expect(
        (await ProviderSettingsStore().loadProfiles()).single.host,
        'news.example.com',
      );
      expect(_memoryStorage.containsKey('http.userAgent'), isFalse);

      final invalidBodies = <Map<String, Object?>>[
        {'providers': {}},
        {
          'providers': [_provider(host: 'https://news.example.com')],
        },
        {
          'providers': [_provider(port: 0)],
        },
        {
          'providers': [_provider(maxConnections: 61)],
        },
        {
          'providers': [_provider(id: 'unknown')],
        },
        {'activeProviderId': 'unknown'},
        {
          'indexers': [
            {'baseUrl': 'javascript:alert(1)', 'apiKey': 'test-indexer-key'},
          ],
        },
        {
          'indexers': [
            {
              'baseUrl': 'https://user:TESTPASS123@indexer.example',
              'apiKey': 'x',
            },
          ],
        },
        {
          'ui': {'themeMode': 'system', 'locale': 'en'},
        },
        {
          'ui': {'themeMode': 'invalid', 'locale': 'en'},
        },
        {
          'ui': {'themeMode': 'dark', 'locale': 'invalid'},
        },
        {
          'opensubtitles': {
            'languages': ['tr', '../../bad'],
          },
        },
      ];
      for (final body in invalidBodies) {
        final response = await _request(
          server,
          method: 'PUT',
          token: server.token,
          body: body,
        );
        expect(
          response.statusCode,
          HttpStatus.badRequest,
          reason: response.body,
        );
      }
      expect(
        (await ProviderSettingsStore().loadProfiles()).single.host,
        'news.example.com',
      );
      expect(appliedUserAgents, isNot(contains('bad\r\nInjected: yes')));
    },
  );

  test(
    'cross-site, form POST and non-JSON writes are rejected without writes',
    () async {
      final server = createServer();
      await server.start();

      final crossSite = await _request(
        server,
        method: 'PUT',
        token: server.token,
        origin: 'https://attacker.example',
        body: {
          'http': {'userAgent': 'Attacker/1.0'},
        },
      );
      expect(crossSite.statusCode, HttpStatus.forbidden);

      final sameOrigin = await _request(
        server,
        method: 'PUT',
        token: server.token,
        origin: 'http://127.0.0.1:${server.port}',
        body: {
          'http': {'userAgent': 'SameOrigin/1.0'},
        },
      );
      expect(sameOrigin.statusCode, HttpStatus.ok);

      final textPlain = await _request(
        server,
        method: 'PUT',
        token: server.token,
        contentType: 'text/plain',
        body: {
          'http': {'userAgent': 'TextPlain/1.0'},
        },
      );
      expect(textPlain.statusCode, HttpStatus.unsupportedMediaType);

      final formPost = await _request(
        server,
        method: 'POST',
        token: server.token,
        contentType: 'application/x-www-form-urlencoded',
        rawBody: utf8.encode('http=Attacker'),
      );
      expect(formPost.statusCode, HttpStatus.methodNotAllowed);
      expect(_memoryStorage['http.userAgent'], 'SameOrigin/1.0');
    },
  );

  test(
    'a transient storage failure rolls back every touched section',
    () async {
      await seedRollbackData();
      final server = createServer();
      await server.start();
      _failWriteKeyOnce = 'metadata.omdbApiKey';

      final response = await _request(
        server,
        method: 'PUT',
        token: server.token,
        body: rollbackBody(),
      );
      expect(response.statusCode, HttpStatus.internalServerError);
      expect(response.json['rolledBack'], isTrue);
      expect(response.json['partial'], isFalse);
      expect(response.json['rollbackFailed'], isEmpty);
      expect(response.body, isNot(contains('test-new-tmdb')));
      expect(response.body, isNot(contains('TESTPASS123')));

      expect(
        (await ProviderSettingsStore().loadProfiles()).single.host,
        'news.example.com',
      );
      final metadata = await MetadataSettingsStore().load();
      expect(metadata.enabled, isTrue);
      expect(metadata.tmdbApiKey, 'test-old-tmdb');
      expect(metadata.omdbApiKey, 'test-old-omdb');
      expect(_memoryStorage['http.userAgent'], 'Existing/1.0');
      expect(appliedUserAgents.last, 'Existing/1.0');
    },
  );

  test(
    'a rollback failure is reported as partial instead of false success',
    () async {
      await seedRollbackData();
      final server = createServer();
      await server.start();
      _failWriteValues['metadata.omdbApiKey'] = 'test-old-omdb';
      _failWriteKeyOnce = 'opensubtitles.baseUrl';

      final response = await _request(
        server,
        method: 'PUT',
        token: server.token,
        body: rollbackBody(),
      );
      expect(response.statusCode, HttpStatus.internalServerError);
      expect(response.json['rolledBack'], isFalse);
      expect(response.json['partial'], isTrue);
      expect(response.json['rollbackFailed'], ['metadata']);
      expect(response.json['affected'], [
        'http',
        'providers',
        'metadata',
        'opensubtitles',
      ]);
      expect(response.body, isNot(contains('test-new-omdb')));

      expect(
        (await ProviderSettingsStore().loadProfiles()).single.host,
        'news.example.com',
      );
      final metadata = await MetadataSettingsStore().load();
      expect(metadata.enabled, isTrue);
      expect(metadata.tmdbApiKey, 'test-old-tmdb');
      expect(metadata.omdbApiKey, 'test-new-omdb');
      expect(_memoryStorage['http.userAgent'], 'Existing/1.0');
    },
  );

  test('blank custom User-Agent resets through the same store path', () async {
    _memoryStorage['http.userAgent'] = 'Existing/1.0';
    final server = createServer();
    await server.start();

    final response = await _request(
      server,
      method: 'PUT',
      token: server.token,
      body: {
        'http': {'userAgent': '   '},
      },
    );
    expect(response.statusCode, HttpStatus.ok);
    expect(_memoryStorage['http.userAgent'], isEmpty);
    expect(appliedUserAgents.last, isEmpty);
  });

  test('declared and chunked bodies above 1 MiB receive HTTP 413', () async {
    final server = createServer();
    await server.start();
    final oversized = utf8.encode(jsonEncode({'padding': 'x' * (1024 * 1024)}));

    final declared = await _request(
      server,
      method: 'PUT',
      token: server.token,
      rawBody: oversized,
    );
    expect(declared.statusCode, HttpStatus.requestEntityTooLarge);

    final chunked = await _request(
      server,
      method: 'PUT',
      token: server.token,
      rawBody: oversized,
      chunked: true,
    );
    expect(chunked.statusCode, HttpStatus.requestEntityTooLarge);
    expect(server.isRunning, isTrue);
    expect(
      (await _request(server, token: server.token)).statusCode,
      HttpStatus.ok,
    );
  });
}
