import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:zanzibarr/metadata/metadata_service.dart';
import 'package:zanzibarr/player/external_player.dart';
import 'package:zanzibarr/settings/http_user_agent.dart';
import 'package:zanzibarr/settings/indexer_settings.dart';
import 'package:zanzibarr/player/media_preferences.dart';
import 'package:zanzibarr/settings/provider_settings.dart';
import 'package:zanzibarr/settings/search_preferences.dart';
import 'package:zanzibarr/settings/settings_changes.dart';
import 'package:zanzibarr/settings/settings_screen.dart';
import 'package:zanzibarr/settings/ui_preferences.dart';
import 'package:zanzibarr/settings/web_settings_server.dart';

import 'l10n_test_helper.dart';

/// Gerçek secure storage yerine bellek içi sahte depo.
class _FakeStore extends ProviderSettingsStore {
  ProviderSettings saved = const ProviderSettings();
  List<ProviderProfile> profiles = const [];
  String? activeId;

  @override
  Future<List<ProviderProfile>> loadProfiles() async => profiles;

  @override
  Future<String?> activeProfileId() async => activeId;

  @override
  Future<void> saveProfile(ProviderProfile profile) async {
    final index = profiles.indexWhere((p) => p.id == profile.id);
    final updated = profiles.toList();
    if (index >= 0) {
      updated[index] = profile;
    } else {
      updated.add(profile);
    }
    profiles = updated;
    activeId = profile.id;
    // Eski API ile yazılan denetimler için ayarlar görünümüne de yansıt.
    saved = profile.settings;
  }

  @override
  Future<void> deleteProfile(String id) async {
    profiles = profiles.where((p) => p.id != id).toList();
    if (activeId == id) {
      activeId = profiles.isEmpty ? null : profiles.first.id;
    }
  }

  @override
  Future<ProviderSettings> load() async => saved;
}

class _FakeIndexerStore extends IndexerSettingsStore {
  List<IndexerProfile> profiles = const [];

  @override
  Future<List<IndexerProfile>> loadProfiles() async => profiles;
}

class _GatedProviderStore extends _FakeStore {
  Completer<List<ProviderProfile>>? nextLoad;

  @override
  Future<List<ProviderProfile>> loadProfiles() {
    final gate = nextLoad;
    if (gate != null) {
      nextLoad = null;
      return gate.future;
    }
    return super.loadProfiles();
  }
}

class _FakeUiPreferencesStore extends UiPreferencesStore {
  PlaybackDefaults value = const PlaybackDefaults();
  final writes = <PlaybackDefaults>[];

  @override
  Future<PlaybackDefaults> loadPlaybackDefaults() async => value;

  @override
  Future<void> savePlaybackDefaults(PlaybackDefaults next) async {
    value = next;
    writes.add(next);
  }
}

class _FakeMetadataStore extends MetadataSettingsStore {
  MetadataSettings settings = const MetadataSettings();
  final writes = <MetadataSettings>[];
  Object? error;

  @override
  Future<MetadataSettings> load() async => settings;

  @override
  Future<void> save(MetadataSettings next) async {
    if (error != null) throw error!;
    settings = next;
    writes.add(next);
  }
}

class _FakeHttpUserAgentStore extends HttpUserAgentStore {
  String value = '';
  final writes = <String>[];

  @override
  Future<String> load() async => value;

  @override
  Future<void> save(String next) async {
    value = normalizeHttpUserAgent(next);
    writes.add(value);
  }
}

