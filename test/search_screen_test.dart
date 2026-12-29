import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zanzibarr/player/media_preferences.dart';
import 'package:zanzibarr/player/playback_tabs.dart';
import 'package:zanzibarr/search/saved_search_results.dart';
import 'package:zanzibarr/search/search_history.dart';
import 'package:zanzibarr/search/search_screen.dart';
import 'package:zanzibarr/settings/indexer_settings.dart';
import 'package:zanzibarr/settings/provider_settings.dart';
import 'package:zanzibarr/settings/search_preferences.dart';
import 'package:zanzibarr/settings/settings_changes.dart';
import 'package:zanzibarr/src/rust/api/easynews.dart' show EasynewsConfigDto;
import 'package:zanzibarr/src/rust/api/health.dart';
import 'package:zanzibarr/src/rust/api/search.dart';
import 'package:zanzibarr/src/rust/api/streaming.dart' show ProviderConfigDto;

import 'l10n_test_helper.dart';

/// Gerçek secure storage yerine sabit ayar döndüren sahte depo.
class _FakeIndexerStore extends IndexerSettingsStore {
  _FakeIndexerStore(this.settings);

  final IndexerSettings settings;

  /// Ekran çoklu indexer API'siyle (loadProfiles) çalışır; sahte depo tek
  /// profili 'default' kimliğiyle sunar. Eksik ayar hiç profil vermez.
  @override
  Future<List<IndexerProfile>> loadProfiles() async {
    if (!settings.isComplete) return const [];
    return [
      IndexerProfile(
        id: 'default',
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
      ),
    ];
  }

  @override
  Future<IndexerSettings> load() async => settings;
}

/// Sağlayıcı ayarları için aynı desenli sahte depo (ön kontrol testleri).
class _FakeProviderStore extends ProviderSettingsStore {
  _FakeProviderStore(this.settings);

  final ProviderSettings settings;

  @override
  Future<ProviderSettings> load() async => settings;

  @override
  Future<List<ProviderProfile>> loadProfiles() async => settings.isComplete
      ? [
          ProviderProfile(
            id: 'default',
            host: settings.host,
            port: settings.port,
            username: settings.username,
            password: settings.password,
            maxConnections: settings.maxConnections,
          ),
        ]
      : const [];

  @override
  Future<String?> activeProfileId() async =>
      settings.isComplete ? 'default' : null;
}

class _MutableIndexerProfilesStore extends IndexerSettingsStore {
  _MutableIndexerProfilesStore(this.profiles);

  List<IndexerProfile> profiles;

  @override
  Future<List<IndexerProfile>> loadProfiles() async => List.of(profiles);
}

class _GatedIndexerProfilesStore extends _MutableIndexerProfilesStore {
  _GatedIndexerProfilesStore(super.profiles);

  Completer<List<IndexerProfile>>? nextLoad;

  @override
  Future<List<IndexerProfile>> loadProfiles() {
    final gate = nextLoad;
    if (gate != null) {
      nextLoad = null;
      return gate.future;
    }
    return super.loadProfiles();
  }
}

class _ProviderProfilesStore extends ProviderSettingsStore {
  _ProviderProfilesStore(this.profiles, {this.activeId});

  final List<ProviderProfile> profiles;
  String? activeId;

  @override
  Future<List<ProviderProfile>> loadProfiles() async => profiles;

  @override
  Future<String?> activeProfileId() async =>
      activeId ?? (profiles.isEmpty ? null : profiles.first.id);

  @override
  Future<ProviderSettings> load() async {
    if (profiles.isEmpty) return const ProviderSettings();
    final id = await activeProfileId();
    return profiles
        .firstWhere((profile) => profile.id == id, orElse: () => profiles.first)
        .settings;
  }
}

const _secureChannel = MethodChannel(
  'plugins.it_nomads.com/flutter_secure_storage',
);
final _secureMemory = <String, String>{};

void _mockSecureStorage() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_secureChannel, (call) async {
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
        final key = args['key'] as String?;
        switch (call.method) {
          case 'read':
            return _secureMemory[key];
          case 'write':
            _secureMemory[key!] = args['value'] as String;
            return null;
          case 'delete':
            _secureMemory.remove(key);
            return null;
        }
        return null;
      });
}

final _completeStore = _FakeIndexerStore(
  const IndexerSettings(baseUrl: 'https://indexer.example', apiKey: 'anahtar'),
);

final _completeProviderStore = _FakeProviderStore(
  const ProviderSettings(
    host: 'news.example.com',
    username: 'kullanici',
    password: 'TESTPASS123',
    maxConnections: 10,
  ),
);

SearchItemDto _movieItem() => SearchItemDto(
  title: 'Bir.Film.2024.2160p.WEB-DL.DV.HEVC-GRP',
  source: 'indexer',
  sourceId: 'default',
  nzbUrl: 'https://indexer.example/getnzb/1',
  sizeBytes: BigInt.from(6979321856), // 6,5 GB
  publishedEpochSecs:
      DateTime.now()
          .subtract(const Duration(days: 10))
          .millisecondsSinceEpoch ~/
      1000,
  badges: const ['2160p', 'HEVC', 'DV'],
  mediaKind: 'movie',
  year: 2024,
);

SearchItemDto _tvItem() => SearchItemDto(
  title: 'Bir.Dizi.S01E02.1080p.WEB-GRP',
  source: 'indexer',
  sourceId: 'default',
  nzbUrl: 'https://indexer.example/getnzb/2',
  sizeBytes: BigInt.from(734003200), // 700 MB
  badges: const ['1080p'],
  mediaKind: 'tv',
  season: 1,
  episode: 2,
);

SearchItemDto _rarItem([int suffix = 0]) => SearchItemDto(
  title: 'Rar.Set.$suffix.1080p.WEB-GRP',
  source: 'indexer',
  sourceId: 'default',
  nzbUrl: 'https://indexer.example/getnzb/rar/$suffix',
  sizeBytes: BigInt.from(734003200),
  badges: const ['1080p'],
  mediaKind: 'movie',
);

Future<SearchPreferencesStore> _searchPreferences(bool enabled) async {
  final store = SearchPreferencesStore();
  await store.saveHideRarResults(enabled);
  return store;
}

NzbHealthDto _goodHealth() => NzbHealthDto(
  status: 'good',
  sampledArticles: 1,
  missingArticles: 0,
  erroredSamples: 0,
  estimatedMissingArticles: BigInt.zero,
  targetArticleCount: BigInt.one,
  targetFileCount: 1,
  archiveVolumes: 0,
  volumeGaps: 0,
  headMissing: false,
  par2Present: false,
  par2RecoveryBlocks: 0,
);

/// Sabit iki sonuç döndüren sahte arama.
Future<SearchPageDto> _fakeSearch({
  List<IndexerConfigDto>? indexers,
  EasynewsConfigDto? easynews,
  required String query,
  required int limit,
  required int offset,
}) async =>
    SearchPageDto(total: BigInt.from(2), items: [_movieItem(), _tvItem()]);

/// Sağlayıcı Easynews olduğunda web araması bu kimliklerle açılır.
final _easynewsProviderStore = _FakeProviderStore(
  const ProviderSettings(
    host: 'secure-eu.news.easynews.com',
    username: 'kullanici',
    password: 'TESTPASS123',
    maxConnections: 12,
  ),
);

