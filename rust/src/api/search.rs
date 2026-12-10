//! Newznab indexer arama API'si (flutter_rust_bridge).
//!
//! Dart, güvenli depodan okuduğu indexer adresini ve API anahtarını verir;
//! Rust caps keşfi, metin araması ve NZB indirme işlerini yürütür. İndirilen
//! NZB geçici dizine yazılır ve yolu döndürülür — oynatma mevcut
//! [`crate::api::streaming`] akışıyla devam eder.
//!
//! Gizlilik kuralı: API anahtarı ve anahtar taşıyan URL'ler yalnızca bellek
//! içinde akar; hiçbir DTO `Debug` türetmez, hata metinleri URL/gövde
//! içermez.

use std::time::Duration;

use crate::engine::http::{self, HttpError};
use crate::engine::newznab::{self, MediaKind};

use super::streaming::RUNTIME;

const SEARCH_TIMEOUT: Duration = Duration::from_secs(20);
const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_SEARCH_BYTES: usize = 8 * 1024 * 1024;
const MAX_NZB_BYTES: usize = 64 * 1024 * 1024;

/// Dart'tan gelen indexer yapılandırması.
pub struct IndexerConfigDto {
    /// Ör. `https://miatrix.example` (sonunda `/api` olabilir ya da olmayabilir).
    /// Profil kimliği (çoklu indexer ayarlarından): arama sonuçları
    /// `source_id` olarak bunu geri taşır; Dart NZB indirmede ve caps
    /// sınamasında doğru hesabı bu id'den bulur.
    pub id: String,
    pub base_url: String,
    pub api_key: String,
}

/// `?t=caps` özeti; UI hangi arama türlerinin açık olduğunu buna göre gösterir.
pub struct IndexerCapsDto {
    pub server_title: Option<String>,
    pub search_available: bool,
    pub tv_search_available: bool,
    pub movie_search_available: bool,
}

/// Tek arama sonucu. `nzb_url` API anahtarı içerebilir; loglanmamalıdır.
pub struct SearchItemDto {
    pub title: String,
    pub nzb_url: String,
    pub info_url: Option<String>,
    pub size_bytes: Option<u64>,
    pub published_epoch_secs: Option<i64>,
    /// Rust tarafında hazırlanan görüntü rozetleri: ["2160p","HEVC","DV",…].
    pub badges: Vec<String>,
    /// "movie" | "tv" | "other" — UI simgesi için.
    pub media_kind: String,
    pub season: Option<u32>,
    pub episode: Option<u32>,
    pub year: Option<u32>,
    pub group: Option<String>,
    /// Sonucun geldiği kaynak: "indexer" (Newznab) | "easynews".
    pub source: String,
    /// Indexer kaynaklarında sonucun geldiği profil kimliği
    /// ([`IndexerConfigDto::id`]); Easynews öğelerinde boş dizedir. Dart,
    /// NZB'yi doğru indexer hesabından indirir.
    pub source_id: String,
}

pub struct SearchPageDto {
    pub total: Option<u64>,
    pub items: Vec<SearchItemDto>,
}

fn map_http_error(error: HttpError) -> String {
    error.to_string()
}

fn is_missing_t_error(response: &http::HttpResponse) -> bool {
    response.status == 400
        && std::str::from_utf8(&response.body)
            .ok()
            .and_then(|text| newznab::parse_error_xml(text).ok().flatten())
            .is_some_and(|(code, description)| {
                code == 200 && description.trim() == "Missing parameter (t)"
            })
}

fn safe_http_status_error(status: u16, body: &[u8]) -> String {
    let detail = std::str::from_utf8(body)
        .ok()
        .and_then(|text| newznab::parse_error_xml(text).ok().flatten())
        .map(|(code, description)| {
            // Never relay arbitrary response text: a broken/malicious endpoint
            // could echo the API key or download URL. Only protocol codes and
            // these fixed StreamNZB/Newznab diagnostics cross the UI boundary.
            let reason = match (code, description.trim()) {
                (200, "Missing parameter (t)") => "missing parameter: t",
                (200, "Missing parameter (id)") => "missing parameter: id",
                (100, _) => "incorrect credentials",
                (200, _) => "missing parameter",
                (201, _) => "incorrect parameter",
                (202, _) => "unsupported function",
                (300, _) => "item not found",
                (900, _) => "internal indexer error",
                _ => "protocol error",
            };
            format!(" (Newznab {code}: {reason})")
        })
        .unwrap_or_default();
    format!("indexer returned HTTP {status}{detail}")
}

fn checked_response_body(response: http::HttpResponse) -> Result<String, String> {
    if !(200..300).contains(&response.status) {
        return Err(safe_http_status_error(response.status, &response.body));
    }
    String::from_utf8(response.body).map_err(|_| "indexer response is not UTF-8".to_string())
}

async fn fetch_checked_async(
    url: &str,
    max_bytes: usize,
    timeout: Duration,
) -> Result<String, String> {
    let response = http::http_get(url, max_bytes, timeout)
        .await
        .map_err(map_http_error)?;
    checked_response_body(response)
}

fn fetch_checked(url: &str, max_bytes: usize, timeout: Duration) -> Result<String, String> {
    RUNTIME.block_on(fetch_checked_async(url, max_bytes, timeout))
}

/// Bir kaynağın arama çıktısı (birleştirme için), motor öğeleriyle.
pub(crate) struct SourceOutcome {
    pub items: Vec<newznab::SearchItem>,
    pub total: Option<u64>,
}

