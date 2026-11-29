import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'catalog_service.dart';

/// Kitaplıkta takip edilen bir film/dizi ve izlenen bölümleri.
///
/// İzlenen bölümler `S01E02` kodlarıyla tutulur; filmlerde liste boş kalır
/// (film "izlendi" işareti bölüm kavramı olmadığı için ayrı bir bayrak).
class LibraryEntry {
  const LibraryEntry({
    required this.tmdbId,
    required this.mediaType,
    required this.title,
    required this.originalTitle,
    required this.addedAtMs,
    this.year,
    this.posterPath,
    this.watchedEpisodes = const [],
    this.movieWatched = false,
  });

  final int tmdbId;

  /// `movie` veya `tv`.
  final String mediaType;

  /// Arayüz diline göre yerelleştirilmiş ad (kartta görünür).
  final String title;

  /// Özgün ad; indexer sorgusu bunu kullanır.
  final String originalTitle;

  final int? year;
  final String? posterPath;
  final int addedAtMs;

  /// İzlenen bölüm kodları (`S01E02`), artan sırada değil eklenme sırasında.
  final List<String> watchedEpisodes;

  /// Yalnızca filmler için: film izlendi olarak işaretlendi mi.
  final bool movieWatched;

  String get key => '$mediaType:$tmdbId';

  bool get isMovie => mediaType == 'movie';

  bool isEpisodeWatched(int season, int episode) =>
      watchedEpisodes.contains(episodeCode(season, episode));

  int get watchedCount => watchedEpisodes.length;

  LibraryEntry copyWith({
    List<String>? watchedEpisodes,
    bool? movieWatched,
  }) => LibraryEntry(
    tmdbId: tmdbId,
    mediaType: mediaType,
    title: title,
    originalTitle: originalTitle,
    addedAtMs: addedAtMs,
    year: year,
    posterPath: posterPath,
    watchedEpisodes: watchedEpisodes ?? this.watchedEpisodes,
    movieWatched: movieWatched ?? this.movieWatched,
  );

  /// Katalog öğesinden yeni kitaplık kaydı.
  factory LibraryEntry.fromTitle(CatalogTitle title, {int? nowMs}) =>
      LibraryEntry(
        tmdbId: title.tmdbId,
        mediaType: title.mediaType,
        title: title.title,
        originalTitle: title.originalTitle,
        year: title.year,
        posterPath: title.posterPath,
        addedAtMs: nowMs ?? DateTime.now().millisecondsSinceEpoch,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'tmdbId': tmdbId,
    'mediaType': mediaType,
    'title': title,
    'originalTitle': originalTitle,
    'year': ?year,
    'posterPath': ?posterPath,
    'addedAtMs': addedAtMs,
    'watchedEpisodes': watchedEpisodes,
    'movieWatched': movieWatched,
  };

  static LibraryEntry? fromJson(Object? value) {
    if (value is! Map) return null;
    final id = value['tmdbId'];
    final type = value['mediaType'];
    final title = value['title'];
    final addedAt = value['addedAtMs'];
    if (id is! num || type is! String || title is! String || addedAt is! num) {
      return null;
    }
    if (type != 'movie' && type != 'tv') return null;
    final watched = value['watchedEpisodes'];
    return LibraryEntry(
      tmdbId: id.toInt(),
      mediaType: type,
      title: title,
      originalTitle: value['originalTitle'] is String
          ? value['originalTitle'] as String
          : title,
      year: (value['year'] as num?)?.toInt(),
      posterPath: value['posterPath'] is String
          ? value['posterPath'] as String
          : null,
      addedAtMs: addedAt.toInt(),
      watchedEpisodes: watched is List
          ? [for (final item in watched) if (item is String) item]
          : const [],
      movieWatched: value['movieWatched'] == true,
    );
  }
}

/// Takip listesini (kitaplığı) uygulama destek dizininde JSON olarak tutar.
///
/// İzleme geçmişinden farklı olarak sır yoktur; şifreli depo yerine düz dosya
/// kullanılır ve liste en yeni eklenen başta olacak şekilde sıralıdır.
class LibraryStore {
  LibraryStore({this.directory});

  /// Testlerde geçici dizin vermek için; null ise uygulama destek dizini.
  final Directory? directory;
  static const _fileName = 'library.json';
  static const _maxEntries = 500;

  Future<List<LibraryEntry>> load() async {
    final file = await _file();
    if (!await file.exists()) return const [];
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return const [];
      final entries = decoded['entries'];
      if (entries is! List) return const [];
      return [for (final item in entries) ?LibraryEntry.fromJson(item)];
    } catch (_) {
      // Bozuk dosya kitaplığı boş bırakır; kullanıcı yeniden ekleyebilir.
      return const [];
    }
  }

  /// Yazmalar sıraya girer: her işlem dosyayı okuyup geri yazdığı için iki
  /// hızlı işaretleme (ör. art arda iki bölüm) birbirinin yazdığını ezerdi.
  Future<void> _tail = Future<void>.value();

  Future<void> _serial(Future<void> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.catchError((Object _) {});
    return result;
  }

  /// Kaydı ekler ya da var olanı günceller (kimlik `mediaType:tmdbId`).
  Future<void> upsert(LibraryEntry entry) => _serial(() async {
    final entries = List.of(await load());
    final index = entries.indexWhere((item) => item.key == entry.key);
    if (index >= 0) {
      // İzlenen bölümler korunur: katalogdan yeniden eklemek ilerlemeyi silmez.
      entries[index] = entry.copyWith(
        watchedEpisodes: entries[index].watchedEpisodes,
        movieWatched: entries[index].movieWatched,
      );
    } else {
      entries.insert(0, entry);
    }
    if (entries.length > _maxEntries) {
      entries.removeRange(_maxEntries, entries.length);
    }
    await _write(entries);
  });

  Future<void> remove(String key) => _serial(() async {
    final entries = List.of(await load());
    entries.removeWhere((item) => item.key == key);
    await _write(entries);
  });

  /// Bölümün izlendi işaretini açar/kapatır.
  Future<void> setEpisodeWatched(
    String key,
    int season,
    int episode, {
    required bool watched,
  }) => _serial(() async {
    final entries = List.of(await load());
    final index = entries.indexWhere((item) => item.key == key);
    if (index < 0) return;
    final code = episodeCode(season, episode);
    final watchedList = List.of(entries[index].watchedEpisodes);
    if (watched) {
      if (!watchedList.contains(code)) watchedList.add(code);
    } else {
      watchedList.remove(code);
    }
    entries[index] = entries[index].copyWith(watchedEpisodes: watchedList);
    await _write(entries);
  });

  /// Filmin izlendi işaretini aç/kapatır.
  Future<void> setMovieWatched(String key, {required bool watched}) =>
      _serial(() async {
        final entries = List.of(await load());
        final index = entries.indexWhere((item) => item.key == key);
        if (index < 0) return;
        entries[index] = entries[index].copyWith(movieWatched: watched);
        await _write(entries);
      });

  /// Önce geçici dosyaya yazıp yerine taşır: yazma sırasında süreç ölürse
  /// kitaplık yarım JSON'a dönüşüp tüm liste kaybolmaz.
  Future<void> _write(List<LibraryEntry> entries) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      jsonEncode(<String, Object?>{
        'version': 1,
        'entries': [for (final item in entries) item.toJson()],
      }),
      flush: true,
    );
    await temp.rename(file.path);
  }

  Future<File> _file() async {
    final dir = directory ?? await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }
}
