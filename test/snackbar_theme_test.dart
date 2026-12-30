import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zanzibarr/app_shell.dart';
import 'package:zanzibarr/settings/ui_preferences.dart';

void main() {
  Future<void> verifyToast(WidgetTester tester, ThemeMode mode) async {
    final preferences = UiPreferencesController(UiPreferencesStore())
      ..themeMode = mode;
    await tester.pumpWidget(
      ZanzibarrApp(
        uiPreferences: preferences,
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () {
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(const SnackBar(content: Text('Readable toast')));
              },
              child: const Text('Show toast'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Show toast'));
    await tester.pump();
    final toastContext = tester.element(find.text('Readable toast'));
    final style = DefaultTextStyle.of(toastContext).style;
    expect(style.color, const Color(0xFFFFF59D));
    expect(style.fontWeight, FontWeight.w600);
    await tester.pump(const Duration(seconds: 5));
  }

  testWidgets('dark theme toast metni açık sarı ve okunabilir', (tester) async {
    await verifyToast(tester, ThemeMode.dark);
  });

  testWidgets('light theme toast metni de aynı kontrastı korur', (
    tester,
  ) async {
    await verifyToast(tester, ThemeMode.light);
  });
}
