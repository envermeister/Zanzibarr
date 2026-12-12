import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../metadata/metadata_service.dart';
import 'indexer_settings.dart';
import 'opensubtitles_settings.dart';
import 'provider_settings.dart';
import 'ui_preferences.dart';

/// Telefondan/PC'den ayar düzenlemek için uygulama içinde çalışan HTTP
/// sunucusu.
///
/// Tizen TV'de klavye olmadığı için sunucu/indexer/TMDB/altyazı ayarlarını
/// ev ağındaki bir tarayıcıdan yazmak pratiktir: sunucu 0.0.0.0:8099
/// üzerinde dinler, arayüz assets/settings_ui/index.html paketten okunur,
/// veriler doğrudan uygulamanın kendi depolarına (FlutterSecureStorage)
/// yazılır. Kök adres tek seferlik [token] ile korunur; token olmadan
/// istek 403 döner.
///
/// Arayüz yalnız okuma/değiştirme yapar; tema/dil değişikliği uygulama
/// yeniden açıldığında görünür.
class WebSettingsServer {
  WebSettingsServer({
    FlutterSecureStorage? storage,
    ProviderSettingsStore? providerStore,
    IndexerSettingsStore? indexerStore,
    OpenSubtitlesSettingsStore? osStore,
    MetadataSettingsStore? metadataStore,
    UiPreferencesStore? uiStore,
  })  : _storage = storage ?? const FlutterSecureStorage(),
        _providers = providerStore ?? ProviderSettingsStore(),
        _indexers = indexerStore ?? IndexerSettingsStore(),
        _os = osStore ?? OpenSubtitlesSettingsStore(),
        _metadata = metadataStore ?? MetadataSettingsStore(),
        _ui = uiStore ?? UiPreferencesStore();

  static const _tokenKey = 'web.token';
  static const _mask = '***';
  static const _assetPath = 'assets/settings_ui/index.html';
  static const _defaultPort = 8099;
  static const _portTries = 10;
  static const _tokenAlphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

  /// Uygulamada tek örnek: `main` başlatır, ayarlar ekranı gerekirse yeniden
  /// dener; böylece aynı dinleyici üzerinden devam edilir.
  static final WebSettingsServer shared = WebSettingsServer();

  /// Çalışan sunucunun tarayıcı adresi (token dahil); sunucu kapalıysa null.
  static String? activeUrl;

  /// Son başlatma hatası (ayarlar ekranında gösterilir); başarılıysa null.
  static String? activeError;

  final FlutterSecureStorage _storage;
  final ProviderSettingsStore _providers;
  final IndexerSettingsStore _indexers;
  final OpenSubtitlesSettingsStore _os;
  final MetadataSettingsStore _metadata;
  final UiPreferencesStore _ui;

  HttpServer? _server;
  String _token = '';

  bool get isRunning => _server != null;

  /// Arayüz adresinde kullanılan tek seferlik anahtar.
  String get token => _token;

  /// Dinlenen port; sunucu kapalıysa 0.
  int get port => _server?.port ?? 0;

  /// Sunucuyu başlatır; boş port bulunamazsa sessizce vazgeçer (uygulama
  /// ayar sunucusu olmadan da çalışır).
  Future<void> start() async {
    if (_server != null) return;
    activeError = null;
    try {
      _token = await _ensureToken();
      HttpServer? server;
      String? lastError;
      for (var i = 0; i < _portTries; i++) {
        try {
          server = await HttpServer.bind(
            InternetAddress.anyIPv4,
            _defaultPort + i,
            shared: false,
          );
          break;
        } on SocketException catch (error) {
          lastError = error.message;
        }
      }
      if (server == null) {
        final ports = '$_defaultPort-${_defaultPort + _portTries - 1}';
        activeError = 'port $ports: ${lastError ?? 'bilinmeyen hata'}';
        debugPrint('WebSettingsServer: ${activeError!}');
        return;
      }
      _server = server;
      activeUrl = 'http://${await _lanHost()}:${server.port}/?t=$_token';
      unawaited(_serve(server));
    } catch (error, stack) {
      activeError = error.toString();
      debugPrint('WebSettingsServer: başlatılamadı: $error\n$stack');
    }
  }