/// Newznab aramasının ağ + ayrıştırma kısmı; hem tek kaynak API'si
/// ([`newznab_search`]) hem çok kaynak birleştirmesi
/// ([`search_sources`]) bunu çağırır.
pub(crate) async fn run_indexer_search(
    config: &IndexerConfigDto,
    query: &str,
    limit: u32,
    offset: u32,
) -> Result<SourceOutcome, String> {
    let limit = limit.clamp(1, 100).to_string();
    let offset = offset.to_string();
    let url = newznab::build_api_url(
        &config.base_url,
        &[
            ("t", "search"),
            ("q", query),
            ("apikey", &config.api_key),
            ("limit", &limit),
            ("offset", &offset),
        ],
    );
    let body = fetch_checked_async(&url, MAX_SEARCH_BYTES, SEARCH_TIMEOUT).await?;
    let mut page = newznab::parse_search_response(&body).map_err(|error| error.to_string())?;
    // Sonuçlar bu hesabın (profil) kimliğiyle etiketlenir: çoklu indexer
    // desteğinde Dart indirme yolunu bu kimlikle seçer.
    for item in &mut page.items {
        item.source_id = config.id.clone();
    }
    Ok(SourceOutcome {
        items: page.items,
        total: page.total,
    })
}

/// Motor arama öğesini DTO'ya çevirir (rozetler ve tür burada üretilir).
fn item_to_dto(item: newznab::SearchItem) -> SearchItemDto {
    let kind = item.release.media_kind(&item.categories, item.season);
    let badges = item.release.badges();
    let year = item.release.year;
    let group = item.release.group.clone();
    let (season, episode) = (item.season, item.episode);
    SearchItemDto {
        title: item.title,
        nzb_url: item.nzb_url,
        info_url: item.info_url,
        size_bytes: item.size_bytes,
        published_epoch_secs: item.published_epoch_secs,
        badges,
        media_kind: match kind {
            MediaKind::Movie => "movie",
            MediaKind::Tv => "tv",
            MediaKind::Other => "other",
        }
        .to_string(),
        season,
        episode,
        year,
        group,
        source: item.source,
        source_id: item.source_id,
    }
}

/// Indexer'ın yeteneklerini sorgular (`?t=caps`). Bağlantı ve API anahtarı
/// doğrulaması için de kullanılır.
pub fn newznab_check_caps(config: IndexerConfigDto) -> Result<IndexerCapsDto, String> {
    let url = newznab::build_api_url(
        &config.base_url,
        &[("t", "caps"), ("apikey", &config.api_key)],
    );
    let body = fetch_checked(&url, MAX_SEARCH_BYTES, SEARCH_TIMEOUT)?;
    let caps = newznab::parse_caps(&body).map_err(|error| error.to_string())?;
    Ok(IndexerCapsDto {
        server_title: caps.server_title,
        search_available: caps.search.as_ref().is_some_and(|s| s.available),
        tv_search_available: caps.tv_search.as_ref().is_some_and(|s| s.available),
        movie_search_available: caps.movie_search.as_ref().is_some_and(|s| s.available),
    })
}

/// Metin araması yapar (`?t=search&q=…`). Sonuçlar release rozetleriyle
/// birlikte döner; liste sırası indexer'ın sırasıdır.
pub fn newznab_search(
    config: IndexerConfigDto,
    query: String,
    limit: u32,
    offset: u32,
) -> Result<SearchPageDto, String> {
    let outcome = RUNTIME.block_on(run_indexer_search(&config, &query, limit, offset))?;
    Ok(SearchPageDto {
        total: outcome.total,
        items: outcome.items.into_iter().map(item_to_dto).collect(),
    })
}

