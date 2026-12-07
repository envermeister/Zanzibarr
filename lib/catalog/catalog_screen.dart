import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../search/search_screen.dart';
import '../settings/settings_screen.dart';
import '../settings/ui_preferences.dart';
import 'catalog_detail_screen.dart';
import 'catalog_service.dart';
import 'catalog_widgets.dart';
import 'library_store.dart';

/// TMDB kataloğu: film/dizi keşfi, tam metadata ve yerel takip listesi.
///
/// Katalog dili arayüz dilinden türetilir ([Localizations.localeOf]); indexer
/// araması ise her zaman **özgün (İngilizce) adla** yapılır — film
/// `The Matrix 1999`, bölüm `High Potential S01E01`.
class CatalogScreen extends StatefulWidget {
  const CatalogScreen({
    super.key,
    this.service,
    this.libraryStore,
    this.uiPreferences,
  });

  /// Testlerde sahte TMDB istemcisi enjekte edebilmek için.
  final CatalogService? service;

  /// Testlerde geçici dizinli kitaplık deposu.
  final LibraryStore? libraryStore;

  final UiPreferencesController? uiPreferences;

  @override
  State<CatalogScreen> createState() => _CatalogScreenState();
}

class _CatalogScreenState extends State<CatalogScreen> {
  late final CatalogService _service = widget.service ?? CatalogService();
  late final LibraryStore _library = widget.libraryStore ?? LibraryStore();
  final _searchController = TextEditingController();

  int _tab = 0;
  bool _loading = true;
  bool _configured = false;

  /// Sekme/dil değişiminde art arda gelen yüklemelerden yalnızca sonuncusu
  /// ekrana yazılır; yavaş kalan eskisi rafları karıştırmaz.
  int _loadSeq = 0;
  String? _loadedLanguage;

  /// Arama sonuclari (arama kutusu doluyken izgara olarak gosterilir).
  List<CatalogTitle> _searchResults = const [];

  /// Sekmenin raf tanimlari ve dolu raflarin icerigi.
  List<_Shelf> _shelfDefs = const [];
  Map<String, List<CatalogTitle>> _shelfItems = const {};
  List<LibraryEntry> _libraryEntries = const [];

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  @override
  void dispose() {
    _searchController.dispose();
    if (widget.service == null) _service.dispose();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    await _service.ensureReady();
    final entries = await _library.load();
    if (!mounted) return;
    setState(() {
      _configured = _service.isConfigured;
      _libraryEntries = entries;
      _loading = false;
    });
    if (_configured) await _loadTab();
  }

  String get _language => Localizations.localeOf(context).toLanguageTag();