SearchItemDto _easynewsItem() => SearchItemDto(
  title: 'Film.2024.1080p.WEB-DL-GRP',
  nzbUrl: 'easynews:h1|Film.2024.1080p.WEB-DL-GRP.mkv|sig',
  sizeBytes: BigInt.from(1610612736),
  badges: const ['1080p'],
  mediaKind: 'movie',
  source: 'easynews',
  sourceId: '',
);

Future<SearchPageDto> _fakeEasynewsSearch({
  List<IndexerConfigDto>? indexers,
  EasynewsConfigDto? easynews,
  required String query,
  required int limit,
  required int offset,
}) async => SearchPageDto(total: BigInt.from(1), items: [_easynewsItem()]);

/// In-memory saved-result store for widget tests. The real secure-storage
/// serialization and cross-instance write lock have dedicated unit tests.
class _FakeSavedResultsStore extends SavedSearchResultsStore {
  final records = <SavedSearchResult>[];

  @override
  Future<List<SavedSearchResult>> load() async => List.of(records);

  @override
  Future<void> save(SearchItemDto item, {String providerProfileId = ''}) async {
    final result = SavedSearchResult(
      item: item,
      providerProfileId: providerProfileId,
    );
    records
      ..removeWhere((existing) => existing.identity == result.identity)
      ..insert(0, result);
    if (records.length > SavedSearchResultsStore.maxEntries) {
      records.removeRange(SavedSearchResultsStore.maxEntries, records.length);
    }
  }

  @override
  Future<void> remove(SearchItemDto item) async {
    final identity = '${item.source}|${item.sourceId}|${item.nzbUrl}';
    records.removeWhere((result) => result.identity == identity);
  }
}

/// Bellek ici arama gecmisi; ekran testlerinde gercek depo yerine gecer.
class _FakeHistoryStore extends SearchHistoryStore {
  List<String> recent = [];
  List<String> saved = [];

  @override
  Future<List<String>> loadRecent() async => List.of(recent);

  @override
  Future<List<String>> loadSaved() async => List.of(saved);

  @override
  Future<void> recordSearch(String query) async {
    final entry = SearchHistoryStore.normalizeQuery(query);
    if (entry.isEmpty) return;
    recent = [entry, ...recent.where((q) => q != entry)].take(20).toList();
  }

  @override
  Future<void> clearRecent() async => recent = [];

  @override
  Future<void> saveSearch(String query) async {
    final entry = SearchHistoryStore.normalizeQuery(query);
    if (entry.isEmpty) return;
    saved = [entry, ...saved.where((q) => q != entry)].take(20).toList();
  }

  @override
  Future<void> removeSaved(String query) async {
    final entry = SearchHistoryStore.normalizeQuery(query);
    saved = saved.where((q) => q != entry).toList();
  }
}

Future<void> _enterQueryAndSearch(WidgetTester tester, String query) async {
  await tester.enterText(find.byType(TextField), query);
  await tester.tap(find.widgetWithIcon(IconButton, Icons.search_rounded));
  await tester.pumpAndSettle();
}