/// Çok kaynaklı arama (roadmap #4/#5 + çoklu indexer): birden fazla Newznab
/// hesabı VE Easynews web araması aynı sorguyla, paralel sorgulanır;
/// sonuçlar tekilleştirilip birleştirilir.
///
/// Prowlarr (`http://host:9696/prowlarr/{indexerId}/api`) ve NZBHydra2
/// (`http://host/api`) newznab-uyumlu uç sağladıklarından ayrı bir kod yolu
/// gerekmez: her biri normal bir "indexer" hesabı olarak eklenir; tekilleştirme
/// aynı yayının kopyalarını eler.
///
/// Kaynak kuralları:
/// - `indexers` listesindeki tam yapılandırmalı (URL + anahtar dolu) hesaplar
///   ve kimliği doluysa `easynews` paralel sorgulanır. Hiç kaynak kalmadıysa
///   hata döner (UI "kaynak yok" görünümü).
/// - Kaynakların bazıları hata verirse kalanların sonuçları döner (sessiz
///   kısmi başarı); hiçbiri başarılı değilse ilk hata taşınır.
/// - Aynı release birden fazla kaynakta varsa `dedup_items` ilk kopyayı tutar:
///   indexer hesapları çağrıldıkları sıradadır, Easynews en sonda katılır —
///   listenin başındaki hesap öncelik kabul edilir. Tutulan kopyanın
///   `source`/`source_id` alanları kökenini söyler.
/// - "Toplam" sayısı yalnız tek-kaynak sayfa semantiği taşıdığı durumda döner
///   (tek indexer başarılı + Easynews yok); karmakarışık listelerde gizlenir.
pub fn search_sources(
    indexers: Option<Vec<IndexerConfigDto>>,
    easynews: Option<crate::api::easynews::EasynewsConfigDto>,
    query: String,
    limit: u32,
    offset: u32,
) -> Result<SearchPageDto, String> {
    let mut indexers = indexers.unwrap_or_default();
    indexers
        .retain(|config| !config.base_url.trim().is_empty() && !config.api_key.trim().is_empty());
    let easynews =
        easynews.filter(|config| !config.username.trim().is_empty() && !config.password.is_empty());
    if indexers.is_empty() && easynews.is_none() {
        return Err("no search source configured".to_string());
    }

    RUNTIME.block_on(async {
        // Kaynak "yuvaları": indexerlar çağrıldıkları sırada, Easynews en
        // sonda — bu yuva sırası birleştirmede gözetilir (tekilleştirme
        // "ilk tutulur" kuralıyla listenin başındaki hesabı tercih eder).
        let indexer_count = indexers.len();
        let slot_count = indexer_count + usize::from(easynews.is_some());
        let mut outcomes: Vec<Option<Result<SourceOutcome, String>>> = (0..slot_count)
            .map(|_| Option::<Result<SourceOutcome, String>>::None)
            .collect();

        // Eşzamanlı sorgu: her kaynak kendi görevinde koşar; tek birinin ağ
        // gecikmesi toplamayı bloklamaz. JoinSet tamamlanma sırasını
        // denetlemeden döndürür — yuva indeksleri sabitlendiğinden anlam
        // kaybı yok, birleştirme GÖZETİLEN sırayla yapılır.
        let mut set = tokio::task::JoinSet::new();
        for (slot, config) in indexers.into_iter().enumerate() {
            let query = query.clone();
            set.spawn(async move {
                (
                    slot,
                    run_indexer_search(&config, &query, limit, offset).await,
                )
            });
        }
        // Spawn edilen görev 'static olmalı: yapılandırma sahiplenilerek
        // (kopya: üç String) göreve taşınır, dışarıdan ödünç alınmaz.
        if let Some(config) = easynews.clone() {
            let query = query.clone();
            let slot = indexer_count;
            // JoinSet tek çıktı türü ister: Easynews çıktısı burada genel
            // kaynak çıktısına (aynı alanlar) çevrilir.
            set.spawn(async move {
                let outcome =
                    crate::api::easynews::run_search(&config, &query, limit, offset).await;
                (
                    slot,
                    outcome.map(|easynews_outcome| SourceOutcome {
                        items: easynews_outcome.items,
                        total: easynews_outcome.total,
                    }),
                )
            });
        }

        let mut first_error: Option<String> = None;
        while let Some(joined) = set.join_next().await {
            match joined {
                Ok((slot, result)) => outcomes[slot] = Some(result),
                Err(error) => {
                    first_error.get_or_insert(format!("search task failed: {error}"));
                }
            }
        }

        let mut items: Vec<newznab::SearchItem> = Vec::new();
        let mut indexer_ok = 0usize;
        let mut easynews_ok = false;
        let mut easynews_total: Option<u64> = None;
        let mut single_indexer_total: Option<u64> = None;
        for (slot, outcome) in outcomes.into_iter().enumerate() {
            match outcome {
                Some(Ok(outcome)) => {
                    if slot < indexer_count {
                        indexer_ok += 1;
                        single_indexer_total = outcome.total;
                    } else {
                        easynews_ok = true;
                        easynews_total = outcome.total;
                    }
                    items.extend(outcome.items);
                }
                Some(Err(error)) => {
                    first_error.get_or_insert(error);
                }
                None => {}
            }
        }

        if indexer_ok == 0 && !easynews_ok {
            return Err(first_error.unwrap_or_else(|| "search failed".to_string()));
        }

        // "Toplam" yalnız tek-kaynak sayfa semantiğinde anlam taşır: tek
        // indexer (Easynews yok) onun toplamı; yalnız Easynews başarılıysa
        // onun toplamı; karma veya çoklu indexer listelerinde gizlenir.
        let total = match (indexer_ok, easynews_ok) {
            (0, true) => easynews_total,
            (1, false) => single_indexer_total,
            _ => None,
        };
        let kept = newznab::dedup_items(items);
        Ok(SearchPageDto {
            total,
            items: kept.into_iter().map(item_to_dto).collect(),
        })
    })
}

/// Completes a missing/empty NZB credential without rewriting a usable feed
/// URL. Existing non-empty keys, aliases, duplicates, signatures and sealed
/// ids remain byte-for-byte intact. This is important for indexers whose
/// download signature covers the complete query string.
fn with_indexer_api_key(config: &IndexerConfigDto, nzb_url: &str) -> String {
    if config.api_key.is_empty() || !http::same_origin(&config.base_url, nzb_url) {
        return nzb_url.to_string();
    }
    let query = nzb_url
        .split_once('#')
        .map_or(nzb_url, |(head, _)| head)
        .split_once('?')
        .map_or("", |(_, query)| query);
    let has_nonempty_credential = query.split('&').any(|parameter| {
        let (name, value) = parameter.split_once('=').unwrap_or((parameter, ""));
        (name.eq_ignore_ascii_case("apikey") || name.eq_ignore_ascii_case("api_key"))
            && !value.trim().is_empty()
    });
    if has_nonempty_credential {
        nzb_url.to_string()
    } else {
        renew_indexer_api_key(config, nzb_url)
    }
}

/// Replaces credentials only as a same-origin recovery attempt after HTTP 401.
/// It is never the first choice for a feed URL that already carries a key.
fn renew_indexer_api_key(config: &IndexerConfigDto, nzb_url: &str) -> String {
    if config.api_key.is_empty() || !http::same_origin(&config.base_url, nzb_url) {
        return nzb_url.to_string();
    }

    let encoded_key = newznab::percent_encode(&config.api_key);
    let (without_fragment, fragment) = nzb_url
        .split_once('#')
        .map_or((nzb_url, None), |(head, tail)| (head, Some(tail)));
    let (path, query) = without_fragment
        .split_once('?')
        .map_or((without_fragment, ""), |(path, query)| (path, query));
    let mut parameters = Vec::new();
    let mut key_written = false;
    for parameter in query.split('&').filter(|part| !part.is_empty()) {
        let name = parameter.split('=').next().unwrap_or_default();
        if name.eq_ignore_ascii_case("apikey") || name.eq_ignore_ascii_case("api_key") {
            if !key_written {
                parameters.push(format!("apikey={encoded_key}"));
                key_written = true;
            }
        } else {
            parameters.push(parameter.to_string());
        }
    }
    if !key_written {
        parameters.push(format!("apikey={encoded_key}"));
    }

    let mut result = format!("{path}?{}", parameters.join("&"));
    if let Some(fragment) = fragment {
        result.push('#');
        result.push_str(fragment);
    }
    result
}

