import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Search-specific preferences; kept separate from playback defaults.
class SearchPreferencesStore {
  SearchPreferencesStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;
  static const _hideRarKey = 'search.hideRarResults';

  Future<bool> loadHideRarResults() async {
    try {
      return (await _storage.read(key: _hideRarKey)) == 'true';
    } catch (_) {
      return false;
    }
  }

  Future<void> saveHideRarResults(bool value) =>
      _storage.write(key: _hideRarKey, value: value ? 'true' : 'false');
}