Future<void> _enterQueryAndSearchWithoutSettle(
  WidgetTester tester,
  String query,
) async {
  await tester.enterText(find.byType(TextField), query);
  await tester.tap(find.widgetWithIcon(IconButton, Icons.search_rounded));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    _secureMemory.clear();
    _mockSecureStorage();
  });
  testWidgets('Arama sonuçları rozet, boyut, yaş ve toplam ile listeleniyor', (
    tester,
  ) async {
    await tester.pumpWithL10n(
      SearchScreen(store: _completeStore, searchFn: _fakeSearch),
    );
    await tester.pumpAndSettle();

    // Henüz arama yapılmadan ipucu görünür.
    expect(
      find.text("Indexer'ınızda aramak için bir sürüm adı yazın."),
      findsOneWidget,
    );

    await _enterQueryAndSearch(tester, 'film');

    expect(find.text('Bir.Film.2024.2160p.WEB-DL.DV.HEVC-GRP'), findsOneWidget);
    expect(find.text('Bir.Dizi.S01E02.1080p.WEB-GRP'), findsOneWidget);
    expect(find.text('2160p'), findsOneWidget);
    expect(find.text('HEVC'), findsOneWidget);
    expect(find.text('1080p'), findsOneWidget);
    expect(find.text('6.5 GB'), findsOneWidget);
    expect(find.text('700 MB'), findsOneWidget);
    expect(find.text('10 g'), findsOneWidget);
    expect(find.text('2024'), findsOneWidget);
    expect(find.text('2 sonuç'), findsOneWidget);
  });

  testWidgets('web kaydı arama yapılandırmasını canlı yeniler', (tester) async {
    final indexerStore = _MutableIndexerProfilesStore(const [
      IndexerProfile(
        id: 'old',
        baseUrl: 'https://old-indexer.example/api',
        apiKey: 'old-key',
      ),
    ]);
    final providerProfiles = <ProviderProfile>[
      const ProviderProfile(
        id: 'a',
        host: 'old-news.example',
        username: 'old-user',
        password: 'TESTPASS123',
      ),
    ];
    final providerStore = _ProviderProfilesStore(
      providerProfiles,
      activeId: 'a',
    );
    List<IndexerConfigDto>? usedIndexers;
    await tester.pumpWithL10n(
      SearchScreen(
        store: indexerStore,
        providerStore: providerStore,
        searchFn:
            ({
              indexers,
              easynews,
              required query,
              required limit,
              required offset,
            }) async {
              usedIndexers = indexers;
              return _fakeSearch(
                indexers: indexers,
                easynews: easynews,
                query: query,
                limit: limit,
                offset: offset,
              );
            },
        downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/a.nzb',
        healthFn: (config, path) async => _goodHealth(),
      ),
    );
    await tester.pumpAndSettle();

    indexerStore.profiles = const [
      IndexerProfile(
        id: 'new',
        baseUrl: 'https://new-indexer.example/api',
        apiKey: 'new-key',
      ),
    ];
    providerProfiles
      ..clear()
      ..add(
        const ProviderProfile(
          id: 'b',
          host: 'new-news.example',
          username: 'new-user',
          password: 'TESTPASS123',
        ),
      );
    providerStore.activeId = 'b';
    settingsRevision.value++;
    await tester.pumpAndSettle();
    await _enterQueryAndSearch(tester, 'film');

    expect(usedIndexers?.single.baseUrl, 'https://new-indexer.example/api');
    expect(usedIndexers?.single.apiKey, 'new-key');
  });

  testWidgets('covered route da revision korunur ve health sweep başlamaz', (
    tester,
  ) async {
    final indexerStore = _MutableIndexerProfilesStore(const [
      IndexerProfile(
        id: 'old',
        baseUrl: 'https://old-indexer.example/api',
        apiKey: 'old-key',
      ),
    ]);
    List<IndexerConfigDto>? usedIndexers;
    var healthCalls = 0;
    await tester.pumpWithL10n(
      SearchScreen(
        store: indexerStore,
        providerStore: _completeProviderStore,
        searchFn:
            ({
              indexers,
              easynews,
              required query,
              required limit,
              required offset,
            }) async {
              usedIndexers = indexers;
              return _fakeSearch(
                indexers: indexers,
                easynews: easynews,
                query: query,
                limit: limit,
                offset: offset,
              );
            },
        downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/a.nzb',
        healthFn: (config, path) async {
          healthCalls++;
          return _goodHealth();
        },
      ),
    );
    await tester.pumpAndSettle();
    await _enterQueryAndSearch(tester, 'old');
    expect(usedIndexers?.single.baseUrl, 'https://old-indexer.example/api');
    final initialHealthCalls = healthCalls;

    final navigator = Navigator.of(tester.element(find.byType(SearchScreen)));
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Covered')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    indexerStore.profiles = const [
      IndexerProfile(
        id: 'new',
        baseUrl: 'https://new-indexer.example/api',
        apiKey: 'new-key',
      ),
    ];
    settingsRevision.value++;
    await tester.pumpAndSettle();
    expect(healthCalls, initialHealthCalls);

    navigator.pop();
    await tester.pumpAndSettle();
    await _enterQueryAndSearch(tester, 'new');
    expect(usedIndexers?.single.baseUrl, 'https://new-indexer.example/api');
  });

  testWidgets(
    'covered initialQuery arama ve health üretmez, dönüşte devam eder',
    (tester) async {
      var searchCalls = 0;
      var healthCalls = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          providerStore: _completeProviderStore,
          initialQuery: 'catalog',
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) {
                searchCalls++;
                return _fakeSearch(
                  indexers: indexers,
                  easynews: easynews,
                  query: query,
                  limit: limit,
                  offset: offset,
                );
              },
          downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/a.nzb',
          healthFn: (config, path) async {
            healthCalls++;
            return _goodHealth();
          },
        ),
      );
      await tester.pumpAndSettle();
      final initialSearchCalls = searchCalls;
      final initialHealthCalls = healthCalls;
      expect(initialSearchCalls, 1);
      expect(initialHealthCalls, greaterThan(0));

      final navigator = Navigator.of(tester.element(find.byType(SearchScreen)));
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Covered')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      settingsRevision.value++;
      await tester.pumpAndSettle();

      expect(searchCalls, initialSearchCalls);
      expect(healthCalls, initialHealthCalls);

      navigator.pop();
      await tester.pumpAndSettle();
      expect(searchCalls, initialSearchCalls + 1);
      expect(healthCalls, greaterThan(initialHealthCalls));
    },
  );

  testWidgets('uçuştaki arama covered tamamlanınca health beklemede kalır', (
    tester,
  ) async {
    final result = Completer<SearchPageDto>();
    var healthCalls = 0;
    await tester.pumpWithL10n(
      SearchScreen(
        store: _completeStore,
        providerStore: _completeProviderStore,
        searchFn:
            ({
              indexers,
              easynews,
              required query,
              required limit,
              required offset,
            }) => result.future,
        downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/a.nzb',
        healthFn: (config, path) async {
          healthCalls++;
          return _goodHealth();
        },
      ),
    );
    await tester.pumpAndSettle();
    await _enterQueryAndSearchWithoutSettle(tester, 'flight');

    final navigator = Navigator.of(tester.element(find.byType(SearchScreen)));
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Covered')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    result.complete(
      SearchPageDto(total: BigInt.two, items: [_movieItem(), _tvItem()]),
    );
    await tester.pumpAndSettle();
    expect(healthCalls, 0);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(healthCalls, 2);
  });

  testWidgets('yavaş eski okuma yeni indexer kaydını ezmez', (tester) async {
    final oldProfiles = Completer<List<IndexerProfile>>();
    final indexerStore = _GatedIndexerProfilesStore(const [
      IndexerProfile(
        id: 'old',
        baseUrl: 'https://old-indexer.example/api',
        apiKey: 'old-key',
      ),
    ])..nextLoad = oldProfiles;
    List<IndexerConfigDto>? usedIndexers;
    await tester.pumpWithL10n(
      SearchScreen(
        store: indexerStore,
        searchFn:
            ({
              indexers,
              easynews,
              required query,
              required limit,
              required offset,
            }) async {
              usedIndexers = indexers;
              return _fakeSearch(
                indexers: indexers,
                easynews: easynews,
                query: query,
                limit: limit,
                offset: offset,
              );
            },
      ),
    );

    indexerStore.profiles = const [
      IndexerProfile(
        id: 'new',
        baseUrl: 'https://new-indexer.example/api',
        apiKey: 'new-key',
      ),
    ];
    settingsRevision.value++;
    await tester.pump();
    oldProfiles.complete(const [
      IndexerProfile(
        id: 'old',
        baseUrl: 'https://old-indexer.example/api',
        apiKey: 'old-key',
      ),
    ]);
    await tester.pumpAndSettle();
    await _enterQueryAndSearch(tester, 'new');

    expect(usedIndexers?.single.baseUrl, 'https://new-indexer.example/api');
    expect(usedIndexers?.single.apiKey, 'new-key');
  });

  testWidgets(
    'Öğeye dokununca downloadFn çağrılır ve onDownloaded tetiklenir',
    (tester) async {
      IndexerConfigDto? usedConfig;
      String? usedUrl;
      String? usedName;
      String? downloadedPath;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          downloadFn: (config, nzbUrl, suggestedName) async {
            usedConfig = config;
            usedUrl = nzbUrl;
            usedName = suggestedName;
            return '/tmp/indirilen.nzb';
          },
          onDownloaded: (path) => downloadedPath = path,
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      await tester.tap(find.text('Bir.Film.2024.2160p.WEB-DL.DV.HEVC-GRP'));
      await tester.pumpAndSettle();

      expect(usedConfig?.baseUrl, 'https://indexer.example');
      expect(usedConfig?.apiKey, 'anahtar');
      expect(usedUrl, 'https://indexer.example/getnzb/1');
      expect(usedName, 'Bir.Film.2024.2160p.WEB-DL.DV.HEVC-GRP');
      expect(downloadedPath, '/tmp/indirilen.nzb');
    },
  );

  testWidgets('Sağ tık yeni sekme indirme akışını çalıştırır', (tester) async {
    PlaybackTabsCoordinator.enable();
    addTearDown(PlaybackTabsCoordinator.reset);
    String? downloadedPath;
    await tester.pumpWithL10n(
      SearchScreen(
        store: _completeStore,
        searchFn: _fakeSearch,
        downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/new-tab.nzb',
        onDownloaded: (path) => downloadedPath = path,
      ),
    );
    await tester.pumpAndSettle();
    await _enterQueryAndSearch(tester, 'film');

    await tester.tap(
      find.text('Bir.Film.2024.2160p.WEB-DL.DV.HEVC-GRP'),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('Yeni sekmede aç'), findsOneWidget);
    await tester.tap(find.text('Yeni sekmede aç'));
    await tester.pumpAndSettle();
    expect(downloadedPath, '/tmp/new-tab.nzb');
  });

  testWidgets('İndirme hatası SnackBar ile gösterilir', (tester) async {
    await tester.pumpWithL10n(
      SearchScreen(
        store: _completeStore,
        searchFn: _fakeSearch,
        downloadFn: (config, nzbUrl, suggestedName) async =>
            throw Exception('disk dolu'),
        onDownloaded: (_) {},
      ),
    );
    await tester.pumpAndSettle();
    await _enterQueryAndSearch(tester, 'film');

    await tester.tap(find.text('Bir.Dizi.S01E02.1080p.WEB-GRP'));
    await tester.pumpAndSettle();

    expect(find.text('NZB indirilemedi: Exception: disk dolu'), findsOneWidget);
  });

  testWidgets('Arama hatası yeniden deneme görünümüne düşer', (tester) async {
    await tester.pumpWithL10n(
      SearchScreen(
        store: _completeStore,
        searchFn:
            ({
              indexers,
              easynews,
              required query,
              required limit,
              required offset,
            }) async => throw Exception('Indexer yanıt vermiyor'),
      ),
    );
    await tester.pumpAndSettle();
    await _enterQueryAndSearch(tester, 'film');

    expect(find.textContaining('Indexer yanıt vermiyor'), findsOneWidget);
    expect(find.text('Yeniden dene'), findsOneWidget);
  });

  testWidgets('Sonuç yoksa bilgi görünümü gösterilir', (tester) async {
    await tester.pumpWithL10n(
      SearchScreen(
        store: _completeStore,
        searchFn:
            ({
              indexers,
              easynews,
              required query,
              required limit,
              required offset,
            }) async => SearchPageDto(total: BigInt.zero, items: const []),
      ),
    );
    await tester.pumpAndSettle();
    await _enterQueryAndSearch(tester, 'olmayan');

    expect(find.text('Sonuç bulunamadı'), findsOneWidget);
  });

  testWidgets('Indexer ayarları eksikse ayarlara yönlendirme gösterilir', (
    tester,
  ) async {
    await tester.pumpWithL10n(
      SearchScreen(store: _FakeIndexerStore(const IndexerSettings())),
    );
    await tester.pumpAndSettle();

    expect(
      find.text("Önce ayarlardan indexer URL'sini ve API anahtarını girin."),
      findsOneWidget,
    );
    expect(find.text('Ayarlara git'), findsOneWidget);
  });

  group('NZB sağlık ön kontrolü', () {
    /// Sağlık raporu üretme yardımcısı (varsayılanlar "temiz" durumu).
    NzbHealthDto healthReport(
      String status, {
      int missing = 0,
      int sampled = 3,
      int par2Blocks = 0,
      bool par2Present = false,
    }) => NzbHealthDto(
      status: status,
      sampledArticles: sampled,
      missingArticles: missing,
      erroredSamples: 0,
      estimatedMissingArticles: missing > 0
          ? BigInt.from(missing * 2)
          : BigInt.zero,
      targetArticleCount: BigInt.from(6),
      targetFileCount: 1,
      archiveVolumes: 0,
      volumeGaps: 0,
      headMissing: false,
      par2Present: par2Present,
      par2RecoveryBlocks: par2Blocks,
    );

    /// pumpAndSettle'e gerek duymadan arama başlatır: askıda kalan healthFn'i
    /// olan testlerde sonsuz spinner pumpAndSettle'ı öldürür (deneyimle
    /// öğrenildi — karttaki kontrol rozeti bir animasyondur).
    Future<void> searchWithoutSettle(WidgetTester tester, String query) async {
      await tester.enterText(find.byType(TextField), query);
      await tester.tap(find.widgetWithIcon(IconButton, Icons.search_rounded));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('iyi ve eksik sonuçlar renkli rozetle belirtilir', (
      tester,
    ) async {
      ProviderConfigDto? healthConfig;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          providerStore: _completeProviderStore,
          downloadFn: (config, nzbUrl, suggestedName) async =>
              nzbUrl.contains('getnzb/1')
              ? '/tmp/bir-film.nzb'
              : '/tmp/bir-dizi.nzb',
          healthFn: (config, nzbPath) async {
            healthConfig ??= config;
            return nzbPath.contains('bir-film')
                ? healthReport('good')
                : healthReport('missing', missing: 1);
          },
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      // Tarama bitti: ilk sonuç sağlam, ikincisi eksik.
      expect(find.text('İyi'), findsOneWidget);
      expect(find.text('Eksik'), findsOneWidget);
      expect(find.byIcon(Icons.check_circle_outline_rounded), findsOneWidget);
      expect(find.byIcon(Icons.error_outline_rounded), findsOneWidget);
      // Sağlayıcı yapılandırması ön kontrole eksiksiz taşınır.
      expect(healthConfig?.host, 'news.example.com');
      expect(healthConfig?.username, 'kullanici');
      // Eksik rozetinin açıklaması: örnekleme + PAR2 yok bilgisi.
      expect(
        find.byTooltip(
          "3 örneklem article'dan 1 tanesi eksik\n"
          'Bu yayında PAR2 onarım verisi yok',
        ),
        findsOneWidget,
      );
    });

    testWidgets('onarılabilir rozeti PAR2 bilgisini taşır', (tester) async {
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          providerStore: _completeProviderStore,
          downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/a.nzb',
          healthFn: (config, nzbPath) async => healthReport(
            'repairable',
            missing: 1,
            par2Present: true,
            par2Blocks: 9,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      expect(find.text('Onarılabilir'), findsNWidgets(2));
      expect(find.byIcon(Icons.healing_rounded), findsNWidgets(2));
      expect(
        find.byTooltip(
          "3 örneklem article'dan 1 tanesi eksik\n"
          '9 PAR2 onarım bloğu mevcut',
        ),
        findsNWidgets(2),
      );
    });

    testWidgets('denetim sırasında spinner, bitince rozet gelir', (
      tester,
    ) async {
      final gate = Completer<void>();
      var healthCalls = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          providerStore: _completeProviderStore,
          downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/a.nzb',
          healthFn: (config, nzbPath) async {
            healthCalls++;
            await gate.future;
            return healthReport('good');
          },
        ),
      );
      await tester.pumpAndSettle();
      await searchWithoutSettle(tester, 'film');

      // İlk öğenin denetimi askıda: kart spinner taşıyor.
      expect(healthCalls, 1);
      expect(find.byType(CircularProgressIndicator), findsWidgets);

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('İyi'), findsNWidgets(2));
    });

    testWidgets('denetim başarısızsa rozet gösterilmez', (tester) async {
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          providerStore: _completeProviderStore,
          downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/a.nzb',
          healthFn: (config, nzbPath) async => throw Exception('sunucu yok'),
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      expect(find.text('İyi'), findsNothing);
      expect(find.text('Eksik'), findsNothing);
      expect(find.text('Onarılabilir'), findsNothing);
      expect(find.text('Riskli'), findsNothing);
    });

    testWidgets('sağlayıcı ayarları yoksa ön kontrol hiç başlamaz', (
      tester,
    ) async {
      var downloadCalls = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          providerStore: _FakeProviderStore(const ProviderSettings()),
          downloadFn: (config, nzbUrl, suggestedName) async {
            downloadCalls++;
            return '/tmp/a.nzb';
          },
          healthFn: (config, nzbPath) async => healthReport('good'),
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      // Sağlayıcı olmadan ne indirme ne denetim yapılır.
      expect(downloadCalls, 0);
      expect(find.text('İyi'), findsNothing);
    });

    testWidgets('denetimde indirilen NZB oynatımda yeniden indirilmez', (
      tester,
    ) async {
      var downloadCalls = 0;
      String? playedPath;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          providerStore: _completeProviderStore,
          downloadFn: (config, nzbUrl, suggestedName) async {
            downloadCalls++;
            return nzbUrl.contains('getnzb/1')
                ? '/tmp/bir-film.nzb'
                : '/tmp/bir-dizi.nzb';
          },
          healthFn: (config, nzbPath) async => healthReport('good'),
          onDownloaded: (path) => playedPath = path,
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      // Tarama her sonuç için bir kez indirdi.
      expect(downloadCalls, 2);

      await tester.tap(find.text('Bir.Film.2024.2160p.WEB-DL.DV.HEVC-GRP'));
      await tester.pumpAndSettle();

      // Oynatma aynı yolu yeniden kullandı: ek indirme yok.
      expect(downloadCalls, 2);
      expect(playedPath, '/tmp/bir-film.nzb');
    });

    testWidgets('oynatma başlarken kalan sağlık denetimleri durur', (
      tester,
    ) async {
      final gate = Completer<void>();
      var healthCalls = 0;
      var downloadCalls = 0;
      String? playedPath;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          providerStore: _completeProviderStore,
          downloadFn: (config, nzbUrl, suggestedName) async {
            downloadCalls++;
            return '/tmp/bir-film.nzb';
          },
          healthFn: (config, nzbPath) async {
            healthCalls++;
            await gate.future;
            return healthReport('good');
          },
          onDownloaded: (path) => playedPath = path,
        ),
      );
      await tester.pumpAndSettle();
      await searchWithoutSettle(tester, 'film');
      expect(healthCalls, 1);
      expect(downloadCalls, 1);

      await tester.tap(find.text('Bir.Film.2024.2160p.WEB-DL.DV.HEVC-GRP'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(playedPath, '/tmp/bir-film.nzb');
      expect(downloadCalls, 1, reason: 'ön kontrol NZBsi yeniden kullanılır');

      gate.complete();
      await tester.pumpAndSettle();
      expect(healthCalls, 1, reason: 'ikinci sonuç için yeni denetim başlamaz');
    });

    testWidgets(
      'düşük bellek sağlık taramasını ilk 10 birleşik sonuçla sınırlar',
      (tester) async {
        var healthCalls = 0;
        final items = List.generate(
          12,
          (index) => SearchItemDto(
            title: 'Film.$index.2024.1080p.WEB-GRP',
            source: 'indexer',
            sourceId: 'default',
            nzbUrl: 'https://indexer.example/getnzb/$index',
            sizeBytes: BigInt.from(1000),
            badges: const ['1080p'],
            mediaKind: 'movie',
          ),
        );
        await tester.pumpWithL10n(
          SearchScreen(
            store: _completeStore,
            searchFn:
                ({
                  indexers,
                  easynews,
                  required query,
                  required limit,
                  required offset,
                }) async => SearchPageDto(
                  total: BigInt.from(items.length),
                  items: items,
                ),
            providerStore: _completeProviderStore,
            downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/a.nzb',
            healthFn: (config, nzbPath) async {
              healthCalls++;
              return healthReport('good');
            },
            uiPreferences: turkishUiPreferences()
              ..playbackDefaults = const PlaybackDefaults(lowMemory: true),
          ),
        );
        await tester.pumpAndSettle();
        await _enterQueryAndSearch(tester, 'film');

        expect(healthCalls, 10);
      },
    );

    testWidgets('yeni arama gecikmiş eski denetimi geçersiz kılar', (
      tester,
    ) async {
      final firstGate = Completer<void>();
      var healthCalls = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          providerStore: _completeProviderStore,
          downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/a.nzb',
          healthFn: (config, nzbPath) async {
            healthCalls++;
            // Yalnız ilk aramanın İLK denetimi askıda: "eksik" raporuyla
            // dönecek; yeni kuşağa yazması engellenmeli.
            if (healthCalls == 1) {
              await firstGate.future;
              return healthReport('missing', missing: 1);
            }
            return healthReport('good');
          },
        ),
      );
      await tester.pumpAndSettle();
      await searchWithoutSettle(tester, 'film');

      // İlk denetim askında: spinner var, rozet yok.
      expect(find.text('İyi'), findsNothing);
      expect(find.text('Eksik'), findsNothing);

      // Yeni arama: kuşak geçersiz; yeni tarama hızlı raporlarla biter.
      await searchWithoutSettle(tester, 'yeni sorgu');
      await tester.pumpAndSettle();
      expect(find.text('İyi'), findsNWidgets(2));
      expect(find.text('Eksik'), findsNothing);

      // Gecikmiş eski görev açılırsa da yeni listeye yazamaz.
      firstGate.complete();
      await tester.pumpAndSettle();
      expect(find.text('Eksik'), findsNothing);
      expect(find.text('İyi'), findsNWidgets(2));
    });
  });

  group('Cok kaynakli arama (Easynews web arama + dedup)', () {
    testWidgets('saglayici Easynews ise web arama yapilandirmasi turetilir', (
      tester,
    ) async {
      List<IndexerConfigDto>? gotIndexers;
      EasynewsConfigDto? gotEasynews;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          providerStore: _easynewsProviderStore,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async {
                gotIndexers = indexers;
                gotEasynews = easynews;
                return _fakeSearch(
                  indexers: indexers,
                  easynews: easynews,
                  query: query,
                  limit: limit,
                  offset: offset,
                );
              },
          // Örnek kontrol taraması NZB indireceği için sahte yol enjekte
          // edilir (gerçek FRB köprüsü test ortamında asılı kalır).
          downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/a.nzb',
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      // Indexer VE Easynews ayni aramaya tasinir.
      expect(gotIndexers?.single.baseUrl, 'https://indexer.example');
      expect(gotEasynews, isNotNull);
    });

    testWidgets('saglayici easynews degilse Easynews aramaya katilmaz', (
      tester,
    ) async {
      EasynewsConfigDto? gotEasynews;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          providerStore: _completeProviderStore,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async {
                gotEasynews = easynews;
                return _fakeEasynewsSearch(
                  indexers: indexers,
                  easynews: easynews,
                  query: query,
                  limit: limit,
                  offset: offset,
                );
              },
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      expect(gotEasynews, isNull);
    });

    testWidgets('indexer yoksa Easynews tek basina arama yapar', (
      tester,
    ) async {
      List<IndexerConfigDto>? gotIndexers;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _FakeIndexerStore(const IndexerSettings()),
          providerStore: _easynewsProviderStore,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async {
                gotIndexers = indexers;
                return _fakeEasynewsSearch(
                  indexers: indexers,
                  easynews: easynews,
                  query: query,
                  limit: limit,
                  offset: offset,
                );
              },
          easynewsDownloadFn: (config, nzbUrl, suggestedName) async =>
              '/tmp/easynews.nzb',
          onDownloaded: (_) {},
        ),
      );
      await tester.pumpAndSettle();

      // Yonlendirme gorunumu yok: Easynews kaynak olarak yeterli.
      expect(find.text('Ayarlara git'), findsNothing);

      await _enterQueryAndSearch(tester, 'film');

      expect(gotIndexers, isNull);
      expect(find.text('Film.2024.1080p.WEB-DL-GRP'), findsOneWidget);
      // Kaynak cipi görünür.
      expect(find.text('Easynews'), findsOneWidget);
    });

    testWidgets('Easynews sonucu Easynews indirme yolunu kullanir', (
      tester,
    ) async {
      var indexerDownloads = 0;
      final easynewsCalls = <List<Object>>[];
      String? playedPath;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _FakeIndexerStore(const IndexerSettings()),
          providerStore: _easynewsProviderStore,
          searchFn: _fakeEasynewsSearch,
          downloadFn: (config, nzbUrl, suggestedName) async {
            indexerDownloads++;
            return '/tmp/indexer.nzb';
          },
          easynewsDownloadFn: (config, nzbUrl, suggestedName) async {
            easynewsCalls.add([nzbUrl, suggestedName]);
            return '/tmp/easynews.nzb';
          },
          onDownloaded: (path) => playedPath = path,
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      await tester.tap(find.text('Film.2024.1080p.WEB-DL-GRP'));
      await tester.pumpAndSettle();

      // Indexer indirme yolu hic kullanilmaz; Easynews referansi tasinir.
      expect(indexerDownloads, 0);
      expect(easynewsCalls, isNotEmpty);
      expect(easynewsCalls.first.first, startsWith('easynews:h1|'));
      expect(playedPath, '/tmp/easynews.nzb');
    });
  });

  group('Arama gecmisi ve kayitli aramalar', () {
    testWidgets('son ve kayitli aramalar cip olarak listelenir, cip arar', (
      tester,
    ) async {
      final history = _FakeHistoryStore()
        ..recent = ['eski film aramasi']
        ..saved = ['kayitli dizi'];
      String? searchedQuery;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async {
                searchedQuery = query;
                return _fakeSearch(
                  indexers: indexers,
                  easynews: easynews,
                  query: query,
                  limit: limit,
                  offset: offset,
                );
              },
          historyStore: history,
        ),
      );
      await tester.pumpAndSettle();

      // Bolum basliklari ve cipler gorunur; klasik ipucu gizlidir.
      expect(find.text('Son aramalar'), findsOneWidget);
      expect(find.text('Kayıtlı aramalar'), findsOneWidget);
      expect(find.text('eski film aramasi'), findsOneWidget);
      expect(find.text('kayitli dizi'), findsOneWidget);
      expect(
        find.text("Indexer'ınızda aramak için bir sürüm adı yazın."),
        findsNothing,
      );

      // Cipe dokununca sorgu alana yazilir ve arama yapilir.
      await tester.tap(find.text('kayitli dizi'));
      await tester.pumpAndSettle();
      expect(searchedQuery, 'kayitli dizi');
      expect(
        find.byType(TextField).evaluate().first.widget as TextField,
        isNotNull,
      );
    });

    testWidgets('arama yapilinca sorgu gecmise kaydedilir', (tester) async {
      final history = _FakeHistoryStore();
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          historyStore: history,
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'yeni arama');

      expect(history.recent, ['yeni arama']);
    });

    testWidgets('kaydet dugmesi sorguyu kayitli aramalara ekler', (
      tester,
    ) async {
      final history = _FakeHistoryStore();
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          historyStore: history,
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'sabit arama');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.bookmark_add_outlined));
      await tester.pumpAndSettle();

      expect(history.saved, ['sabit arama']);
      // Kayitli bolum gorunur olur (kayittan once panel hic yoktu) ve
      // kaldirma dugmesi odaklanabilir.
      expect(find.text('Kayıtlı aramalar'), findsOneWidget);
      expect(find.byTooltip('Kayıtlı aramayı kaldır'), findsOneWidget);
    });

    testWidgets('kayitli arama kaldirilir, son aramalar temizlenir', (
      tester,
    ) async {
      final history = _FakeHistoryStore()
        ..recent = ['r1', 'r2']
        ..saved = ['kayitli'];
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          historyStore: history,
        ),
      );
      await tester.pumpAndSettle();

      // Kayitliyi kaldir.
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();
      expect(history.saved, isEmpty);
      expect(find.text('kayitli'), findsNothing);

      // Son aramalari temizle.
      expect(find.byTooltip('Son aramaları temizle'), findsOneWidget);
      await tester.tap(find.byTooltip('Son aramaları temizle'));
      await tester.pumpAndSettle();
      expect(history.recent, isEmpty);
      expect(find.text('r1'), findsNothing);
      // Her iki liste bos: klasik ipucu gorunumuna donulur.
      expect(
        find.text("Indexer'ınızda aramak için bir sürüm adı yazın."),
        findsOneWidget,
      );
    });
  });

  group('RAR sonuç filtrelemesi', () {
    testWidgets('NZB içeriğindeki RAR gizlenir, 7z/video görünür kalır', (
      tester,
    ) async {
      final preferences = await _searchPreferences(true);
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchPreferencesStore: preferences,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async =>
                  SearchPageDto(items: [_movieItem(), _rarItem(), _tvItem()]),
          downloadFn: (config, nzbUrl, suggestedName) async =>
              suggestedName.contains('Rar.Set')
              ? '/tmp/rar.nzb'
              : '/tmp/video.nzb',
          nzbContainsRarFn: (path) async => path == '/tmp/rar.nzb',
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      expect(find.text(_movieItem().title), findsOneWidget);
      expect(find.text(_tvItem().title), findsOneWidget);
      expect(find.text(_rarItem().title), findsNothing);
    });

    testWidgets('düşük bellekte RAR taraması 10 sonuçla sınırlanmaz', (
      tester,
    ) async {
      final preferences = await _searchPreferences(true);
      final uiPreferences = turkishUiPreferences()
        ..playbackDefaults = const PlaybackDefaults(lowMemory: true);
      final items = [for (var i = 0; i < 11; i++) _movieItem(), _rarItem(11)];
      var healthChecks = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          providerStore: _completeProviderStore,
          uiPreferences: uiPreferences,
          searchPreferencesStore: preferences,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async => SearchPageDto(items: items),
          downloadFn: (config, nzbUrl, suggestedName) async =>
              suggestedName.contains('Rar.Set')
              ? '/tmp/rar.nzb'
              : '/tmp/video.nzb',
          nzbContainsRarFn: (path) async => path == '/tmp/rar.nzb',
          healthFn: (config, path) async {
            healthChecks++;
            return _goodHealth();
          },
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      expect(find.text(_rarItem(11).title), findsNothing);
      expect(healthChecks, lessThanOrEqualTo(10));
    });

    testWidgets('sağlayıcı yokken de RAR filtresi NZB indirir', (tester) async {
      final preferences = await _searchPreferences(true);
      var healthChecks = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          providerStore: _FakeProviderStore(const ProviderSettings()),
          searchPreferencesStore: preferences,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async => SearchPageDto(items: [_movieItem(), _rarItem()]),
          downloadFn: (config, nzbUrl, suggestedName) async =>
              suggestedName.contains('Rar.Set')
              ? '/tmp/rar.nzb'
              : '/tmp/video.nzb',
          nzbContainsRarFn: (path) async => path == '/tmp/rar.nzb',
          healthFn: (config, path) async {
            healthChecks++;
            return _goodHealth();
          },
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      expect(healthChecks, 0);
      expect(find.text(_rarItem().title), findsNothing);
      expect(find.text(_movieItem().title), findsOneWidget);
    });

    testWidgets('tarama bitmeden dokunulan RAR oynatılmaz', (tester) async {
      final preferences = await _searchPreferences(true);
      final first = Completer<bool>();
      final second = Completer<bool>();
      var calls = 0;
      String? playedPath;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchPreferencesStore: preferences,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async => SearchPageDto(items: [_rarItem(1)]),
          downloadFn: (config, nzbUrl, suggestedName) async => '/tmp/rar.nzb',
          nzbContainsRarFn: (path) {
            calls++;
            return (calls == 1 ? first : second).future;
          },
          onDownloaded: (path) => playedPath = path,
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');
      await tester.tap(find.text(_rarItem(1).title));
      second.complete(true);
      first.complete(true);
      await tester.pumpAndSettle();

      expect(calls, greaterThanOrEqualTo(2));
      expect(playedPath, isNull);
      expect(find.text(_rarItem(1).title), findsNothing);
    });

    testWidgets('RAR ayrıştırma hatasında sonuç görünür kalır', (tester) async {
      final preferences = await _searchPreferences(true);
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchPreferencesStore: preferences,
          searchFn: _fakeSearch,
          downloadFn: (config, nzbUrl, suggestedName) async =>
              '/tmp/broken.nzb',
          nzbContainsRarFn: (path) async => throw StateError('broken NZB'),
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');
      expect(find.text(_movieItem().title), findsOneWidget);
    });

    testWidgets('iki sağlık hatası sonraki RAR taramasını durdurmaz', (
      tester,
    ) async {
      final preferences = await _searchPreferences(true);
      var healthChecks = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          providerStore: _completeProviderStore,
          searchPreferencesStore: preferences,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async =>
                  SearchPageDto(items: [_movieItem(), _tvItem(), _rarItem(2)]),
          downloadFn: (config, nzbUrl, suggestedName) async =>
              suggestedName.contains('Rar.Set')
              ? '/tmp/rar.nzb'
              : '/tmp/${suggestedName.contains('Dizi') ? 'dizi' : 'film'}.nzb',
          nzbContainsRarFn: (path) async => path == '/tmp/rar.nzb',
          healthFn: (config, path) async {
            healthChecks++;
            throw StateError('provider offline');
          },
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      expect(healthChecks, 2);
      expect(find.text(_rarItem(2).title), findsNothing);
      expect(find.text(_movieItem().title), findsOneWidget);
      expect(find.text(_tvItem().title), findsOneWidget);
    });

    testWidgets('Easynews RAR sonucu dokunma yarışında da oynatılmaz', (
      tester,
    ) async {
      final preferences = await _searchPreferences(true);
      final first = Completer<bool>();
      final second = Completer<bool>();
      var calls = 0;
      String? playedPath;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _FakeIndexerStore(const IndexerSettings()),
          providerStore: _easynewsProviderStore,
          searchPreferencesStore: preferences,
          searchFn: _fakeEasynewsSearch,
          easynewsDownloadFn: (config, nzbUrl, suggestedName) async =>
              '/tmp/easynews-rar.nzb',
          nzbContainsRarFn: (path) {
            calls++;
            return (calls == 1 ? first : second).future;
          },
          healthFn: (config, path) async => _goodHealth(),
          onDownloaded: (path) => playedPath = path,
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');
      await tester.tap(find.text(_easynewsItem().title));
      second.complete(true);
      first.complete(true);
      await tester.pumpAndSettle();

      expect(calls, greaterThanOrEqualTo(2));
      expect(playedPath, isNull);
      expect(find.text(_easynewsItem().title), findsNothing);
    });

    testWidgets('RAR hatası eski aramada ek indirme veya spinner bırakmaz', (
      tester,
    ) async {
      final preferences = await _searchPreferences(true);
      final classificationStarted = Completer<void>();
      final finishClassification = Completer<void>();
      var oldResultDownloads = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          providerStore: _completeProviderStore,
          searchPreferencesStore: preferences,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async => SearchPageDto(
                items: query == 'eski'
                    ? [_movieItem(), _tvItem()]
                    : [_tvItem()],
              ),
          downloadFn: (config, nzbUrl, suggestedName) async {
            if (suggestedName == _movieItem().title) oldResultDownloads++;
            return suggestedName == _movieItem().title
                ? '/tmp/eski-film.nzb'
                : '/tmp/yeni-dizi.nzb';
          },
          nzbContainsRarFn: (path) async {
            if (path == '/tmp/eski-film.nzb') {
              if (!classificationStarted.isCompleted) {
                classificationStarted.complete();
              }
              await finishClassification.future;
              throw StateError('stale broken NZB');
            }
            return false;
          },
          healthFn: (config, path) async => _goodHealth(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'eski');
      await tester.tap(find.widgetWithIcon(IconButton, Icons.search_rounded));
      await tester.pump();
      await classificationStarted.future;

      await _enterQueryAndSearch(tester, 'yeni');
      expect(find.text('İyi'), findsOneWidget);
      finishClassification.complete();
      await tester.pumpAndSettle();

      expect(oldResultDownloads, 1);
      expect(find.text('İyi'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('gecikmeli eski RAR kontrolü yeni sonucu gizleyemez', (
      tester,
    ) async {
      final preferences = await _searchPreferences(true);
      final classificationStarted = Completer<void>();
      final finishClassification = Completer<void>();
      String? playedPath;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          providerStore: _FakeProviderStore(const ProviderSettings()),
          searchPreferencesStore: preferences,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async => SearchPageDto(
                items: query == 'eski' ? [_movieItem()] : [_tvItem()],
              ),
          downloadFn: (config, nzbUrl, suggestedName) async =>
              suggestedName == _movieItem().title
              ? '/tmp/eski.nzb'
              : '/tmp/yeni.nzb',
          nzbContainsRarFn: (path) async {
            if (path == '/tmp/eski.nzb') {
              if (!classificationStarted.isCompleted) {
                classificationStarted.complete();
              }
              await finishClassification.future;
              return true;
            }
            return false;
          },
          onDownloaded: (path) => playedPath = path,
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'eski');
      await tester.tap(find.widgetWithIcon(IconButton, Icons.search_rounded));
      await tester.pump();
      await classificationStarted.future;
      await tester.tap(find.text(_movieItem().title));
      await tester.pump();

      await _enterQueryAndSearchWithoutSettle(tester, 'yeni');
      finishClassification.complete();
      await tester.pumpAndSettle();

      expect(playedPath, isNull);
      expect(find.text(_tvItem().title), findsOneWidget);
    });

    testWidgets('gecikmeli eski RAR kontrolü yeni aramadan sonra oynatmaz', (
      tester,
    ) async {
      final preferences = await _searchPreferences(true);
      final classificationStarted = Completer<void>();
      final finishClassification = Completer<void>();
      String? playedPath;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          providerStore: _FakeProviderStore(const ProviderSettings()),
          searchPreferencesStore: preferences,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async => SearchPageDto(
                items: query == 'eski' ? [_movieItem()] : [_tvItem()],
              ),
          downloadFn: (config, nzbUrl, suggestedName) async =>
              suggestedName == _movieItem().title
              ? '/tmp/eski.nzb'
              : '/tmp/yeni.nzb',
          nzbContainsRarFn: (path) async {
            if (path == '/tmp/eski.nzb') {
              if (!classificationStarted.isCompleted) {
                classificationStarted.complete();
              }
              await finishClassification.future;
            }
            return false;
          },
          onDownloaded: (path) => playedPath = path,
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'eski');
      await tester.tap(find.widgetWithIcon(IconButton, Icons.search_rounded));
      await tester.pump();
      await classificationStarted.future;
      await tester.tap(find.text(_movieItem().title));
      await tester.pump();

      await _enterQueryAndSearchWithoutSettle(tester, 'yeni');
      finishClassification.complete();
      await tester.pumpAndSettle();

      expect(playedPath, isNull);
      expect(find.text(_tvItem().title), findsOneWidget);
    });
  });

  group('Kayıtlı arama sonuçları', () {
    testWidgets('sonuç kaydedilir, ayrı görünümde açılır ve kaldırılır', (
      tester,
    ) async {
      final savedStore = _FakeSavedResultsStore();
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          searchFn: _fakeSearch,
          savedResultsStore: savedStore,
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      await tester.tap(find.byTooltip('Arama sonucunu kaydet').first);
      await tester.pumpAndSettle();
      expect(await savedStore.isSaved(_movieItem()), isTrue);

      await tester.tap(find.byTooltip('Kayıtlı arama sonuçları'));
      await tester.pumpAndSettle();
      expect(find.text(_movieItem().title), findsOneWidget);

      await tester.tap(find.byTooltip('Kayıtlı sonucu kaldır'));
      await tester.pumpAndSettle();
      expect(await savedStore.isSaved(_movieItem()), isFalse);
      expect(find.textContaining('Henüz kayıtlı sonuç yok'), findsOneWidget);
    });

    testWidgets('kayıtlı sonuç özgün profille açılır', (tester) async {
      final savedStore = _FakeSavedResultsStore();
      await savedStore.save(_movieItem());
      String? playedPath;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          savedResultsStore: savedStore,
          downloadFn: (config, nzbUrl, suggestedName) async {
            expect(config.id, 'default');
            return '/tmp/saved-result.nzb';
          },
          onDownloaded: (path) => playedPath = path,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Kayıtlı arama sonuçları'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_movieItem().title));
      await tester.pumpAndSettle();
      expect(playedPath, '/tmp/saved-result.nzb');
    });

    testWidgets('silinen indexer profili başka hesaba yönlendirilmez', (
      tester,
    ) async {
      final savedStore = _FakeSavedResultsStore();
      await savedStore.save(_movieItem());
      var downloads = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _FakeIndexerStore(const IndexerSettings()),
          savedResultsStore: savedStore,
          downloadFn: (config, nzbUrl, suggestedName) async {
            downloads++;
            return '/tmp/should-not-open.nzb';
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Kayıtlı arama sonuçları'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_movieItem().title));
      await tester.pumpAndSettle();
      expect(downloads, 0);
      expect(
        find.textContaining('Özgün indexer profili artık yok'),
        findsOneWidget,
      );
    });

    testWidgets('silinen Easynews profili başka hesaba yönlendirilmez', (
      tester,
    ) async {
      final savedStore = _FakeSavedResultsStore();
      await savedStore.save(
        _easynewsItem(),
        providerProfileId: 'deleted-provider',
      );
      var downloads = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _completeStore,
          providerStore: _ProviderProfilesStore(const []),
          savedResultsStore: savedStore,
          easynewsDownloadFn: (config, nzbUrl, suggestedName) async {
            downloads++;
            return '/tmp/should-not-open.nzb';
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Kayıtlı arama sonuçları'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_easynewsItem().title));
      await tester.pumpAndSettle();
      expect(downloads, 0);
      expect(
        find.textContaining('Özgün Easynews sağlayıcı profili artık yok'),
        findsOneWidget,
      );
    });

    testWidgets('önbellekteki NZB silinen indexer profilini atlatamaz', (
      tester,
    ) async {
      final indexerStore = _MutableIndexerProfilesStore(const [
        IndexerProfile(
          id: 'default',
          baseUrl: 'https://indexer.example',
          apiKey: 'anahtar',
        ),
      ]);
      final savedStore = _FakeSavedResultsStore();
      var downloads = 0;
      var played = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: indexerStore,
          providerStore: _completeProviderStore,
          searchFn:
              ({
                indexers,
                easynews,
                required query,
                required limit,
                required offset,
              }) async => SearchPageDto(items: [_movieItem()]),
          savedResultsStore: savedStore,
          downloadFn: (config, nzbUrl, suggestedName) async {
            downloads++;
            return '/tmp/cached-indexer.nzb';
          },
          healthFn: (config, path) async => _goodHealth(),
          onDownloaded: (_) => played++,
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');
      await tester.tap(find.byTooltip('Arama sonucunu kaydet'));
      await tester.pumpAndSettle();
      expect(downloads, 1);

      indexerStore.profiles = const [];
      await tester.tap(find.byTooltip('Kayıtlı arama sonuçları'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_movieItem().title));
      await tester.pumpAndSettle();

      expect(played, 0);
      expect(downloads, 1);
      expect(
        find.textContaining('Özgün indexer profili artık yok'),
        findsOneWidget,
      );
    });

    testWidgets('önbellekteki NZB silinen Easynews profilini atlatamaz', (
      tester,
    ) async {
      final profiles = <ProviderProfile>[
        const ProviderProfile(
          id: 'provider-a',
          host: 'secure-eu.news.easynews.com',
          username: 'account-a',
          password: 'TESTPASS123',
        ),
      ];
      final providerStore = _ProviderProfilesStore(
        profiles,
        activeId: 'provider-a',
      );
      final savedStore = _FakeSavedResultsStore();
      var downloads = 0;
      var played = 0;
      await tester.pumpWithL10n(
        SearchScreen(
          store: _FakeIndexerStore(const IndexerSettings()),
          providerStore: providerStore,
          searchFn: _fakeEasynewsSearch,
          savedResultsStore: savedStore,
          easynewsDownloadFn: (config, nzbUrl, suggestedName) async {
            downloads++;
            return '/tmp/cached-easynews.nzb';
          },
          healthFn: (config, path) async => _goodHealth(),
          onDownloaded: (_) => played++,
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');
      await tester.tap(find.byTooltip('Arama sonucunu kaydet'));
      await tester.pumpAndSettle();
      expect(downloads, 1);

      profiles.clear();
      await tester.tap(find.byTooltip('Kayıtlı arama sonuçları'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_easynewsItem().title));
      await tester.pumpAndSettle();

      expect(played, 0);
      expect(downloads, 1);
      expect(
        find.textContaining('Özgün Easynews sağlayıcı profili artık yok'),
        findsOneWidget,
      );
    });

    testWidgets('Easynews kaydı arama anındaki profille açılır', (
      tester,
    ) async {
      final providerStore = _ProviderProfilesStore(const [
        ProviderProfile(
          id: 'provider-a',
          host: 'secure-eu.news.easynews.com',
          username: 'account-a',
          password: 'TESTPASS123',
        ),
        ProviderProfile(
          id: 'provider-b',
          host: 'secure-us.news.easynews.com',
          username: 'account-b',
          password: 'TESTPASS123',
        ),
      ], activeId: 'provider-a');
      final savedStore = _FakeSavedResultsStore();
      final downloadAccounts = <String>[];
      await tester.pumpWithL10n(
        SearchScreen(
          store: _FakeIndexerStore(const IndexerSettings()),
          providerStore: providerStore,
          searchFn: _fakeEasynewsSearch,
          savedResultsStore: savedStore,
          easynewsDownloadFn: (config, nzbUrl, suggestedName) async {
            downloadAccounts.add(config.username);
            return '/tmp/original-account.nzb';
          },
          healthFn: (config, path) async => throw StateError('offline'),
          onDownloaded: (_) {},
        ),
      );
      await tester.pumpAndSettle();
      await _enterQueryAndSearch(tester, 'film');

      // The old result set remains visible after the active account changes.
      providerStore.activeId = 'provider-b';
      await tester.tap(find.byTooltip('Arama sonucunu kaydet'));
      await tester.pumpAndSettle();
      expect((await savedStore.load()).single.providerProfileId, 'provider-a');

      // Clear transient NZB paths so reopening must resolve the saved profile.
      await tester.tap(find.byTooltip('Temizle'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Kayıtlı arama sonuçları'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_easynewsItem().title));
      await tester.pumpAndSettle();

      expect(downloadAccounts.last, 'account-a');
      expect(downloadAccounts, isNot(contains('account-b')));
    });
  });
}