/// Repairs only the server's explicit missing-`t` response. The URL must be
/// the configured Newznab API endpoint and carry a non-empty id; all other raw
/// query components and the fragment stay untouched.
fn with_newznab_get_function(config: &IndexerConfigDto, nzb_url: &str) -> String {
    if !http::same_origin(&config.base_url, nzb_url) {
        return nzb_url.to_string();
    }
    let (without_fragment, fragment) = nzb_url
        .split_once('#')
        .map_or((nzb_url, None), |(head, tail)| (head, Some(tail)));
    let (path, query) = without_fragment
        .split_once('?')
        .map_or((without_fragment, ""), |(path, query)| (path, query));
    let api_endpoint = newznab::build_api_url(&config.base_url, &[]);
    if !path
        .trim_end_matches('/')
        .eq_ignore_ascii_case(api_endpoint.trim_end_matches('/'))
    {
        return nzb_url.to_string();
    }
    let mut has_id = false;
    let mut has_nonempty_t = false;
    for parameter in query.split('&') {
        let (name, value) = parameter.split_once('=').unwrap_or((parameter, ""));
        if name.eq_ignore_ascii_case("id") && !value.trim().is_empty() {
            has_id = true;
        }
        if name.eq_ignore_ascii_case("t") && !value.trim().is_empty() {
            has_nonempty_t = true;
        }
    }
    if !has_id || has_nonempty_t {
        return nzb_url.to_string();
    }

    let mut parameters = Vec::new();
    let mut function_written = false;
    for parameter in query.split('&').filter(|part| !part.is_empty()) {
        let name = parameter.split('=').next().unwrap_or_default();
        if name.eq_ignore_ascii_case("t") && !function_written {
            parameters.push("t=get".to_string());
            function_written = true;
        } else {
            parameters.push(parameter.to_string());
        }
    }
    if !function_written {
        parameters.push("t=get".to_string());
    }
    let mut result = format!("{path}?{}", parameters.join("&"));
    if let Some(fragment) = fragment {
        result.push('#');
        result.push_str(fragment);
    }
    result
}

/// Arama sonucunun NZB'sini geçici dizine indirir ve dosya yolunu döndürür.
/// Yanıtın gerçekten NZB olduğu kök öğe kokusuyla doğrulanır; HTML hata
/// sayfaları oynatıcıya kadar ilerleyemez.
///
/// `download_dir`: Dart tarafının `path_provider` ile verdiği uygulama önbellek
/// dizini. Android'de `std::env::temp_dir()` kullanılamaz (`TMPDIR` yok, `/tmp`
/// yazılamaz — Android TV raporu); None/boş ise masaüstünde çalışan eski
/// davranışa (sistem temp + `zanzibarr-nzb`) düşülür.
pub fn newznab_download_nzb(
    config: IndexerConfigDto,
    nzb_url: String,
    suggested_name: String,
    download_dir: Option<String>,
) -> Result<String, String> {
    let mut current_url = with_indexer_api_key(&config, &nzb_url);
    let mut response = RUNTIME
        .block_on(http::http_get(
            &current_url,
            MAX_NZB_BYTES,
            DOWNLOAD_TIMEOUT,
        ))
        .map_err(map_http_error)?;

    // A stale embedded credential gets one chance to recover. A 400 is never
    // a credential-rewrite signal; only its explicit missing-`t` protocol case
    // receives the narrowly scoped repair below.
    if response.status == 401 {
        let renewed_url = renew_indexer_api_key(&config, &current_url);
        if renewed_url != current_url {
            current_url = renewed_url;
            response = RUNTIME
                .block_on(http::http_get(
                    &current_url,
                    MAX_NZB_BYTES,
                    DOWNLOAD_TIMEOUT,
                ))
                .map_err(map_http_error)?;
        }
    }
    if is_missing_t_error(&response) {
        let repaired_url = with_newznab_get_function(&config, &current_url);
        if repaired_url != current_url {
            response = RUNTIME
                .block_on(http::http_get(
                    &repaired_url,
                    MAX_NZB_BYTES,
                    DOWNLOAD_TIMEOUT,
                ))
                .map_err(map_http_error)?;
        }
    }
    let body = checked_response_body(response)?;
    let looks_nzb = body
        .get(..4096)
        .is_some_and(|head| head.contains("<nzb") || head.contains("<!DOCTYPE nzb"));
    if !looks_nzb {
        return Err("downloaded content is not an NZB".to_string());
    }

    let dir = download_dir_path(download_dir);
    std::fs::create_dir_all(&dir)
        .map_err(|error| format!("could not create temp directory: {error}"))?;
    let filename = format!(
        "{}-{}.nzb",
        sanitize_filename(&suggested_name),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0)
    );
    let path = dir.join(filename);
    std::fs::write(&path, body).map_err(|error| format!("could not write NZB: {error}"))?;
    Ok(path.to_string_lossy().into_owned())
}