/// Ayarlar ekranı artık hesap kartıyla uzun: test yüzeyi uzaltılırsa tüm
/// bölümler tek ekranda kurulur (ListView tembel kurulumu FormField
/// durumunu düşürür — kaydırınca doğrulama hatası kaybolur).
void _tallSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(1280, 3600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  testWidgets('Ayarlar formu doldurulup depoya kaydediliyor', (tester) async {
    final store = _FakeStore();
    _tallSurface(tester);
    await tester.pumpWithL10n(SettingsScreen(store: store));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, 'Sunucu adresi'),
      'news.example.com',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Kullanıcı adı'),
      'kullanici',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Parola'),
      'cok-gizli',
    );

    await tester.tap(find.text('Güvenle kaydet'));
    await tester.pumpAndSettle();

    expect(store.saved.host, 'news.example.com');
    expect(store.saved.port, 563);
    expect(store.saved.username, 'kullanici');
    expect(store.saved.password, 'cok-gizli');
    expect(store.saved.maxConnections, 10);
    expect(store.saved.isComplete, isTrue);
    expect(find.text('Ayarlar güvenli depoya kaydedildi.'), findsOneWidget);
  });

  testWidgets('web kaydı provider ve indexer alanlarını canlı yeniler', (
    tester,
  ) async {
    final providerStore = _FakeStore()
      ..profiles = const [
        ProviderProfile(
          id: 'a',
          host: 'old-provider.example',
          username: 'old-user',
          password: 'TESTPASS123',
        ),
      ]
      ..activeId = 'a';
    final indexerStore = _FakeIndexerStore()
      ..profiles = const [
        IndexerProfile(
          id: 'old',
          baseUrl: 'https://old-indexer.example/api',
          apiKey: 'old-key',
        ),
      ];
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: providerStore, indexerStore: indexerStore),
    );
    await tester.pumpAndSettle();
    expect(
      find.widgetWithText(TextFormField, 'old-provider.example'),
      findsOne,
    );
    expect(
      find.widgetWithText(TextFormField, 'https://old-indexer.example/api'),
      findsOne,
    );

    providerStore.profiles = const [
      ProviderProfile(
        id: 'b',
        host: 'new-provider.example',
        username: 'new-user',
        password: 'TESTPASS123',
      ),
    ];
    providerStore.activeId = 'b';
    indexerStore.profiles = const [
      IndexerProfile(
        id: 'new',
        baseUrl: 'https://new-indexer.example/api',
        apiKey: 'new-key',
      ),
    ];
    settingsRevision.value++;
    await tester.pumpAndSettle();

    expect(
      find.widgetWithText(TextFormField, 'new-provider.example'),
      findsOne,
    );
    expect(find.widgetWithText(TextFormField, 'new-user'), findsOne);
    expect(
      find.widgetWithText(TextFormField, 'https://new-indexer.example/api'),
      findsOne,
    );
  });

  testWidgets('yavaş eski okuma yeni web kaydını ezmez', (tester) async {
    final oldProfiles = Completer<List<ProviderProfile>>();
    final providerStore = _GatedProviderStore()
      ..nextLoad = oldProfiles
      ..profiles = const [
        ProviderProfile(
          id: 'a',
          host: 'old-provider.example',
          username: 'old-user',
          password: 'TESTPASS123',
        ),
      ]
      ..activeId = 'a';
    _tallSurface(tester);
    await tester.pumpWithL10n(SettingsScreen(store: providerStore));

    providerStore.profiles = const [
      ProviderProfile(
        id: 'b',
        host: 'new-provider.example',
        username: 'new-user',
        password: 'TESTPASS123',
      ),
    ];
    providerStore.activeId = 'b';
    settingsRevision.value++;
    await tester.pump();
    oldProfiles.complete(const [
      ProviderProfile(
        id: 'a',
        host: 'old-provider.example',
        username: 'old-user',
        password: 'TESTPASS123',
      ),
    ]);
    await tester.pumpAndSettle();

    expect(
      find.widgetWithText(TextFormField, 'new-provider.example'),
      findsOne,
    );
    expect(find.widgetWithText(TextFormField, 'new-user'), findsOne);
    expect(
      find.widgetWithText(TextFormField, 'old-provider.example'),
      findsNothing,
    );
  });

  testWidgets('Boş sunucu adresi kaydı engelliyor', (tester) async {
    final store = _FakeStore();
    _tallSurface(tester);
    await tester.pumpWithL10n(SettingsScreen(store: store));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Güvenle kaydet'));
    await tester.pumpAndSettle();

    expect(find.text('Sunucu adresi gerekli'), findsOneWidget);
    expect(store.saved.host, isEmpty);
  });

  testWidgets('Hesap seçici kayıtlı hesaplar arasında geçiş yapar', (
    tester,
  ) async {
    final store = _FakeStore()
      ..profiles = const [
        ProviderProfile(
          id: 'a',
          label: 'Ev',
          host: 'news.example.com',
          username: 'ev-user',
          password: 'TESTPASS123',
        ),
        ProviderProfile(
          id: 'b',
          label: 'Yedek',
          host: 'backup.example.com',
          username: 'yedek-user',
          password: 'TESTPASS123',
        ),
      ]
      ..activeId = 'a';
    _tallSurface(tester);
    await tester.pumpWithL10n(SettingsScreen(store: store));
    await tester.pumpAndSettle();

    // Aktif hesabın ("Ev") alanları forma yüklendi.
    expect(find.widgetWithText(TextFormField, 'ev-user'), findsOneWidget);

    // Seçiciyi aç (formdaki hesap-adı alanının değeri de "Ev" olduğundan
    // rastgele eşleşmeden kaçınmak için açılır düğmenin alt metni hedefli-
    // nir), ardından menüden ikinci hesabı seç.
    await tester.tap(
      find
          .descendant(
            of: find.byType(DropdownButtonFormField<String>),
            matching: find.text('Ev'),
          )
          .first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Yedek').last);
    await tester.pumpAndSettle();

    // Alanlar seçilen hesabın değerleriyle doldu.
    expect(find.widgetWithText(TextFormField, 'yedek-user'), findsOneWidget);
    expect(find.widgetWithText(TextFormField, 'ev-user'), findsNothing);

    // Kaydet seçilen hesabı günceller ve aktif yapar.
    await tester.tap(find.text('Güvenle kaydet'));
    await tester.pumpAndSettle();
    expect(store.activeId, 'b');
    expect(store.saved.host, 'backup.example.com');

    // Kayıt aktifliği değiştirir ama hesap listesi aynı kalır.
    expect(store.profiles.length, 2);
  });

  testWidgets(
    'oynatıcı varsayılanları kaydedilir ve sağlayıcı sınırı korunur',
    (tester) async {
      final providerStore = _FakeStore()
        ..profiles = const [
          ProviderProfile(
            id: 'a',
            host: 'news.example.com',
            username: 'demo',
            password: 'TESTPASS123',
            maxConnections: 24,
          ),
        ]
        ..activeId = 'a';
      final uiStore = _FakeUiPreferencesStore();
      final preferences = UiPreferencesController(uiStore)
        ..playbackDefaults = uiStore.value;
      _tallSurface(tester);
      await tester.pumpWithL10n(
        SettingsScreen(store: providerStore, uiPreferences: preferences),
      );
      await tester.pumpAndSettle();

      expect(find.widgetWithText(TextFormField, '24'), findsOneWidget);
      await tester.tap(
        find.widgetWithText(SwitchListTile, 'Düşük bellek modu'),
      );
      await tester.pumpAndSettle();
      expect(uiStore.value.lowMemory, isTrue);
      expect(find.widgetWithText(TextFormField, '24'), findsOneWidget);

      await tester.tap(find.byType(DropdownButtonFormField<int>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('10').last);
      await tester.pumpAndSettle();

      await tester.tap(
        find.widgetWithText(DropdownButtonFormField<String>, 'Video teması'),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sinema').last);
      await tester.pumpAndSettle();

      await tester.tap(
        find.widgetWithText(DropdownButtonFormField<String>, 'Ses teması'),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Gece').last);
      await tester.pumpAndSettle();

      await tester.tap(
        find.widgetWithText(
          DropdownButtonFormField<String>,
          'Altyazı yazı tipi',
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Zanzibarr Mono').last);
      await tester.pumpAndSettle();

      expect(
        uiStore.value,
        const PlaybackDefaults(
          lowMemory: true,
          seekStepSeconds: 10,
          videoPreset: 'cinema',
          audioPreset: 'night',
          subtitleFont: 'mono',
        ),
      );
      expect(uiStore.writes, isNotEmpty);
    },
  );

  testWidgets('TMDB ve OMDb anahtarları metadata deposuna kaydedilir', (
    tester,
  ) async {
    final metadataStore = _FakeMetadataStore();
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), metadataStore: metadataStore),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, 'TMDB API anahtarı'),
      'tmdb-test-key',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'OMDb API anahtarı (isteğe bağlı)'),
      'omdb-test-key',
    );
    await tester.tap(find.text('Metadata ayarlarını kaydet'));
    await tester.pumpAndSettle();

    expect(metadataStore.writes.single.tmdbApiKey, 'tmdb-test-key');
    expect(metadataStore.writes.single.omdbApiKey, 'omdb-test-key');
    expect(metadataStore.settings.isActive, isTrue);
    expect(find.text('Ayarlar güvenli depoya kaydedildi.'), findsOneWidget);
  });

  testWidgets('metadata yazma hatasında yanlış başarı mesajı gösterilmez', (
    tester,
  ) async {
    final metadataStore = _FakeMetadataStore()
      ..error = StateError('write_failed');
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), metadataStore: metadataStore),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, 'TMDB API anahtarı'),
      'tmdb-test-key',
    );
    await tester.tap(find.text('Metadata ayarlarını kaydet'));
    await tester.pumpAndSettle();

    expect(metadataStore.writes, isEmpty);
    expect(find.textContaining('Kaydedilemedi:'), findsOneWidget);
    expect(find.text('Ayarlar güvenli depoya kaydedildi.'), findsNothing);
  });

  testWidgets('harici oynatıcı seçimi kalıcı tercihlere yazılır', (
    tester,
  ) async {
    final uiStore = _FakeUiPreferencesStore();
    final preferences = UiPreferencesController(uiStore)
      ..playbackDefaults = uiStore.value;
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(
        store: _FakeStore(),
        uiPreferences: preferences,
        externalPlayersLoader: () async => const [
          ExternalPlayerApp(
            label: 'Just Player',
            packageName: 'com.example.justplayer',
          ),
          ExternalPlayerApp(label: 'VLC', packageName: 'org.videolan.vlc'),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.widgetWithText(DropdownButtonFormField<String>, 'Harici oynatıcı'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Just Player').last);
    await tester.pumpAndSettle();

    expect(uiStore.value.externalPlayerPackage, 'com.example.justplayer');
    expect(uiStore.writes, isNotEmpty);
  });

  testWidgets('kaldırılan harici oynatıcı dahili gibi gösterilmez', (
    tester,
  ) async {
    final uiStore = _FakeUiPreferencesStore()
      ..value = const PlaybackDefaults(
        externalPlayerPackage: 'com.removed.player',
      );
    final preferences = UiPreferencesController(uiStore)
      ..playbackDefaults = uiStore.value;
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(
        store: _FakeStore(),
        uiPreferences: preferences,
        externalPlayersLoader: () async => const [
          ExternalPlayerApp(label: 'VLC', packageName: 'org.videolan.vlc'),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('com.removed.player (kullanılamıyor)'), findsOneWidget);
    expect(uiStore.value.externalPlayerPackage, 'com.removed.player');
  });

  testWidgets('RAR sonuçlarını gizleme tercihi kalıcı kaydedilir', (
    tester,
  ) async {
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    final memory = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
          final key = args['key'] as String?;
          switch (call.method) {
            case 'read':
              return memory[key];
            case 'write':
              memory[key!] = args['value'] as String;
              return null;
            case 'delete':
              memory.remove(key);
              return null;
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
    final store = SearchPreferencesStore();
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(
        store: _FakeStore(),
        uiPreferences: turkishUiPreferences(),
        searchPreferencesStore: store,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.widgetWithText(SwitchListTile, 'RAR sonuçlarını gizle'),
    );
    await tester.pumpAndSettle();
    expect(memory['search.hideRarResults'], 'true');
    expect(await store.loadHideRarResults(), isTrue);
  });

  testWidgets(
    'web ayar QR kodu activeUrl ile üretilir ve loopbackte gösterilmez',
    (tester) async {
      final previousUrl = WebSettingsServer.shared.activeUrl;
      final previousError = WebSettingsServer.shared.activeError;
      addTearDown(() {
        WebSettingsServer.shared.activeUrl = previousUrl;
        WebSettingsServer.shared.activeError = previousError;
      });
      const url = 'http://192.168.1.20:8099/?t=TESTTOKEN';
      WebSettingsServer.shared.activeUrl = url;
      _tallSurface(tester);
      await tester.pumpWithL10n(SettingsScreen(store: _FakeStore()));
      await tester.pumpAndSettle();

      expect(webSettingsQrPayload(url), url);
      expect(find.byType(QrImageView), findsOneWidget);
      expect(find.text(url), findsOneWidget);

      WebSettingsServer.shared.activeUrl = 'http://127.0.0.1:8099/?t=TESTTOKEN';
      expect(webSettingsQrPayload(WebSettingsServer.shared.activeUrl), isNull);
      expect(
        webSettingsQrPayload('http://localhost:8099/?t=TESTTOKEN'),
        isNull,
      );
      expect(
        webSettingsQrPayload('http://LOCALHOST:8099/?t=TESTTOKEN'),
        isNull,
      );
      expect(webSettingsQrPayload('http://[::1]:8099/?t=TESTTOKEN'), isNull);
      await tester.pumpWithL10n(SettingsScreen(store: _FakeStore()));
      await tester.pumpAndSettle();
      expect(find.byType(QrImageView), findsNothing);
      expect(
        find.textContaining('Kullanılabilir yerel ağ adresi'),
        findsOneWidget,
      );

      WebSettingsServer.shared.activeUrl = null;
      await tester.pumpWithL10n(SettingsScreen(store: _FakeStore()));
      await tester.pumpAndSettle();
      expect(find.byType(QrImageView), findsNothing);
    },
  );

  testWidgets('özel User-Agent ayar ekranından kaydedilir ve sıfırlanır', (
    tester,
  ) async {
    final store = _FakeHttpUserAgentStore();
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), httpUserAgentStore: store),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, 'Özel User-Agent'),
      '  ExamplePlayer/4.2 (TV)  ',
    );
    await tester.tap(find.text('User-Agent\'i kaydet'));
    await tester.pumpAndSettle();
    expect(store.writes.single, 'ExamplePlayer/4.2 (TV)');
    expect(find.text('Ayarlar güvenli depoya kaydedildi.'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextFormField, 'Özel User-Agent'),
      '',
    );
    await tester.tap(find.text('User-Agent\'i kaydet'));
    await tester.pumpAndSettle();
    expect(store.writes.last, isEmpty);
  });
}