  /// Dil değişince raflar eski dilde kalmaz: TMDB yanıtları yeniden çekilir.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final language = _language;
    if (_loadedLanguage == language) return;
    final first = _loadedLanguage == null;
    _loadedLanguage = language;
    if (!first && _configured) _loadTab();
  }

  /// Sekmeye gore listeleri ceker: arama varsa TMDB aramasi, yoksa TMDB ana
  /// sayfasindaki gibi yatay raflar (trend, populer, en cok oy alanlar...).
  Future<void> _loadTab() async {
    if (!_configured) return;
    final seq = ++_loadSeq;
    final query = _searchController.text.trim();
    if (query.isNotEmpty) {
      setState(() => _loading = true);
      final items = await _safe(_service.search(query, language: _language));
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _searchResults = items;
        _loading = false;
      });
      return;
    }
    final defs = _shelves();
    setState(() {
      _loading = true;
      _shelfDefs = defs;
      _shelfItems = const {};
    });
    final loaded = await Future.wait([
      for (final def in defs) _safe(def.load()),
    ]);
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _shelfItems = {
        for (var i = 0; i < defs.length; i++)
          if (loaded[i].isNotEmpty) defs[i].id: loaded[i].take(20).toList(),
      };
      _loading = false;
    });
  }

  /// Tek bir liste cekilemezse ekranin geri kalani bozulmasin.
  Future<List<CatalogTitle>> _safe(Future<List<CatalogTitle>> future) async {
    try {
      return await future;
    } catch (_) {
      return const [];
    }
  }

  /// TMDB ana sayfasindaki gibi raflar: sekme basina birkaç liste.
  List<_Shelf> _shelves() {
    final l10n = AppLocalizations.of(context);
    final language = _language;
    if (_tab == 1) {
      return [
        _Shelf(
          'trending',
          l10n.catalogShelfTrending,
          () => _service.trending(mediaType: 'tv', language: language),
        ),
        _Shelf(
          'popular',
          l10n.catalogShelfPopular,
          () => _service.popularSeries(language: language),
        ),
        _Shelf(
          'topRated',
          l10n.catalogShelfTopRated,
          () => _service.topRatedSeries(language: language),
        ),
        _Shelf(
          'airingToday',
          l10n.catalogShelfAiringToday,
          () => _service.airingTodaySeries(language: language),
        ),
        _Shelf(
          'onTheAir',
          l10n.catalogShelfOnTheAir,
          () => _service.onTheAirSeries(language: language),
        ),
      ];
    }
    return [
      _Shelf(
        'trending',
        l10n.catalogShelfTrending,
        () => _service.trending(language: language),
      ),
      _Shelf(
        'popular',
        l10n.catalogShelfPopular,
        () => _service.popularMovies(language: language),
      ),
      _Shelf(
        'nowPlaying',
        l10n.catalogShelfNowPlaying,
        () => _service.nowPlayingMovies(language: language),
      ),
      _Shelf(
        'upcoming',
        l10n.catalogShelfUpcoming,
        () => _service.upcomingMovies(language: language),
      ),
      _Shelf(
        'topRated',
        l10n.catalogShelfTopRated,
        () => _service.topRatedMovies(language: language),
      ),
    ];
  }

  Future<void> _refreshLibrary() async {
    final entries = await _library.load();
    if (!mounted) return;
    setState(() => _libraryEntries = entries);
  }

  Future<void> _openDetails(CatalogTitle title) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CatalogDetailScreen(
          title: title,
          service: _service,
          libraryStore: _library,
          uiPreferences: widget.uiPreferences,
        ),
      ),
    );
    await _refreshLibrary();
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SettingsScreen(uiPreferences: widget.uiPreferences),
      ),
    );
    await _service.reloadSettings();
    if (!mounted) return;
    setState(() => _configured = _service.isConfigured);
    if (_configured) await _loadTab();
  }

  /// Bölüm/film için indexer aramasını açar; sorgu özgün adla kurulur.
  void _searchIndexer(String query) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SearchScreen(
          uiPreferences: widget.uiPreferences,
          initialQuery: query,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.catalogTitle),
        actions: [
          IconButton(
            tooltip: l10n.providerSettingsTooltip,
            icon: const Icon(Icons.settings_rounded),
            onPressed: _openSettings,
          ),
        ],
      ),
      body: SafeArea(
        child: !_configured && !_loading
            ? _NeedsKey(onOpenSettings: _openSettings)
            : Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                    child: TextField(
                      controller: _searchController,
                      textInputAction: TextInputAction.search,
                      // Temizle düğmesi ilk karakterle görünür.
                      onChanged: (_) => setState(() {}),
                      onSubmitted: (_) => _loadTab(),
                      decoration: InputDecoration(
                        hintText: l10n.catalogSearchHint,
                        prefixIcon: const Icon(Icons.search_rounded),
                        suffixIcon: _searchController.text.isEmpty
                            ? null
                            : IconButton(
                                icon: const Icon(Icons.close_rounded),
                                onPressed: () {
                                  _searchController.clear();
                                  _loadTab();
                                },
                              ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                    child: SegmentedButton<int>(
                      showSelectedIcon: false,
                      segments: [
                        ButtonSegment(
                          value: 0,
                          label: Text(l10n.catalogMoviesTab),
                          icon: const Icon(Icons.movie_rounded),
                        ),
                        ButtonSegment(
                          value: 1,
                          label: Text(l10n.catalogSeriesTab),
                          icon: const Icon(Icons.live_tv_rounded),
                        ),
                        ButtonSegment(
                          value: 2,
                          label: Text(l10n.catalogLibraryTab),
                          icon: const Icon(Icons.bookmark_rounded),
                        ),
                      ],
                      selected: {_tab},
                      onSelectionChanged: (selection) {
                        final next = selection.first;
                        if (next == _tab) return;
                        setState(() => _tab = next);
                        if (next == 2) {
                          _refreshLibrary();
                        } else {
                          _loadTab();
                        }
                      },
                    ),
                  ),
                  Expanded(child: _buildBody(l10n)),
                ],
              ),
      ),
    );
  }

  Widget _buildBody(AppLocalizations l10n) {
    if (_tab == 2) return _buildLibrary(l10n);
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_searchController.text.trim().isNotEmpty) return _buildSearch(l10n);
    final visible = [
      for (final def in _shelfDefs)
        if (_shelfItems.containsKey(def.id)) def,
    ];
    if (visible.isEmpty) return _Message(text: l10n.catalogEmpty);
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: visible.length,
      itemBuilder: (context, index) {
        final def = visible[index];
        return _ShelfRow(
          title: def.title,
          items: _shelfItems[def.id]!,
          onOpen: _openDetails,
        );
      },
    );
  }

  /// Arama sonucu: tek bir afis izgarasi.
  Widget _buildSearch(AppLocalizations l10n) {
    if (_searchResults.isEmpty) return _Message(text: l10n.catalogEmpty);
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 190,
        mainAxisExtent: 300,
        crossAxisSpacing: 12,
        mainAxisSpacing: 16,
      ),
      itemCount: _searchResults.length,
      itemBuilder: (context, index) {
        final title = _searchResults[index];
        return _CatalogCard(title: title, onTap: () => _openDetails(title));
      },
    );
  }

  Widget _buildLibrary(AppLocalizations l10n) {
    if (_libraryEntries.isEmpty) {
      return _Message(text: l10n.catalogLibraryEmpty);
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      itemCount: _libraryEntries.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final entry = _libraryEntries[index];
        return _LibraryTile(
          entry: entry,
          onTap: () => _openDetails(
            CatalogTitle(
              tmdbId: entry.tmdbId,
              mediaType: entry.mediaType,
              title: entry.title,
              originalTitle: entry.originalTitle,
              year: entry.year,
              posterPath: entry.posterPath,
            ),
          ),
          onRemove: () async {
            await _library.remove(entry.key);
            await _refreshLibrary();
          },
          onSearch: () => _searchIndexer(
            entry.isMovie
                ? movieIndexerQuery(
                    CatalogTitle(
                      tmdbId: entry.tmdbId,
                      mediaType: entry.mediaType,
                      title: entry.title,
                      originalTitle: entry.originalTitle,
                      year: entry.year,
                    ),
                  )
                : entry.originalTitle,
          ),
        );
      },
    );
  }
}

