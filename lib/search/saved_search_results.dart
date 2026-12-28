import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

import '../src/rust/api/search.dart';

/// A saved search-result reference, not a cached NZB. Signed URLs can carry
/// credentials, so the whole record stays in OS secure storage.
class SavedSearchResult {
  const SavedSearchResult({required this.item, this.providerProfileId = ''});

  final SearchItemDto item;

  /// NNTP profile that produced the Easynews search result. Indexer results
  /// keep their origin in [SearchItemDto.sourceId]. No password is stored here.
  final String providerProfileId;

  String get identity => '${item.source}|${item.sourceId}|${item.nzbUrl}';

  Map<String, Object?> toJson() => {
    'providerProfileId': providerProfileId,
    'item': {
      'title': item.title,
      'nzbUrl': item.nzbUrl,
      'infoUrl': item.infoUrl,
      'sizeBytes': item.sizeBytes?.toString(),
      'publishedEpochSecs': item.publishedEpochSecs?.toString(),
      'badges': item.badges,
      'mediaKind': item.mediaKind,
      'season': item.season,
      'episode': item.episode,
      'year': item.year,
      'group': item.group,
      'source': item.source,
      'sourceId': item.sourceId,
    },
  };

  static SavedSearchResult? fromJson(Object? json) {
    if (json is! Map) return null;
    final rawItem = json['item'];
    if (rawItem is! Map) return null;
    final title = rawItem['title'];
    final nzbUrl = rawItem['nzbUrl'];
    if (title is! String || nzbUrl is! String || nzbUrl.isEmpty) return null;
    BigInt? bigInt(Object? value) =>
        value is String && value.isNotEmpty ? BigInt.tryParse(value) : null;
    int? integer(Object? value) => value is num ? value.toInt() : null;
    String? text(Object? value) => value is String ? value : null;
    final source = rawItem['source'];
    return SavedSearchResult(
      providerProfileId: json['providerProfileId'] is String
          ? json['providerProfileId'] as String
          : '',
      item: SearchItemDto(
        title: title,
        nzbUrl: nzbUrl,
        infoUrl: text(rawItem['infoUrl']),
        sizeBytes: bigInt(rawItem['sizeBytes']),
        publishedEpochSecs:
            rawItem['publishedEpochSecs'] is String &&
                (rawItem['publishedEpochSecs'] as String).isNotEmpty
            ? PlatformInt64Util.from(
                int.parse(rawItem['publishedEpochSecs'] as String),
              )
            : null,
        badges: rawItem['badges'] is List
            ? (rawItem['badges'] as List).whereType<String>().toList()
            : const [],
        mediaKind: rawItem['mediaKind'] is String
            ? rawItem['mediaKind'] as String
            : 'other',
        season: integer(rawItem['season']),
        episode: integer(rawItem['episode']),
        year: integer(rawItem['year']),
        group: text(rawItem['group']),
        source: source is String ? source : 'indexer',
        sourceId: rawItem['sourceId'] is String
            ? rawItem['sourceId'] as String
            : '',
      ),
    );
  }
}

class SavedSearchResultsStore {
  SavedSearchResultsStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;
  static const _key = 'search.savedResults.v1';
  static const maxEntries = 100;

  /// All store instances share the same secure-storage key. Serialize their
  /// read-modify-write cycles across screens as well as within one screen.
  static Future<void> _writeTail = Future<void>.value();

  Future<List<SavedSearchResult>> load() async {
    final raw = await _storage.read(key: _key);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .map(SavedSearchResult.fromJson)
          .whereType<SavedSearchResult>()
          .take(maxEntries)
          .toList(growable: false);
    } on FormatException {
      return const [];
    }
  }

  Future<bool> isSaved(SearchItemDto item) async {
    final identity = '${item.source}|${item.sourceId}|${item.nzbUrl}';
    return (await load()).any((result) => result.identity == identity);
  }

  Future<void> save(SearchItemDto item, {String providerProfileId = ''}) =>
      _enqueue(() async {
        final result = SavedSearchResult(
          item: item,
          providerProfileId: providerProfileId,
        );
        final updated = [
          result,
          ...(await load()).where(
            (existing) => existing.identity != result.identity,
          ),
        ].take(maxEntries).toList();
        await _storage.write(
          key: _key,
          value: jsonEncode(updated.map((entry) => entry.toJson()).toList()),
        );
      });

  Future<void> remove(SearchItemDto item) => _enqueue(() async {
    final identity = '${item.source}|${item.sourceId}|${item.nzbUrl}';
    final updated = (await load())
        .where((result) => result.identity != identity)
        .toList();
    await _storage.write(
      key: _key,
      value: jsonEncode(updated.map((entry) => entry.toJson()).toList()),
    );
  });

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final result = _writeTail.then((_) => action());
    _writeTail = result.then((_) {}, onError: (_, _) {});
    return result;
  }
}