/// NZB indirme dizinini seçer: Dart'ın verdiği geçerli yol öncelikli; yoksa
/// sistem temp'i altında `zanzibarr-nzb` (masaüstü/CLI davranışı).
pub(crate) fn download_dir_path(download_dir: Option<String>) -> std::path::PathBuf {
    download_dir
        .filter(|dir| !dir.trim().is_empty())
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::env::temp_dir().join("zanzibarr-nzb"))
}

/// Dosya adını platform-güvenli karakterlere indirger (en çok 60 karakter).
pub(crate) fn sanitize_filename(name: &str) -> String {
    let sanitized: String = name
        .chars()
        .map(|c| {
            if c.is_alphanumeric() || matches!(c, '-' | '_' | '.') {
                c
            } else {
                '_'
            }
        })
        .take(60)
        .collect();
    let sanitized = sanitized.trim_matches(['.', '_']).to_string();
    if sanitized.is_empty() {
        "arama-sonucu".to_string()
    } else {
        sanitized
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dosya_adi_temizligi() {
        assert_eq!(
            sanitize_filename("Fight.Club.1999-GROUP"),
            "Fight.Club.1999-GROUP"
        );
        assert_eq!(
            sanitize_filename("a/b\\c:d*e?f\"g<h>i|j"),
            "a_b_c_d_e_f_g_h_i_j"
        );
        assert_eq!(sanitize_filename("   "), "arama-sonucu");
        assert_eq!(sanitize_filename("...___"), "arama-sonucu");
        assert_eq!(sanitize_filename(&"x".repeat(200)).len(), 60);
    }

    #[test]
    fn indirme_dizini_secimi() {
        // Dart'ın verdiği dizin aynen kullanılır.
        assert_eq!(
            download_dir_path(Some("/data/user/0/app/cache".into())),
            std::path::PathBuf::from("/data/user/0/app/cache")
        );
        // Boş/boşluklu dizin ve None sistem temp'ine düşer.
        let fallback = std::env::temp_dir().join("zanzibarr-nzb");
        assert_eq!(download_dir_path(None), fallback);
        assert_eq!(download_dir_path(Some("   ".into())), fallback);
    }

    #[test]
    fn dolu_indirme_kimlikleri_ve_imzali_url_degistirilmez() {
        let config = IndexerConfigDto {
            id: "streamnzb".to_string(),
            base_url: "http://localhost:6767/newznab".to_string(),
            api_key: "current key+&".to_string(),
        };
        for url in [
            "http://LOCALHOST:6767/newznab/api?apikey=stale&id=sealed&t=get",
            "http://localhost:6767/newznab/api?apiKey=old&t=get&api_key=older&id=x",
            "http://localhost:6767/newznab/api?apikey=&apiKey=valid&t=get&id=x",
            "http://localhost:6767/newznab/api?apikey=valid&id=a%2Bb%2Fc&t=get&sig=x%2By%3D&part=1&part=2#keep",
        ] {
            assert_eq!(with_indexer_api_key(&config, url), url);
        }
    }

    #[test]
    fn yalniz_eksik_veya_bos_indirme_kimligi_tamamlanir() {
        let config = IndexerConfigDto {
            id: "streamnzb".to_string(),
            base_url: "http://localhost:6767/newznab".to_string(),
            api_key: "current key+&%".to_string(),
        };
        // Başka parametrenin değerindeki "apikey=" anahtar varmış gibi sayılmaz.
        assert_eq!(
            with_indexer_api_key(
                &config,
                "http://localhost:6767/newznab/api?t=get&id=apikey=not-a-key"
            ),
            "http://localhost:6767/newznab/api?t=get&id=apikey=not-a-key&apikey=current%20key%2B%26%25"
        );
        assert_eq!(
            with_indexer_api_key(
                &config,
                "http://localhost:6767/newznab/api?apiKey=&t=get&id=a%2Bb&api_key=#keep"
            ),
            "http://localhost:6767/newznab/api?apikey=current%20key%2B%26%25&t=get&id=a%2Bb#keep"
        );
    }

    #[test]
    fn bayat_kimlik_yenileme_yalniz_401_yardimcisinda_yapilir() {
        let config = IndexerConfigDto {
            id: "streamnzb".to_string(),
            base_url: "http://localhost:6767/newznab".to_string(),
            api_key: "current key+&".to_string(),
        };
        assert_eq!(
            renew_indexer_api_key(
                &config,
                "http://LOCALHOST:6767/newznab/api?apikey=stale&id=sealed&t=get"
            ),
            "http://LOCALHOST:6767/newznab/api?apikey=current%20key%2B%26&id=sealed&t=get"
        );
    }

    #[test]
    fn eksik_t_yalniz_api_indirme_adresinde_ve_id_ile_tamamlanir() {
        let config = IndexerConfigDto {
            id: "streamnzb".to_string(),
            base_url: "http://localhost:6767/newznab".to_string(),
            api_key: "current".to_string(),
        };
        assert_eq!(
            with_newznab_get_function(
                &config,
                "http://LOCALHOST:6767/newznab/api?apikey=old&id=a%2Bb&sig=x%2By#keep"
            ),
            "http://LOCALHOST:6767/newznab/api?apikey=old&id=a%2Bb&sig=x%2By&t=get#keep"
        );
        assert_eq!(
            with_newznab_get_function(
                &config,
                "http://localhost:6767/newznab/api?t=&apikey=old&id=x"
            ),
            "http://localhost:6767/newznab/api?t=get&apikey=old&id=x"
        );
        for url in [
            "http://localhost:6767/other/api?apikey=old&id=x",
            "http://localhost:6767/newznab/api?apikey=old",
            "http://localhost:6767/newznab/api?t=search&apikey=old&id=x",
            "http://other.example/newznab/api?apikey=old&id=x",
        ] {
            assert_eq!(with_newznab_get_function(&config, url), url);
        }
    }

    #[test]
    fn indirme_anahtari_baska_origine_sizmaz() {
        let config = IndexerConfigDto {
            id: "streamnzb".to_string(),
            base_url: "http://localhost:6767/newznab".to_string(),
            api_key: "current".to_string(),
        };
        for url in [
            "http://localhost:6768/newznab/api?t=get&id=x",
            "http://other.example/newznab/api?t=get&id=x&apikey=stale",
            "not-a-url",
        ] {
            assert_eq!(with_indexer_api_key(&config, url), url);
        }
        let no_key = IndexerConfigDto {
            api_key: String::new(),
            ..config
        };
        let url = "http://localhost:6767/newznab/api?t=get&id=x&apikey=stale";
        assert_eq!(with_indexer_api_key(&no_key, url), url);
    }

    // ---- search_sources: cok kaynakli arama (yerel sunucularla) ----------

    use crate::api::easynews::test_utils::spawn_responder;

    fn http_status_wrap(status: u16, reason: &str, body: &str) -> &'static str {
        Box::leak(
            format!(
                "HTTP/1.1 {status} {reason}\r\nContent-Length: {}\r\n\r\n{}",
                body.len(),
                body
            )
            .into_boxed_str(),
        )
    }

    fn http_wrap(body: &'static str) -> &'static str {
        http_status_wrap(200, "OK", body)
    }

    fn spawn_sequence_responder(
        responses: Vec<&'static str>,
    ) -> (u16, std::sync::Arc<std::sync::Mutex<Vec<String>>>) {
        use std::io::{Read, Write};

        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let captured = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let task_captured = captured.clone();
        std::thread::spawn(move || {
            for response in responses {
                let (mut stream, _) = listener.accept().unwrap();
                let mut request = Vec::new();
                let mut buffer = [0u8; 4096];
                loop {
                    let read = stream.read(&mut buffer).unwrap();
                    if read == 0 {
                        break;
                    }
                    request.extend_from_slice(&buffer[..read]);
                    if request.windows(4).any(|window| window == b"\r\n\r\n") {
                        break;
                    }
                }
                task_captured
                    .lock()
                    .unwrap()
                    .push(String::from_utf8_lossy(&request).into_owned());
                stream.write_all(response.as_bytes()).unwrap();
            }
        });
        (port, captured)
    }

    fn local_indexer_config(port: u16) -> IndexerConfigDto {
        IndexerConfigDto {
            id: format!("idx{port}").to_string(),
            base_url: format!("http://127.0.0.1:{port}"),
            api_key: "anahtar".to_string(),
        }
    }

    #[test]
    fn streamnzb_gecerli_indirme_urlsi_byte_byte_korunur() {
        let nzb: &'static str = Box::leak(
            format!(
                "<?xml version=\"1.0\"?><nzb><!--{}--></nzb>",
                "x".repeat(4096)
            )
            .into_boxed_str(),
        );
        let response = http_wrap(nzb);
        let (port, captured) = spawn_responder(response);
        let mut config = local_indexer_config(port);
        config.api_key = "a".repeat(64);
        let dir = std::env::temp_dir().join(format!(
            "zanzibarr-newznab-download-test-{}-{port}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let path = newznab_download_nzb(
            config,
            format!(
                "http://127.0.0.1:{port}/newznab/api?apikey={}&id=A-b_c123&t=get",
                "a".repeat(64)
            ),
            "Movie.2024".to_string(),
            Some(dir.to_string_lossy().into_owned()),
        )
        .unwrap();
        assert!(std::fs::read_to_string(path).unwrap().contains("<nzb"));
        let request = String::from_utf8_lossy(&captured.lock().unwrap()).into_owned();
        assert!(
            request.starts_with(&format!(
                "GET /newznab/api?apikey={}&id=A-b_c123&t=get HTTP/1.1\r\n",
                "a".repeat(64)
            )),
            "unexpected request target"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn bayat_anahtar_yalniz_401_sonrasinda_bir_kez_yenilenir() {
        let nzb: &'static str = Box::leak(
            format!(
                "<?xml version=\"1.0\"?><nzb><!--{}--></nzb>",
                "x".repeat(4096)
            )
            .into_boxed_str(),
        );
        let (port, captured) = spawn_sequence_responder(vec![
            http_status_wrap(
                401,
                "Unauthorized",
                "<error code=\"100\" description=\"Incorrect user credentials\"/>",
            ),
            http_wrap(nzb),
        ]);
        let mut config = local_indexer_config(port);
        config.api_key = "current key".to_string();
        let dir = std::env::temp_dir().join(format!(
            "zanzibarr-newznab-auth-retry-test-{}-{port}",
            std::process::id()
        ));
        let path = newznab_download_nzb(
            config,
            format!("http://127.0.0.1:{port}/newznab/api?apikey=stale&id=sealed&t=get"),
            "Movie.2024".to_string(),
            Some(dir.to_string_lossy().into_owned()),
        )
        .unwrap();
        assert!(std::fs::read_to_string(path).unwrap().contains("<nzb"));
        let requests = captured.lock().unwrap();
        assert_eq!(requests.len(), 2);
        assert!(
            requests[0].starts_with("GET /newznab/api?apikey=stale&id=sealed&t=get HTTP/1.1\r\n")
        );
        assert!(requests[1]
            .starts_with("GET /newznab/api?apikey=current%20key&id=sealed&t=get HTTP/1.1\r\n"));
        drop(requests);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn streamnzb_eksik_t_yanitinda_get_tamamlama_testi() {
        let nzb: &'static str = Box::leak(
            format!("<?xml version=\"1.0\"?><nzb><!--{}--></nzb>", "x".repeat(4096))
                .into_boxed_str(),
        );
        let (port, captured) = spawn_sequence_responder(vec![
            http_status_wrap(
                400,
                "Bad Request",
                "<error code=\"200\" description=\"Missing parameter (t)\"/>",
            ),
            http_wrap(nzb),
        ]);
        let mut config = local_indexer_config(port);
        config.base_url = format!("http://127.0.0.1:{port}/newznab");
        config.api_key = "current".to_string();
        let dir = std::env::temp_dir().join(format!(
            "zanzibarr-newznab-missing-t-test-{}-{port}",
            std::process::id()
        ));
        let path = newznab_download_nzb(
            config,
            format!("http://127.0.0.1:{port}/newznab/api?apikey=current&id=A-b_c123"),
            "Movie.2024".to_string(),
            Some(dir.to_string_lossy().into_owned()),
        )
        .unwrap();
        assert!(std::fs::read_to_string(path).unwrap().contains("<nzb"));
        let requests = captured.lock().unwrap();
        assert_eq!(requests.len(), 2);
        assert!(requests[0].starts_with(
            "GET /newznab/api?apikey=current&id=A-b_c123 HTTP/1.1\r\n"
        ));
        assert!(requests[1].starts_with(
            "GET /newznab/api?apikey=current&id=A-b_c123&t=get HTTP/1.1\r\n"
        ));
        drop(requests);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn http_400_yeniden_yazma_tetiklemez_ve_guvenli_neden_gosterir() {
        let (port, captured) = spawn_sequence_responder(vec![http_status_wrap(
            400,
            "Bad Request",
            "<error code=\"200\" description=\"Missing parameter (id)\"/>",
        )]);
        let mut config = local_indexer_config(port);
        config.api_key = "current key".to_string();
        let error = newznab_download_nzb(
            config,
            format!("http://127.0.0.1:{port}/newznab/api?apikey=stale&t=get"),
            "Movie.2024".to_string(),
            Some(std::env::temp_dir().to_string_lossy().into_owned()),
        )
        .unwrap_err();
        assert_eq!(
            error,
            "indexer returned HTTP 400 (Newznab 200: missing parameter: id)"
        );
        assert!(!error.contains("stale"));
        assert!(!error.contains("current key"));
        assert_eq!(captured.lock().unwrap().len(), 1);
    }

    #[test]
    fn indexer_hata_metnindeki_gizli_veri_arayuze_tasinmaz() {
        let response = http::HttpResponse {
            status: 400,
            headers: Vec::new(),
            body: b"<error code=\"200\" description=\"apikey=current key at http://secret/\"/>"
                .to_vec(),
        };
        let error = checked_response_body(response).unwrap_err();
        assert_eq!(
            error,
            "indexer returned HTTP 400 (Newznab 200: missing parameter)"
        );
        assert!(!error.contains("current key"));
        assert!(!error.contains("secret"));
    }

    fn local_easynews_config(port: u16) -> crate::api::easynews::EasynewsConfigDto {
        crate::api::easynews::EasynewsConfigDto {
            base_url: format!("http://127.0.0.1:{port}"),
            username: "kullanici".to_string(),
            password: "TESTPASS123".to_string(),
        }
    }

    const MERGE_RSS: &str = r#"<?xml version="1.0"?>
<rss version="2.0">
  <channel>
    <title>Idx</title>
    <newznab:response offset="0" total="1" xmlns:newznab="http://x"/>
    <item>
      <title>Movie.2024.2160p.WEB-DL.HEVC-GRP</title>
      <link>http://127.0.0.1/api?t=get&amp;id=m1</link>
      <newznab:attr name="size" value="16106127360" xmlns:newznab="http://x"/>
    </item>
  </channel>
</rss>"#;

    /// İkinci indexer yanıtı: aynı release kopyası + benzersiz bir sonuç.
    /// Çoklu indexer dedup'ı iki durumda birlikte sınar.
    const MERGE_RSS2: &str = r#"<?xml version="1.0"?>
<rss version="2.0">
  <channel>
    <title>Idx2</title>
    <newznab:response offset="0" total="7" xmlns:newznab="http://x"/>
    <item>
      <title>Movie.2024.2160p.WEB-DL.HEVC-GRP</title>
      <link>http://127.0.0.1/api?t=get&amp;id=dup</link>
      <newznab:attr name="size" value="16106127360" xmlns:newznab="http://x"/>
    </item>
    <item>
      <title>Dizi.S01E01.1080p.WEB-DL-GRP</title>
      <link>http://127.0.0.1/api?t=get&amp;id=d2</link>
      <newznab:attr name="size" value="734003200" xmlns:newznab="http://x"/>
    </item>
  </channel>
</rss>"#;

    const MERGE_JSON: &str = r#"{"results": 2, "data": [
        {"hash": "e1", "fn": "Movie.2024.2160p.WEB-DL.HEVC-GRP", "extension": ".mkv",
         "size": 16106127360, "type": "VIDEO", "sig": "sig-bir"},
        {"hash": "e2", "fn": "Dizi.S01E01.1080p.WEB-DL-GRP", "extension": ".mkv",
         "size": 734003200, "type": "VIDEO", "sig": "sig-iki"}
    ]}"#;

    #[test]
    fn search_sources_birlestirir_ve_tekillestirir() {
        let (indexer_port, _c1) = spawn_responder(http_wrap(MERGE_RSS));
        let (easynews_port, _c2) = spawn_responder(http_wrap(MERGE_JSON));

        let page = search_sources(
            Some(vec![local_indexer_config(indexer_port)]),
            Some(local_easynews_config(easynews_port)),
            "movie".to_string(),
            50,
            0,
        )
        .unwrap();

        // Ayni release iki kaynakta da var: indexer kopyasi tutulur, easynews
        // kopyasi elenir; easynews'in benzersiz sonucu eklenir.
        assert_eq!(page.items.len(), 2);
        assert_eq!(page.items[0].title, "Movie.2024.2160p.WEB-DL.HEVC-GRP");
        assert_eq!(page.items[0].source, "indexer");
        assert_eq!(page.items[1].title, "Dizi.S01E01.1080p.WEB-DL-GRP");
        assert_eq!(page.items[1].source, "easynews");
        assert!(page.items[1].nzb_url.starts_with("easynews:e2|"));
        // Karma listede "toplam" gizlenir.
        assert_eq!(page.total, None);
    }

    #[test]
    fn search_sources_yalniz_easynews_donustoplam_tasir() {
        let (easynews_port, _c2) = spawn_responder(http_wrap(MERGE_JSON));
        let page = search_sources(
            None,
            Some(local_easynews_config(easynews_port)),
            "dizi".to_string(),
            50,
            0,
        )
        .unwrap();
        assert_eq!(page.items.len(), 2);
        assert!(page.items.iter().all(|item| item.source == "easynews"));
        assert_eq!(page.total, Some(2));
    }

    #[test]
    fn search_sources_eksik_yapilandirma_kaynagi_dislar() {
        let (easynews_port, _c2) = spawn_responder(http_wrap(MERGE_JSON));
        // Bos api anahtari: indexer katilmaz, yalniz easynews sorgulanir.
        let page = search_sources(
            Some(vec![IndexerConfigDto {
                id: "bos".to_string(),
                base_url: "http://127.0.0.1:1".to_string(),
                api_key: String::new(),
            }]),
            Some(local_easynews_config(easynews_port)),
            "dizi".to_string(),
            50,
            0,
        )
        .unwrap();
        assert!(page.items.iter().all(|item| item.source == "easynews"));
    }

    #[test]
    fn search_sources_kismi_hata_diger_kaynaktan_doner() {
        let (indexer_port, _c1) =
            spawn_responder("HTTP/1.1 500 Broken\r\nContent-Length: 0\r\n\r\n");
        let (easynews_port, _c2) = spawn_responder(http_wrap(MERGE_JSON));
        let page = search_sources(
            Some(vec![local_indexer_config(indexer_port)]),
            Some(local_easynews_config(easynews_port)),
            "movie".to_string(),
            50,
            0,
        )
        .unwrap();
        assert!(!page.items.is_empty());
        assert!(page.items.iter().all(|item| item.source == "easynews"));
    }

    #[test]
    fn search_sources_tam_hata_veya_kaynak_yok() {
        let result = search_sources(None, None, "x".to_string(), 50, 0);
        let Err(error) = result else {
            panic!("kaynak yok hatasi bekleniyordu");
        };
        assert_eq!(error, "no search source configured");

        let (dead_indexer, _c1) =
            spawn_responder("HTTP/1.1 500 Broken\r\nContent-Length: 0\r\n\r\n");
        let (dead_easynews, _c2) =
            spawn_responder("HTTP/1.1 500 Broken\r\nContent-Length: 0\r\n\r\n");
        let result = search_sources(
            Some(vec![local_indexer_config(dead_indexer)]),
            Some(local_easynews_config(dead_easynews)),
            "x".to_string(),
            50,
            0,
        );
        let Err(error) = result else {
            panic!("durum hatasi bekleniyordu");
        };
        assert!(error.contains("500"), "beklenen durum hatasi: {error}");
    }

    #[test]
    fn search_sources_coklu_indexer_etiketleriyle_birlestirir() {
        let (first_port, _c1) = spawn_responder(http_wrap(MERGE_RSS));
        let (second_port, _c2) = spawn_responder(http_wrap(MERGE_RSS2));

        let page = search_sources(
            Some(vec![
                local_indexer_config(first_port),
                local_indexer_config(second_port),
            ]),
            None,
            "movie".to_string(),
            50,
            0,
        )
        .unwrap();

        // Aynı release iki hesapta da var: listede önce gelen (ilk hesap)
        // kopyası tutulur; benzersiz sonuç birleşir. Her öğe kendi hesabının
        // profil kimliğini (`source_id`) taşır.
        assert_eq!(page.items.len(), 2);
        assert_eq!(page.items[0].title, "Movie.2024.2160p.WEB-DL.HEVC-GRP");
        assert_eq!(page.items[0].source_id, format!("idx{first_port}"));
        assert_eq!(page.items[1].title, "Dizi.S01E01.1080p.WEB-DL-GRP");
        assert_eq!(page.items[1].source_id, format!("idx{second_port}"));
        // Çoklu indexerda "toplam" sayfa semantiği taşımaz: gizlenir.
        assert_eq!(page.total, None);
    }

    #[test]
    fn search_sources_indexerlerden_biri_duserse_kalan_doner() {
        let (dead_port, _c1) = spawn_responder("HTTP/1.1 500 Broken\r\nContent-Length: 0\r\n\r\n");
        let (alive_port, _c2) = spawn_responder(http_wrap(MERGE_RSS));

        let page = search_sources(
            Some(vec![
                local_indexer_config(dead_port),
                local_indexer_config(alive_port),
            ]),
            None,
            "movie".to_string(),
            50,
            0,
        )
        .unwrap();

        // Düşen hesap sessizce atlanır; ayakta kalanın sonuçları döner.
        assert_eq!(page.items.len(), 1);
        assert_eq!(page.items[0].source_id, format!("idx{alive_port}"));
        // Tek indexer ayakta kaldı: onun "toplam"ı sayfa semantiği taşır.
        assert_eq!(page.total, Some(1));
    }
}
