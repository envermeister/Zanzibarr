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
import 'package:zanzibarr/update/update_service.dart';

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

  @override
  Future<void> saveProfile(IndexerProfile profile) async {
    final index = profiles.indexWhere((item) => item.id == profile.id);
    final updated = profiles.toList();
    if (index >= 0) {
      updated[index] = profile;
    } else {
      updated.add(profile);
    }
    profiles = updated;
  }

  @override
  Future<void> setProfileEnabled(String id, bool enabled) async {
    profiles = profiles.map((item) {
      if (item.id != id) return item;
      return IndexerProfile(
        id: item.id,
        label: item.label,
        baseUrl: item.baseUrl,
        apiKey: item.apiKey,
        enabled: enabled,
      );
    }).toList();
  }

  @override
  Future<void> deleteProfile(String id) async {
    profiles = profiles.where((item) => item.id != id).toList();
  }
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

class _FakeUpdateService extends UpdateService {
  _FakeUpdateService(this.version, this.release);

  final String version;
  final ReleaseInfo? release;
  var checks = 0;

  @override
  Future<String> currentVersion() async => version;

  @override
  Future<ReleaseInfo?> checkForUpdate({
    bool includeSkipped = false,
    bool throwOnError = false,
  }) async {
    checks++;
    return release;
  }

  @override
  bool get canAutoInstall => false;
}

ReleaseInfo _updateRelease() => const ReleaseInfo(
  tag: 'v9.9.9',
  version: '9.9.9',
  notes: 'Test release notes',
  pageUrl: 'https://example.com/release',
  assets: {},
);

class _GatedIndexerStore extends _FakeIndexerStore {
  Completer<void>? nextEnable;
  Object? nextEnableError;

  @override
  Future<void> setProfileEnabled(String id, bool enabled) {
    final gate = nextEnable;
    if (gate != null) {
      nextEnable = null;
      return gate.future.then((_) {
        final error = nextEnableError;
        nextEnableError = null;
        if (error != null) throw error;
        return super.setProfileEnabled(id, enabled);
      });
    }
    return super.setProfileEnabled(id, enabled);
  }
}

class _FakeWebSettingsServer extends WebSettingsServer {
  _FakeWebSettingsServer(this.codes);

  final List<String> codes;
  var _index = 0;
  String? _code;

  @override
  String? get activePairingCode => _code;

  @override
  Future<void> start() async {
    _code = codes[_index++ % codes.length];
    activeUrl = 'http://192.168.1.20:8099/?t=TESTTOKEN';
  }

  @override
  Future<void> stop() async {
    activeUrl = null;
    _code = null;
  }

  @override
  Future<String?> refreshPairingCode() async {
    if (activeUrl == null) return null;
    _code = codes[_index++ % codes.length];
    return _code;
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

  testWidgets('indexer profilleri ayrı kartlar olarak yönetilir', (
    tester,
  ) async {
    final indexerStore = _FakeIndexerStore()
      ..profiles = const [
        IndexerProfile(
          id: 'one',
          label: 'First indexer',
          baseUrl: 'https://one.example/api',
          apiKey: 'one-key',
        ),
        IndexerProfile(
          id: 'two',
          label: 'Second indexer',
          baseUrl: 'https://two.example/api',
          apiKey: 'two-key',
        ),
      ];
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), indexerStore: indexerStore),
    );
    await tester.pumpAndSettle();

    expect(find.text('First indexer'), findsNWidgets(2));
    expect(find.text('Second indexer'), findsOneWidget);
    expect(find.byIcon(Icons.edit_outlined), findsNWidgets(2));
    // The only remaining String dropdown is the NNTP provider editor.
    expect(find.byType(DropdownButtonFormField<String>), findsOneWidget);

    await tester.tap(find.byType(SwitchListTile).first);
    await tester.pumpAndSettle();
    expect(indexerStore.profiles.first.enabled, isFalse);

