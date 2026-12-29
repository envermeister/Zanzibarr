import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zanzibarr/l10n/app_localizations.dart';
import 'package:zanzibarr/update/update_dialog.dart';
import 'package:zanzibarr/update/update_service.dart';

import 'l10n_test_helper.dart';

class _FakeUpdateService extends UpdateService {
  final installCompleter = Completer<void>();
  ValueChanged<double>? progress;

  @override
  bool get canAutoInstall => true;

  @override
  Future<void> install(
    ReleaseInfo release, {
    ValueChanged<double>? onProgress,
  }) {
    progress = onProgress;
    return installCompleter.future;
  }
}

void main() {
  testWidgets('progress callback is safe after the dialog is disposed', (
    tester,
  ) async {
    final service = _FakeUpdateService();
    const release = ReleaseInfo(
      tag: 'v9.9.9',
      version: '9.9.9',
      notes: 'Notes',
      pageUrl: 'https://example.com/release',
      assets: {},
    );
    await tester.pumpWithL10n(
      Builder(
        builder: (context) => UpdateDialog(
          release: release,
          service: service,
          l10n: AppLocalizations.of(context),
        ),
      ),
    );
    await tester.tap(find.text('Şimdi güncelle'));
    await tester.pump();
    expect(service.progress, isNotNull);

    await tester.pumpWidget(const SizedBox.shrink());
    service.progress!(0.5);
    await tester.pump();
    expect(tester.takeException(), isNull);
    service.installCompleter.complete();
  });
}