  /// Sunucuyu kapatır (uygulama kapanışında/testlerde).
  Future<void> stop() async {
    final server = _server;
    _server = null;
    activeUrl = null;
    await server?.close(force: true);
  }

  Future<void> _serve(HttpServer server) async {
    try {
      await for (final request in server) {
        // Her istek kendi hatasını yer; biri düşse de sunucu ayakta kalır.
        unawaited(_handle(request).catchError((Object error) {
          debugPrint('WebSettingsServer: istek hatası: $error');
        }));
      }
    } on HttpException {
      // Sunucu kapandı.
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.headers.set('cache-control', 'no-store');
    try {
      if (!_authorized(request)) {
        await _json(response, HttpStatus.forbidden, {'error': 'token'});
        return;
      }
      final path = request.uri.path;
      if (path == '/api/settings') {
        switch (request.method) {
          case 'GET':
            await _json(response, HttpStatus.ok, await _readSettings());
            return;
          case 'PUT':
          case 'POST':
            final body = await utf8.decoder.bind(request).join();
            final Map<String, dynamic> decoded;
            try {
              final parsed = jsonDecode(body);
              if (parsed is! Map) {
                await _json(response, HttpStatus.badRequest, {
                  'error': 'gövde JSON nesnesi olmalı',
                });
                return;
              }
              decoded = parsed.cast<String, dynamic>();
            } on FormatException catch (error) {
              await _json(response, HttpStatus.badRequest, {
                'error': 'geçersiz JSON: ${error.message}',
              });
              return;
            }
            await _apply(decoded);
            await _json(response, HttpStatus.ok, {'ok': true});
            return;
          default:
            await _json(response, HttpStatus.methodNotAllowed, {
              'error': 'desteklenmeyen metot',
            });
            return;
        }
      }
      if (path == '/' || path == '/index.html') {
        final html = await rootBundle.loadString(_assetPath);
        response.headers.contentType = ContentType.html;
        response.write(html);
        await response.close();
        return;
      }
      await _json(response, HttpStatus.notFound, {'error': 'yol yok'});
    } on Object catch (error) {
      debugPrint('WebSettingsServer: ${request.uri.path} hatası: $error');
      try {
        await _json(response, HttpStatus.internalServerError, {
          'error': 'sunucu hatası',
        });
      } on StateError {
        // Yanıt zaten kapanmış.
      }
    }
  }

  bool _authorized(HttpRequest request) {
    if (_token.isEmpty) return false;
    if (request.headers.value('x-token') == _token) return true;
    return request.uri.queryParameters['t'] == _token;
  }

  Future<Map<String, Object?>> _readSettings() async {
    final providers = await _providers.loadProfiles();
    final indexers = await _indexers.loadProfiles();
    final os = await _os.load();
    final metadata = await _metadata.load();
    final (themeMode, locale) = await _ui.load();
    return {
      'providers': [
        for (final profile in providers)
          {
            'id': profile.id,
            'label': profile.label,
            'host': profile.host,
            'port': profile.port,
            'username': profile.username,
            'password': _hidden(profile.password),
            'maxConnections': profile.maxConnections,
          },
      ],
      'indexers': [
        for (final profile in indexers)
          {
            'id': profile.id,
            'label': profile.label,
            'baseUrl': profile.baseUrl,
            'apiKey': _hidden(profile.apiKey),
            'enabled': profile.enabled,
          },
      ],
      'metadata': {
        'enabled': metadata.enabled,
        'tmdbApiKey': _hidden(metadata.tmdbApiKey),
        'omdbApiKey': _hidden(metadata.omdbApiKey),
      },
      'opensubtitles': {
        'baseUrl': os.baseUrl,
        'apiKey': _hidden(os.apiKey),
        'username': os.username,
        'password': _hidden(os.password),
        'languages': os.languages,
      },
      'ui': {'themeMode': themeMode.name, 'locale': locale.languageCode},
    };
  }

  Future<void> _apply(Map<String, dynamic> body) async {
    await _applyProviders(_maps(body['providers']));
    await _applyIndexers(_maps(body['indexers']));
    await _applyMetadata(body['metadata']);
    await _applyOpenSubtitles(body['opensubtitles']);
    await _applyUi(body['ui']);
  }

  Future<void> _applyProviders(List<Map<String, dynamic>> incoming) async {
    final existing = await _providers.loadProfiles();
    final byId = {for (final profile in existing) profile.id: profile};
    final activeId = await _providers.activeProfileId();
    final kept = <String>{};
    ProviderProfile? active;
    for (final raw in incoming) {
      final rawId = _text(raw['id']);
      final id = rawId.isEmpty ? ProviderProfile.newId() : rawId;
      final previous = byId[id];
      final password = _unmask(_text(raw['password']), previous?.password);
      final address = _splitHost(_text(raw['host']));
      final profile = ProviderProfile(
        id: id,
        label: _text(raw['label']).trim(),
        host: address.host,
        port: address.port ?? _int(raw['port'], previous?.port ?? 563),
        username: _text(raw['username']).trim(),
        password: password,
        maxConnections:
            _int(raw['maxConnections'], previous?.maxConnections ?? 10),
      );
      // Doldurulmamış boş kart kaydedilmez.
      if (profile.host.isEmpty &&
          profile.username.isEmpty &&
          password.isEmpty &&
          profile.label.isEmpty) {
        continue;
      }
      kept.add(id);
      await _providers.saveProfile(profile);
      if (id == activeId) active = profile;
    }
    for (final profile in existing) {
      if (!kept.contains(profile.id)) {
        await _providers.deleteProfile(profile.id);
      }
    }
    // saveProfile aktif hesabı son kaydedilene taşır; eski aktif geri alınır.
    if (active != null) await _providers.saveProfile(active);
  }

  Future<void> _applyIndexers(List<Map<String, dynamic>> incoming) async {
    final existing = await _indexers.loadProfiles();
    final byId = {for (final profile in existing) profile.id: profile};
    final kept = <String>{};
    for (final raw in incoming) {
      final rawId = _text(raw['id']);
      final id = rawId.isEmpty ? ProviderProfile.newId() : rawId;
      final previous = byId[id];
      final profile = IndexerProfile(
        id: id,
        label: _text(raw['label']),
        baseUrl: _text(raw['baseUrl']).trim(),
        apiKey: _unmask(_text(raw['apiKey']), previous?.apiKey),
        enabled: raw['enabled'] is bool ? raw['enabled'] as bool : true,
      );
      if (profile.baseUrl.isEmpty && profile.apiKey.isEmpty) continue;
      kept.add(id);
      await _indexers.saveProfile(profile);
    }
    for (final profile in existing) {
      if (!kept.contains(profile.id)) {
        await _indexers.deleteProfile(profile.id);
      }
    }
  }

  Future<void> _applyMetadata(Object? raw) async {
    if (raw is! Map) return;
    final map = raw.cast<String, dynamic>();
    final current = await _metadata.load();
    await _metadata.save(MetadataSettings(
      enabled:
          map['enabled'] is bool ? map['enabled'] as bool : current.enabled,
      tmdbApiKey: _unmask(_text(map['tmdbApiKey']), current.tmdbApiKey),
      omdbApiKey: _unmask(_text(map['omdbApiKey']), current.omdbApiKey),
    ));
  }

  Future<void> _applyOpenSubtitles(Object? raw) async {
    if (raw is! Map) return;
    final map = raw.cast<String, dynamic>();
    final current = await _os.load();
    final rawLanguages = map['languages'];
    final languages = rawLanguages is List
        ? [
            for (final item in rawLanguages)
              if (item is String && item.trim().isNotEmpty)
                item.trim().toLowerCase(),
          ]
        : current.languages;
    await _os.save(OpenSubtitlesSettings(
      baseUrl: _text(map['baseUrl']).trim(),
      apiKey: _unmask(_text(map['apiKey']), current.apiKey),
      username: _text(map['username']),
      password: _unmask(_text(map['password']), current.password),
      languages: languages,
    ));
  }

  Future<void> _applyUi(Object? raw) async {
    if (raw is! Map) return;
    final map = raw.cast<String, dynamic>();
    final name = _text(map['themeMode']);
    final themeMode = ThemeMode.values.firstWhere(
      (mode) => mode.name == name,
      orElse: () => ThemeMode.system,
    );
    await _ui.saveThemeMode(themeMode);
    final code = _text(map['locale']);
    if (code.isEmpty) return;
    for (final (locale, _) in supportedAppLocales) {
      if (locale.languageCode == code) {
        await _ui.saveLocale(locale);
        return;
      }
    }
  }

  Future<String> _ensureToken() async {
    try {
      final stored = await _storage.read(key: _tokenKey);
      if (stored != null && stored.length >= 6) return stored;
    } catch (error) {
      debugPrint('WebSettingsServer: token okunamadı: $error');
    }
    final random = Random.secure();
    final token = List.generate(
      8,
      (_) => _tokenAlphabet[random.nextInt(_tokenAlphabet.length)],
    ).join();
    try {
      await _storage.write(key: _tokenKey, value: token);
    } catch (error) {
      debugPrint('WebSettingsServer: token yazılamadı: $error');
    }
    return token;
  }

  /// Arayüz adresinde gösterilecek (ev ağındaki) IPv4 adresi.
  Future<String> _lanHost() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final addresses = [
        for (final interface in interfaces)
          for (final address in interface.addresses) address.address,
      ];
      for (final address in addresses) {
        if (address.startsWith('192.168.') || address.startsWith('10.')) {
          return address;
        }
      }
      if (addresses.isNotEmpty) return addresses.first;
    } on SocketException {
      // Ağ arayüzü okunamadı.
    }
    return '127.0.0.1';
  }

  static Future<void> _json(
    HttpResponse response,
    int status,
    Object body,
  ) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
    await response.close();
  }

  static List<Map<String, dynamic>> _maps(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map) item.cast<String, dynamic>(),
    ];
  }

  static String _text(Object? raw) => raw is String ? raw : '';

  /// Sunucu adresi alanına tam URL, sonda boşluk veya 'host:port' yazılmış
  /// olabilir; kaydetmeden önce sadeleştir (aksi halde DNS çözümlemesi patlar).
  static ({String host, int? port}) _splitHost(String raw) {
    var value = raw.trim();
    final scheme = value.indexOf('://');
    if (scheme >= 0) value = value.substring(scheme + 3);
    final slash = value.indexOf('/');
    if (slash >= 0) value = value.substring(0, slash);
    final colon = value.indexOf(':');
    if (colon <= 0) return (host: value, port: null);
    final port = int.tryParse(value.substring(colon + 1).trim());
    if (port == null || port <= 0 || port > 65535) {
      return (host: value, port: null);
    }
    return (host: value.substring(0, colon), port: port);
  }

  static int _int(Object? raw, int fallback) => switch (raw) {
        int value => value,
        num value => value.toInt(),
        String value => int.tryParse(value) ?? fallback,
        _ => fallback,
      };

  /// Arayüz sırları *** olarak görür; değiştirilmediyse eski değer kalır.
  static String _hidden(String value) => value.isEmpty ? '' : _mask;

  static String _unmask(String incoming, String? current) =>
      incoming == _mask ? (current ?? '') : incoming;
}