/// Tek bir yatay raf tanimi (baslik + listeyi ceken islev).
class _Shelf {
  const _Shelf(this.id, this.title, this.load);

  final String id;
  final String title;
  final Future<List<CatalogTitle>> Function() load;
}

/// Raf kaydirmasinin hedefi: tekerlek deltasi kadar ilerler, sinirlar icinde
/// kalir (asagi/yukari tekerlek de yatay kaydirir).
@visibleForTesting
double shelfScrollTarget(double offset, double maxScrollExtent, double delta) =>
    (offset + delta).clamp(0.0, maxScrollExtent);

/// Ok dugmesinin basilabilir olup olmadigi: o yonde kaydirilacak yer var mi.
@visibleForTesting
bool shelfCanScroll(
  double offset,
  double maxScrollExtent, {
  required bool forward,
}) => forward ? offset < maxScrollExtent - 1 : offset > 1;

/// TMDB ana sayfasindaki gibi yatay kaydirilan afis rafi.
///
/// Masaustunde fare tekerlegi dikey gelir; raf yatay oldugu icin tekerlegi
/// yatay kaydirmaya ceviriyoruz, ayrica tutup surukleme ve her zaman gorunen
/// bir kaydirma cubugu ekliyoruz. Aksi halde rafta kaydirilacak bir sey
/// oldugu anlasilmiyordu.
class _ShelfRow extends StatefulWidget {
  const _ShelfRow({
    required this.title,
    required this.items,
    required this.onOpen,
  });

  final String title;
  final List<CatalogTitle> items;
  final void Function(CatalogTitle) onOpen;

  @override
  State<_ShelfRow> createState() => _ShelfRowState();
}

class _ShelfRowState extends State<_ShelfRow> {
  final ScrollController _controller = ScrollController();

