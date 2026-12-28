import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zanzibarr/settings/search_preferences.dart';

const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
final _memory = <String, String>{};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    _memory.clear();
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
  });

  test('RAR filter is off by default and persists', () async {
    final store = SearchPreferencesStore();
    expect(await store.loadHideRarResults(), isFalse);
    await store.saveHideRarResults(true);
    expect(await store.loadHideRarResults(), isTrue);
    expect(_memory['search.hideRarResults'], 'true');
    await store.saveHideRarResults(false);
    expect(await store.loadHideRarResults(), isFalse);
  });
}