    await tester.tap(find.byIcon(Icons.delete_outline_rounded).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sil'));
    await tester.pumpAndSettle();
    expect(indexerStore.profiles.single.id, 'one');
  });

  testWidgets('kuyruktaki Save tıklama anındaki profili yazar', (tester) async {
    final gate = Completer<void>();
    final indexerStore = _GatedIndexerStore()
      ..nextEnable = gate
      ..profiles = const [
        IndexerProfile(
          id: 'a',
          baseUrl: 'https://a.example/api',
          apiKey: 'a-key',
        ),
        IndexerProfile(
          id: 'b',
          baseUrl: 'https://b.example/api',
          apiKey: 'b-key',
        ),
      ];
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), indexerStore: indexerStore),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(SwitchListTile).first);
    await tester.pump();
    await tester.tap(find.text("Indexer'ı kaydet"));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.edit_outlined).last);
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();

    final first = indexerStore.profiles.firstWhere((p) => p.id == 'a');
    final second = indexerStore.profiles.firstWhere((p) => p.id == 'b');
    expect(first.baseUrl, 'https://a.example/api');
    expect(first.apiKey, 'a-key');
    expect(first.enabled, isFalse);
    expect(second.baseUrl, 'https://b.example/api');
    expect(second.apiKey, 'b-key');
  });

  testWidgets('başka kart toggle edilirken Save aktif formu etkilemez', (
    tester,
  ) async {
    final gate = Completer<void>();
    final indexerStore = _GatedIndexerStore()
      ..nextEnable = gate
      ..profiles = const [
        IndexerProfile(
          id: 'a',
          baseUrl: 'https://a.example/api',
          apiKey: 'a-key',
        ),
        IndexerProfile(
          id: 'b',
          baseUrl: 'https://b.example/api',
          apiKey: 'b-key',
        ),
      ];
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), indexerStore: indexerStore),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.edit_outlined).last);
    await tester.pump();
    await tester.tap(find.byType(SwitchListTile).first);
    await tester.pump();
    await tester.tap(find.text("Indexer'ı kaydet"));
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();

    expect(
      indexerStore.profiles.firstWhere((p) => p.id == 'a').enabled,
      isFalse,
    );
    expect(
      indexerStore.profiles.firstWhere((p) => p.id == 'b').enabled,
      isTrue,
    );
    expect(
      indexerStore.profiles.firstWhere((p) => p.id == 'b').baseUrl,
      'https://b.example/api',
    );
    expect(
      indexerStore.profiles.firstWhere((p) => p.id == 'b').apiKey,
      'b-key',
    );
  });

  testWidgets('Save sonrası Yeni indexer seçimi completion ile bozulmaz', (
    tester,
  ) async {
    final gate = Completer<void>();
    final indexerStore = _GatedIndexerStore()
      ..nextEnable = gate
      ..profiles = const [
        IndexerProfile(
          id: 'a',
          baseUrl: 'https://a.example/api',
          apiKey: 'a-key',
        ),
      ];
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), indexerStore: indexerStore),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(SwitchListTile).first);
    await tester.pump();
    await tester.tap(find.text("Indexer'ı kaydet"));
    await tester.pump();
    await tester.tap(find.text('＋ Yeni indexer…'));
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();

    expect(
      find.widgetWithText(TextFormField, 'https://a.example/api'),
      findsNothing,
    );
    await tester.tap(find.text("Indexer'ı kaydet"));
    await tester.pumpAndSettle();
    expect(
      indexerStore.profiles.firstWhere((p) => p.id == 'a').baseUrl,
      'https://a.example/api',
    );
    expect(
      indexerStore.profiles.firstWhere((p) => p.id == 'a').apiKey,
      'a-key',
    );
  });

  testWidgets('kuyruktaki ikinci toggle Save snapshotına hemen yansır', (
    tester,
  ) async {
    final gate = Completer<void>();
    final indexerStore = _GatedIndexerStore()
      ..nextEnable = gate
      ..profiles = const [
        IndexerProfile(
          id: 'a',
          baseUrl: 'https://a.example/api',
          apiKey: 'a-key',
        ),
        IndexerProfile(
          id: 'b',
          baseUrl: 'https://b.example/api',
          apiKey: 'b-key',
        ),
      ];
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), indexerStore: indexerStore),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.edit_outlined).last);
    await tester.pump();
    await tester.tap(find.byType(SwitchListTile).first);
    await tester.pump();
    await tester.tap(find.byType(SwitchListTile).at(1));
    await tester.pump();
    await tester.tap(find.text("Indexer'ı kaydet"));
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();

    expect(
      indexerStore.profiles.firstWhere((p) => p.id == 'a').enabled,
      isFalse,
    );
    final second = indexerStore.profiles.firstWhere((p) => p.id == 'b');
    expect(second.enabled, isFalse);
    expect(second.baseUrl, 'https://b.example/api');
    expect(second.apiKey, 'b-key');
  });

  testWidgets('eski toggle completion yeni form enabled seçimini ezmez', (
    tester,
  ) async {
    final gate = Completer<void>();
    final indexerStore = _GatedIndexerStore()
      ..nextEnable = gate
      ..profiles = const [
        IndexerProfile(
          id: 'a',
          baseUrl: 'https://a.example/api',
          apiKey: 'a-key',
        ),
      ];
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), indexerStore: indexerStore),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(SwitchListTile).first);
    await tester.pump();
    await tester.tap(find.byType(SwitchListTile).at(1));
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();

    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile).at(1)).value,
      isTrue,
    );
    await tester.tap(find.text("Indexer'ı kaydet"));
    await tester.pumpAndSettle();
    expect(indexerStore.profiles.single.enabled, isTrue);
  });

  testWidgets('ilgisiz toggle başarısız işlemin rollbackını engellemez', (
    tester,
  ) async {
    final gate = Completer<void>();
    final indexerStore = _GatedIndexerStore()
      ..nextEnable = gate
      ..nextEnableError = StateError('toggle failed')
      ..profiles = const [
        IndexerProfile(
          id: 'a',
          baseUrl: 'https://a.example/api',
          apiKey: 'a-key',
        ),
        IndexerProfile(
          id: 'b',
          baseUrl: 'https://b.example/api',
          apiKey: 'b-key',
        ),
      ];
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), indexerStore: indexerStore),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(SwitchListTile).first);
    await tester.pump();
    await tester.tap(find.byType(SwitchListTile).at(1));
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();

    expect(
      indexerStore.profiles.firstWhere((p) => p.id == 'a').enabled,
      isTrue,
    );
    expect(
      indexerStore.profiles.firstWhere((p) => p.id == 'b').enabled,
      isFalse,
    );
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile).at(2)).value,
      isTrue,
    );
  });

  testWidgets('kapanan ekranın kuyruktaki Save işlemi başlamaz', (
    tester,
  ) async {
    final gate = Completer<void>();
    final indexerStore = _GatedIndexerStore()
      ..nextEnable = gate
      ..profiles = const [
        IndexerProfile(
          id: 'a',
          baseUrl: 'https://a.example/api',
          apiKey: 'a-key',
        ),
      ];
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), indexerStore: indexerStore),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(SwitchListTile).first);
    await tester.pump();
    await tester.tap(find.text("Indexer'ı kaydet"));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    gate.complete();
    await tester.pumpAndSettle();

    expect(indexerStore.profiles.single.baseUrl, 'https://a.example/api');
    expect(indexerStore.profiles.single.apiKey, 'a-key');
    expect(indexerStore.profiles.single.enabled, isFalse);
    expect(tester.takeException(), isNull);
  });

  test('native TV yalnız sürümü gösterir, OTA düğmesini gizler', () {
    expect(showSettingsUpdateCheck('tizen'), isFalse);
    expect(showSettingsUpdateCheck('webos'), isFalse);
    expect(showSettingsUpdateCheck(), isTrue);
  });

  testWidgets('kurulu sürüm ve güncelleme diyalogu gösterilir', (tester) async {
    final updateService = _FakeUpdateService('2.5.0', _updateRelease());
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), updateService: updateService),
    );
    await tester.pumpAndSettle();

    expect(find.text('Zanzibarr v2.5.0'), findsOneWidget);
    await tester.tap(find.text('Güncellemeleri denetle'));
    await tester.pumpAndSettle();

    expect(updateService.checks, 1);
    expect(find.text('Güncelleme mevcut'), findsOneWidget);
    expect(find.text('Test release notes'), findsOneWidget);
  });

  testWidgets('yeni sürüm yoksa güncel durum mesajı gösterilir', (
    tester,
  ) async {
    final updateService = _FakeUpdateService('2.5.0', null);
    _tallSurface(tester);
    await tester.pumpWithL10n(
      SettingsScreen(store: _FakeStore(), updateService: updateService),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Güncellemeleri denetle'));
    await tester.pumpAndSettle();
    expect(find.text('En güncel sürümü kullanıyorsunuz.'), findsOneWidget);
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

    // Seçim yalnız formu değiştirir; aktif yayın hesabı henüz aynıdır.
    expect(store.activeId, 'a');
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

  testWidgets(
    'web pairing kodu yenilenir, loopbackte kalır ve stop ile silinir',
    (tester) async {
      final server = _FakeWebSettingsServer(['123456', '654321']);
      await server.start();
      addTearDown(() => server.stop());

      _tallSurface(tester);
      await tester.pumpWithL10n(
        SettingsScreen(store: _FakeStore(), webServer: server),
      );
      await tester.pumpAndSettle();

      expect(find.byType(QrImageView), findsOneWidget);
      expect(find.text('Eşleştirme kodu'), findsOneWidget);
      expect(find.text('123456'), findsOneWidget);
      expect(webSettingsQrPayload(server.activeUrl), isNot(contains('123456')));

      await tester.tap(find.text('Yeni kod'));
      await tester.pump();
      expect(find.text('654321'), findsOneWidget);
      expect(find.text('123456'), findsNothing);

      server.activeUrl = 'http://127.0.0.1:8099/?t=TESTTOKEN';
      await tester.pumpWithL10n(
        SettingsScreen(store: _FakeStore(), webServer: server),
      );
      await tester.pumpAndSettle();
      expect(find.byType(QrImageView), findsNothing);
      expect(find.text('654321'), findsOneWidget);

      await server.stop();
      await tester.pumpWithL10n(
        SettingsScreen(store: _FakeStore(), webServer: server),
      );
      await tester.pumpAndSettle();
      expect(find.byType(QrImageView), findsNothing);
      expect(find.text('654321'), findsNothing);
      expect(find.text('Eşleştirme kodu'), findsNothing);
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
