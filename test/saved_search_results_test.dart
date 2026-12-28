import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zanzibarr/search/saved_search_results.dart';
import 'package:zanzibarr/src/rust/api/search.dart';

const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
final _memory = <String, String>{};

void _mockStorage() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_channel, (call) async {
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
        final key = args['key'] as String?;
        switch (call.method) {
          case 'read':
            return _memory[key];
          case 'write':
            _memory[key!] = args['value'] as String;
            return null;
          case 'delete':
            _memory.remove(key);
            return null;
        }
        return null;
      });
}

SearchItemDto _item([int suffix = 0]) => SearchItemDto(
  title: 'Example Movie $suffix 2024',
  nzbUrl: 'https://indexer.example/get?id=$suffix',
  infoUrl: 'https://indexer.example/details/$suffix',
  sizeBytes: BigInt.from(9000000000 + suffix),
  publishedEpochSecs: 1700000000 + suffix,
  badges: const ['2160p', 'HEVC'],
  mediaKind: 'movie',
  season: null,
  episode: null,
  year: 2024,
  group: 'TESTGROUP',
  source: 'indexer',
  sourceId: 'profile-a',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    _memory.clear();
    _mockStorage();
  });

  test(
    'saved result JSON preserves display/download fields and BigInt values',
    () {
      final result = SavedSearchResult(
        item: _item(7),
        providerProfileId: 'provider-a',
      );
      final decoded = SavedSearchResult.fromJson(result.toJson())!;
      expect(decoded.identity, result.identity);
      expect(decoded.providerProfileId, 'provider-a');
      expect(decoded.item.sizeBytes, _item(7).sizeBytes);
      expect(decoded.item.publishedEpochSecs, _item(7).publishedEpochSecs);
      expect(decoded.item.badges, ['2160p', 'HEVC']);
      expect(decoded.item.group, 'TESTGROUP');
    },
  );

  test(
    'save deduplicates, refreshes origin and moves result to front',
    () async {
      final store = SavedSearchResultsStore();
      await store.save(_item(1), providerProfileId: 'provider-a');
      await store.save(_item(2), providerProfileId: 'provider-a');
      await store.save(_item(1), providerProfileId: 'provider-b');

      final saved = await store.load();
      expect(saved.length, 2);
      expect(saved.first.item.title, _item(1).title);
      expect(saved.first.providerProfileId, 'provider-b');
      expect(await store.isSaved(_item(1)), isTrue);

      await store.remove(_item(1));
      expect(await store.isSaved(_item(1)), isFalse);
      expect((await store.load()).single.item.title, _item(2).title);
    },
  );

  test('store caps entries and survives corrupt JSON', () async {
    final store = SavedSearchResultsStore();
    for (var i = 0; i < 105; i++) {
      await store.save(_item(i));
    }
    final saved = await store.load();
    expect(saved.length, SavedSearchResultsStore.maxEntries);
    expect(saved.first.item.title, _item(104).title);
    expect(saved.last.item.title, _item(5).title);

    _memory['search.savedResults.v1'] = '{broken';
    expect(await store.load(), isEmpty);
  });

  test(
    'parallel saves from separate store instances do not lose results',
    () async {
      final firstScreen = SavedSearchResultsStore();
      final secondScreen = SavedSearchResultsStore();
      await Future.wait([
        for (var i = 0; i < 10; i++)
          (i.isEven ? firstScreen : secondScreen).save(_item(i)),
      ]);
      expect((await firstScreen.load()).length, 10);
    },
  );
}
