import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zanzibarr/catalog/catalog_screen.dart'
    show shelfCanScroll, shelfScrollTarget;
import 'package:zanzibarr/catalog/catalog_service.dart';
import 'package:zanzibarr/catalog/library_store.dart';
import 'package:zanzibarr/catalog/trailer_screen.dart';
import 'package:zanzibarr/metadata/metadata_service.dart'
    show MetadataSettings, MetadataSettingsStore;

class _FakeSettingsStore extends MetadataSettingsStore {
  _FakeSettingsStore(this.settings);

  MetadataSettings settings;

  @override
  Future<MetadataSettings> load() async => settings;
}

/// TMDB yanıtlarını taklit eden istemci; istenen URI'ler kaydedilir.
MockClient _tmdbClient(Map<String, Object?> body, List<Uri> seen) =>
    MockClient((request) async {
      seen.add(request.url);
      return http.Response(
        jsonEncode(body),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

Map<String, Object?> _movieJson() => {
  'id': 603,
  'media_type': 'movie',
  'title': 'Matrix',
  'original_title': 'The Matrix',
  'release_date': '1999-03-31',
  'overview': 'Rüya içinde rüya.',
  'poster_path': '/f89U3ADr1oiB1s9GkdPOEpXUk5H.jpg',
  'vote_average': 8.2,
  'vote_count': 24000,
  'runtime': 136,
  'genres': [
    {'id': 28, 'name': 'Aksiyon'},
    {'id': 878, 'name': 'Bilim Kurgu'},
  ],
  'credits': {
    'crew': [
      {'job': 'Director', 'name': 'Lana Wachowski'},
    ],
    'cast': [
      {
        'name': 'Keanu Reeves',
        'character': 'Neo',
        'profile_path': '/keanu.jpg',
      },
      {'name': 'Laurence Fishburne', 'character': 'Morpheus'},
    ],
  },
  'videos': {
    'results': [
      {
        'key': 'teaserKey',
        'site': 'YouTube',
        'type': 'Teaser',
        'name': 'Teaser',
        'official': false,
      },
      {
        'key': 'trailerKey',
        'site': 'YouTube',
        'type': 'Trailer',
        'name': 'Official Trailer',
        'official': true,
      },
      {'key': 'clipKey', 'site': 'Vimeo', 'type': 'Clip', 'name': 'Clip'},
    ],
  },
};

void main() {
  group('indexer sorgusu her zaman özgün adı kullanır', () {
    const matrix = CatalogTitle(
      tmdbId: 603,
      mediaType: 'movie',
      title: 'Matrix',
      originalTitle: 'The Matrix',
      year: 1999,
    );

    test('film: özgün ad + yıl', () {
      expect(movieIndexerQuery(matrix), 'The Matrix 1999');
    });

    test('yıl yoksa yalnız ad', () {
      const noYear = CatalogTitle(
        tmdbId: 1,
        mediaType: 'movie',
        title: 'X',
        originalTitle: 'X',
      );
      expect(movieIndexerQuery(noYear), 'X');
    });

    test('bölüm: S01E01 kodu', () {
      const show = CatalogTitle(
        tmdbId: 2261,
        mediaType: 'tv',
        title: 'Yüksek Potansiyel',
        originalTitle: 'High Potential',
      );
      expect(episodeIndexerQuery(show, 1, 1), 'High Potential S01E01');
      expect(episodeIndexerQuery(show, 2, 12), 'High Potential S02E12');
      expect(episodeCode(10, 5), 'S10E05');
    });
  });

  group('fragman kalitesi', () {
    test('biçim zinciri önce 720p ve üstünü, H.264 ile ister', () {
      expect(trailerFormat.split('/').first, contains('height>=720'));
      expect(trailerFormat.split('/').first, contains('vcodec^=avc1'));
      expect(trailerFormat, contains('height<=1080'));
      // 720p hiç yoksa alt kaliteye düşülür, yoksa video açılmaz.
      expect(trailerFormat.split('/').last, 'b');
    });

    test('720p altı önbellek yenilenir, bilinmeyen yükseklik kabul edilir', () {
      expect(trailerNeedsUpgrade(480), isTrue);
      expect(trailerNeedsUpgrade(720), isFalse);
      expect(trailerNeedsUpgrade(1080), isFalse);
      expect(trailerNeedsUpgrade(null), isFalse);
    });
  });

  group('raf kaydırma', () {
    test('tekerlek deltası kadar ilerler', () {
      expect(shelfScrollTarget(0, 500, 120), 120);
      expect(shelfScrollTarget(200, 500, -50), 150);
    });

    test('oklar yalnızca kaydırılacak yer varsa basılabilir', () {
      expect(shelfCanScroll(0, 500, forward: true), isTrue);
      expect(shelfCanScroll(500, 500, forward: true), isFalse);
      expect(shelfCanScroll(0, 500, forward: false), isFalse);
      expect(shelfCanScroll(10, 500, forward: false), isTrue);
      // Tek karelik listelerde iki ok da pasif kalır.
      expect(shelfCanScroll(0, 0, forward: true), isFalse);
      expect(shelfCanScroll(0, 0, forward: false), isFalse);
    });

    test('sınırların dışına taşmaz', () {
      expect(shelfScrollTarget(480, 500, 120), 500);
      expect(shelfScrollTarget(10, 500, -120), 0);
      expect(shelfScrollTarget(0, 0, 120), 0);
    });
  });

  group('fragman önbellek adı', () {
    test('anahtar dosya sisteminde güvenli ada çevrilir', () {
      expect(trailerCacheName('dQw4w9WgXcQ'), 'dQw4w9WgXcQ');
      expect(trailerCacheName('a/b:c d'), 'a_b_c_d');
      expect(trailerCacheName('../x'), '___x');
    });

    test('hiçbir anahtar dizin ayırıcı ya da üst dizin üretmez', () {
      for (final key in ['../../etc/passwd', r'a\b', '..', '.', 'x/y/z']) {
        final name = trailerCacheName(key);
        expect(name, isNot(contains('/')), reason: key);
        expect(name, isNot(contains(r'\')), reason: key);
        expect(name.contains('..'), isFalse, reason: key);
        expect(name, isNotEmpty, reason: key);
      }
    });
  });

  group('TMDB yanıt varyantları', () {
    test('afişsız, süresiz ve sezonsuz yanıt çöker değil', () {
      final title = CatalogTitle.fromTmdb({
        'id': 7,
        'name': 'Dizi',
        'original_name': 'Show',
        'poster_path': null,
        'backdrop_path': null,
        'runtime': null,
        'seasons': [
          {'name': 'Bozuk sezon'},
        ],
      }, mediaTypeHint: 'tv')!;
      expect(title.posterUrl(), isNull);
      expect(title.backdropUrl(), isNull);
      expect(title.runtimeMinutes, isNull);
      expect(title.seasons, isEmpty);
    });

    test('bölüm numarası olmayan bölüm atlanır', () async {
      final service = CatalogService(
        store: _FakeSettingsStore(const MetadataSettings(tmdbApiKey: 'k')),
        client: _tmdbClient({
          'episodes': [
            {'name': 'Numarasız'},
            {'episode_number': 3, 'name': 'Üçüncü'},
          ],
        }, <Uri>[]),
      );
      final episodes = await service.seasonEpisodes(1, 1, language: 'tr-TR');
      expect(episodes.map((e) => e.code), ['S01E03']);
    });
  });

  group('CatalogTitle.fromTmdb', () {
    test('film: yerelleştirilmiş ve özgün ad, türler, süre, yönetmen', () {
      final title = CatalogTitle.fromTmdb(
        _movieJson(),
        mediaTypeHint: 'movie',
      )!;
      expect(title.tmdbId, 603);
      expect(title.mediaType, 'movie');
      expect(title.title, 'Matrix');
      expect(title.originalTitle, 'The Matrix');
      expect(title.year, 1999);
      expect(title.runtimeMinutes, 136);
      expect(title.genres, ['Aksiyon', 'Bilim Kurgu']);
      expect(title.director, 'Lana Wachowski');
      expect(title.cast, ['Keanu Reeves', 'Laurence Fishburne']);
      expect(title.posterUrl(width: 342), contains('/w342/'));
      expect(movieIndexerQuery(title), 'The Matrix 1999');
    });

    test('kadro fotoğrafları ve rol adları çözülür', () {
      final title = CatalogTitle.fromTmdb(
        _movieJson(),
        mediaTypeHint: 'movie',
      )!;
      expect(title.castMembers, hasLength(2));
      expect(title.castMembers.first.name, 'Keanu Reeves');
      expect(title.castMembers.first.character, 'Neo');
      expect(title.castMembers.first.profileUrl(), contains('/w185/keanu.jpg'));
      expect(title.castMembers[1].profileUrl(), isNull);
    });

    test('fragman: resmî fragman teaser ve klipten önce gelir', () {
      final title = CatalogTitle.fromTmdb(
        _movieJson(),
        mediaTypeHint: 'movie',
      )!;
      expect(title.videos, hasLength(3));
      expect(title.trailer?.key, 'trailerKey');
      expect(title.trailer?.isYouTube, isTrue);
      expect(
        title.trailer?.pageUrl,
        'https://www.youtube.com/watch?v=trailerKey',
      );
    });

    test('fragman yoksa teaser, o da yoksa null', () {
      final teaserOnly = CatalogTitle.fromTmdb({
        'id': 1,
        'media_type': 'movie',
        'title': 'X',
        'videos': {
          'results': [
            {'key': 'k1', 'site': 'YouTube', 'type': 'Teaser'},
          ],
        },
      })!;
      expect(teaserOnly.trailer?.key, 'k1');
      final none = CatalogTitle.fromTmdb({
        'id': 2,
        'media_type': 'movie',
        'title': 'Y',
      })!;
      expect(none.trailer, isNull);
    });

    test('dizi: sezon 0 (özel bölümler) listeye girmez', () {
      final title = CatalogTitle.fromTmdb({
        'id': 2261,
        'name': 'Yüksek Potansiyel',
        'original_name': 'High Potential',
        'first_air_date': '2024-09-17',
        'episode_run_time': [43],
        'seasons': [
          {'season_number': 0, 'name': 'Özel', 'episode_count': 3},
          {'season_number': 1, 'name': '1. Sezon', 'episode_count': 11},
        ],
      }, mediaTypeHint: 'tv')!;
      expect(title.mediaType, 'tv');
      expect(title.originalTitle, 'High Potential');
      expect(title.year, 2024);
      expect(title.runtimeMinutes, 43);
      expect(title.seasons.map((s) => s.seasonNumber), [1]);
    });

    test('kimliksiz ya da türsüz yanıt null', () {
      expect(CatalogTitle.fromTmdb({'title': 'X'}), isNull);
      expect(
        CatalogTitle.fromTmdb({'id': 1, 'title': 'X', 'media_type': 'person'}),
        isNull,
      );
    });
  });

  group('CatalogService', () {
    test('arama dili arayüz dilinden geçer, anahtar sorguya eklenir', () async {
      final seen = <Uri>[];
      final service = CatalogService(
        store: _FakeSettingsStore(const MetadataSettings(tmdbApiKey: 'abc123')),
        client: _tmdbClient({
          'results': [
            _movieJson(),
            {'id': 9, 'media_type': 'person', 'name': 'Kişi'},
          ],
        }, seen),
      );

      final items = await service.search('matrix', language: 'tr-TR');

      expect(items, hasLength(1));
      expect(items.single.originalTitle, 'The Matrix');
      expect(seen.single.path, '/3/search/multi');
      expect(seen.single.queryParameters['language'], 'tr-TR');
      expect(seen.single.queryParameters['api_key'], 'abc123');
      expect(seen.single.queryParameters['query'], 'matrix');
    });

    test('v4 token Bearer başlığıyla gider, api_key eklenmez', () async {
      Uri? seenUrl;
      String? auth;
      final service = CatalogService(
        store: _FakeSettingsStore(
          const MetadataSettings(tmdbApiKey: 'eyJhbGciOi.token'),
        ),
        client: MockClient((request) async {
          seenUrl = request.url;
          auth = request.headers['Authorization'];
          return http.Response(
            jsonEncode({'results': <Object>[]}),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );

      await service.popularMovies(language: 'en-US');

      expect(seenUrl!.path, '/3/movie/popular');
      expect(seenUrl!.queryParameters.containsKey('api_key'), isFalse);
      expect(auth, 'Bearer eyJhbGciOi.token');
    });

    test('anahtar yoksa ağ isteği atılmaz', () async {
      final seen = <Uri>[];
      final service = CatalogService(
        store: _FakeSettingsStore(const MetadataSettings()),
        client: _tmdbClient({'results': <Object>[]}, seen),
      );
      expect(service.isConfigured, isFalse);
      expect(await service.popularSeries(language: 'tr-TR'), isEmpty);
      expect(seen, isEmpty);
    });

    test('sezon bölümleri koddan çözülür', () async {
      final service = CatalogService(
        store: _FakeSettingsStore(const MetadataSettings(tmdbApiKey: 'k')),
        client: _tmdbClient({
          'episodes': [
            {'episode_number': 1, 'name': 'Pilot', 'air_date': '2024-09-17'},
            {'episode_number': 2, 'name': 'İkinci'},
          ],
        }, <Uri>[]),
      );
      final episodes = await service.seasonEpisodes(2261, 1, language: 'tr-TR');
      expect(episodes.map((e) => e.code), ['S01E01', 'S01E02']);
      expect(episodes.first.name, 'Pilot');
    });

    test('raf uç noktaları doğru TMDB yollarına gider', () async {
      final seen = <Uri>[];
      final service = CatalogService(
        store: _FakeSettingsStore(const MetadataSettings(tmdbApiKey: 'k')),
        client: _tmdbClient({'results': <Object>[]}, seen),
      );

      await service.trending(mediaType: 'tv', language: 'tr-TR');
      await service.popularMovies(language: 'tr-TR');
      await service.nowPlayingMovies(language: 'tr-TR');
      await service.upcomingMovies(language: 'tr-TR');
      await service.topRatedMovies(language: 'tr-TR');
      await service.popularSeries(language: 'tr-TR');
      await service.topRatedSeries(language: 'tr-TR');
      await service.airingTodaySeries(language: 'tr-TR');
      await service.onTheAirSeries(language: 'tr-TR');

      expect(seen.map((u) => u.path), [
        '/3/trending/tv/week',
        '/3/movie/popular',
        '/3/movie/now_playing',
        '/3/movie/upcoming',
        '/3/movie/top_rated',
        '/3/tv/popular',
        '/3/tv/top_rated',
        '/3/tv/airing_today',
        '/3/tv/on_the_air',
      ]);
    });
  });

  group('LibraryStore', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('zanzibarr_library');
    });

    tearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    const show = CatalogTitle(
      tmdbId: 2261,
      mediaType: 'tv',
      title: 'Yüksek Potansiyel',
      originalTitle: 'High Potential',
      year: 2024,
      posterPath: '/p.jpg',
    );

    test('ekle, bölüm işaretle, yeniden yükle', () async {
      final store = LibraryStore(directory: dir);
      await store.upsert(LibraryEntry.fromTitle(show, nowMs: 1));
      await store.setEpisodeWatched('tv:2261', 1, 1, watched: true);
      await store.setEpisodeWatched('tv:2261', 1, 2, watched: true);
      await store.setEpisodeWatched('tv:2261', 1, 1, watched: false);

      final entries = await LibraryStore(directory: dir).load();
      expect(entries, hasLength(1));
      final entry = entries.single;
      expect(entry.key, 'tv:2261');
      expect(entry.originalTitle, 'High Potential');
      expect(entry.watchedEpisodes, ['S01E02']);
      expect(entry.isEpisodeWatched(1, 2), isTrue);
      expect(entry.isEpisodeWatched(1, 1), isFalse);
      // Özgün adla arama kitaplıktan da kurulabilir.
      expect(episodeIndexerQuery(show, 1, 2), 'High Potential S01E02');
    });

    test('yeniden eklemek izleme ilerlemesini silmez', () async {
      final store = LibraryStore(directory: dir);
      await store.upsert(LibraryEntry.fromTitle(show, nowMs: 1));
      await store.setEpisodeWatched('tv:2261', 1, 3, watched: true);
      await store.upsert(LibraryEntry.fromTitle(show, nowMs: 2));

      final entry = (await store.load()).single;
      expect(entry.watchedEpisodes, ['S01E03']);
      expect(entry.addedAtMs, 2);
    });

    test('eşzamanlı işaretlemeler birbirini ezmez', () async {
      final store = LibraryStore(directory: dir);
      await store.upsert(LibraryEntry.fromTitle(show, nowMs: 1));
      // İki hızlı dokunuş: oku-değiştir-yaz yarışırsa biri kaybolurdu.
      await Future.wait([
        store.setEpisodeWatched('tv:2261', 1, 1, watched: true),
        store.setEpisodeWatched('tv:2261', 1, 2, watched: true),
        store.setMovieWatched('tv:2261', watched: true),
      ]);

      final entry = (await store.load()).single;
      expect(entry.watchedEpisodes, ['S01E01', 'S01E02']);
      expect(entry.movieWatched, isTrue);
    });

    test('yazma geçici dosya bırakmaz', () async {
      final store = LibraryStore(directory: dir);
      await store.upsert(LibraryEntry.fromTitle(show, nowMs: 1));

      final names = await dir
          .list()
          .map((entity) => entity.uri.pathSegments.last)
          .toList();
      expect(names, ['library.json']);
    });

    test('film izlendi bayrağı ve silme', () async {
      final store = LibraryStore(directory: dir);
      await store.upsert(
        LibraryEntry.fromTitle(
          const CatalogTitle(
            tmdbId: 603,
            mediaType: 'movie',
            title: 'Matrix',
            originalTitle: 'The Matrix',
            year: 1999,
          ),
        ),
      );
      await store.setMovieWatched('movie:603', watched: true);
      expect((await store.load()).single.movieWatched, isTrue);

      await store.remove('movie:603');
      expect(await store.load(), isEmpty);
    });

    test('bozuk dosya boş liste döner', () async {
      await File('${dir.path}/library.json').writeAsString('{bozuk');
      expect(await LibraryStore(directory: dir).load(), isEmpty);
    });
  });
}