  @override
  void initState() {
    super.initState();
    // Ilk yerlesimden sonra oklar bir kez tazelenir: ScrollController ilk
    // baglanmada dinleyicileri tetiklemez, aksi halde oklar pasif gorunur.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// Fare tekerlegi/dokunmatik yuzey kaydirmasini yatay eksene cevirir.
  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_controller.hasClients) return;
    if (!_controller.position.hasContentDimensions) return;
    final delta = event.scrollDelta;
    final amount = delta.dx != 0 ? delta.dx : delta.dy;
    if (amount == 0) return;
    final target = shelfScrollTarget(
      _controller.offset,
      _controller.position.maxScrollExtent,
      amount,
    );
    if (target != _controller.offset) _controller.jumpTo(target);
  }

  /// Bir ok tiklamasinda rafi yaklasik bir ekran genisligi kaydirir.
  void _page(bool forward) {
    if (!_controller.hasClients) return;
    final position = _controller.position;
    if (!position.hasContentDimensions) return;
    final step = position.viewportDimension * 0.8;
    final target = shelfScrollTarget(
      position.pixels,
      position.maxScrollExtent,
      forward ? step : -step,
    );
    _controller.animateTo(
      target,
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOutCubic,
    );
  }

  /// Rafin iki ucundaki oklar. Kaydirilacak yer yoksa dugme pasif olur
  /// (pasif dugme TV kumandasinda odak sirasina da girmez).
  Widget _shelfArrow({required bool forward}) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final position = _controller.hasClients ? _controller.position : null;
        // maxScrollExtent ilk yerlesimden once okunamaz (null check hatasi).
        final canScroll =
            position != null &&
            position.hasContentDimensions &&
            shelfCanScroll(
              position.pixels,
              position.maxScrollExtent,
              forward: forward,
            );
        return IconButton.filledTonal(
          onPressed: canScroll ? () => _page(forward) : null,
          iconSize: 22,
          visualDensity: VisualDensity.compact,
          style: IconButton.styleFrom(
            backgroundColor: Theme.of(
              context,
            ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.85),
          ),
          icon: Icon(
            forward ? Icons.chevron_right_rounded : Icons.chevron_left_rounded,
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text(
            widget.title,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        SizedBox(
          height: 268,
          child: Stack(
            children: [
              Positioned.fill(
                child: Listener(
                  onPointerSignal: _onPointerSignal,
                  child: ScrollConfiguration(
                    // Masaustunde varsayilan olarak fare ile surukleme kapalidir.
                    behavior: ScrollConfiguration.of(context).copyWith(
                      dragDevices: const {
                        PointerDeviceKind.touch,
                        PointerDeviceKind.mouse,
                        PointerDeviceKind.trackpad,
                        PointerDeviceKind.stylus,
                      },
                      // Cubuk yok: rafin goruntusunu bozuyordu, kaydirma
                      // oklardan, tekerlekten ve suruklemeden yapiliyor.
                      scrollbars: false,
                    ),
                    child: ListView.separated(
                      controller: _controller,
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: widget.items.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 12),
                      itemBuilder: (context, index) {
                        final item = widget.items[index];
                        return SizedBox(
                          width: 150,
                          child: _CatalogCard(
                            title: item,
                            onTap: () => widget.onOpen(item),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 4,
                top: 0,
                bottom: 0,
                child: Center(child: _shelfArrow(forward: false)),
              ),
              Positioned(
                right: 4,
                top: 0,
                bottom: 0,
                child: Center(child: _shelfArrow(forward: true)),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// TMDB anahtarı yoksa gösterilen yönlendirme.
class _NeedsKey extends StatelessWidget {
  const _NeedsKey({required this.onOpenSettings});

  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.key_rounded,
              size: 40,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(height: 16),
            Text(l10n.catalogNeedsKey, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: onOpenSettings,
              child: Text(l10n.catalogOpenSettings),
            ),
          ],
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Text(text, textAlign: TextAlign.center),
    ),
  );
}

/// Katalog ızgarasındaki afiş kartı.
class _CatalogCard extends StatelessWidget {
  const _CatalogCard({required this.title, required this.onTap});

  final CatalogTitle title;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  CatalogPoster(
                    path: title.posterUrl(width: 342),
                    icon: Icons.movie_rounded,
                  ),
                  if (title.rating != null && title.rating! > 0)
                    Positioned(
                      right: 6,
                      top: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.72),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          title.rating!.toStringAsFixed(1),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: Colors.amber,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            title.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          if (title.year != null)
            Text(
              '${title.year}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }
}

/// Kitaplık satırı: afiş, ad, izleme durumu, ara ve çıkar düğmeleri.
class _LibraryTile extends StatelessWidget {
  const _LibraryTile({
    required this.entry,
    required this.onTap,
    required this.onRemove,
    required this.onSearch,
  });

  final LibraryEntry entry;
  final VoidCallback onTap;
  final Future<void> Function() onRemove;
  final VoidCallback onSearch;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final subtitle = entry.isMovie
        ? (entry.movieWatched
              ? l10n.catalogWatchedLabel
              : l10n.catalogUnwatchedLabel)
        : l10n.catalogWatchedEpisodesCount(entry.watchedCount);
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  width: 46,
                  height: 68,
                  child: CatalogPoster(
                    path: entry.posterPath == null
                        ? null
                        : 'https://image.tmdb.org/t/p/w185${entry.posterPath}',
                    icon: entry.isMovie
                        ? Icons.movie_rounded
                        : Icons.live_tv_rounded,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      entry.year == null
                          ? subtitle
                          : '${entry.year} · $subtitle',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: l10n.catalogSearchIndexerTooltip,
                icon: const Icon(Icons.travel_explore_rounded),
                onPressed: onSearch,
              ),
              IconButton(
                tooltip: l10n.catalogRemoveTooltip,
                icon: const Icon(Icons.delete_outline_rounded),
                onPressed: onRemove,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
