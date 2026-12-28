import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final html = File('assets/settings_ui/index.html').readAsStringSync();

  test(
    'web settings defaults to English and offers an independent selector',
    () {
      expect(html, contains('<html lang="en">'));
      expect(html, isNot(contains('<html lang="tr">')));
      expect(html, contains('id="web_locale"'));
      expect(html, contains("const browserLocale = '__BROWSER_LOCALE__';"));
      expect(html, contains('zanzibarr.webSettingsLocale'));
      expect(html, contains('applyLocale();'));
    },
  );

  test('every rendered translation key exists in both English and Turkish', () {
    final keys = <String>{};
    for (final pattern in <RegExp>[
      RegExp(r'data-i18n="([A-Za-z0-9]+)"'),
      RegExp(r'data-i18n-placeholder="([A-Za-z0-9]+)"'),
      RegExp(r"(?<![A-Za-z0-9_])t\('([A-Za-z0-9]+)'\)"),
    ]) {
      keys.addAll(pattern.allMatches(html).map((match) => match.group(1)!));
    }
    expect(keys, isNotEmpty);
    for (final key in keys) {
      final definitions = RegExp('\\b$key\\s*:').allMatches(html).length;
      expect(
        definitions,
        greaterThanOrEqualTo(2),
        reason: '$key must have English and Turkish definitions',
      );
    }
  });

  test(
    'only the non-secret web locale code is persisted in browser storage',
    () {
      final writes = RegExp(
        r'localStorage\.setItem\(([^)]+)\)',
      ).allMatches(html).toList();
      expect(writes, hasLength(1));
      expect(writes.single.group(0), contains('zanzibarr.webSettingsLocale'));
      expect(writes.single.group(0), isNot(contains('token')));
    },
  );
}
