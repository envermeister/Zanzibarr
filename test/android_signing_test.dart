import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Android release signing uses one persistent CI identity', () {
    final gradle = File('android/app/build.gradle.kts').readAsStringSync();
    for (final name in [
      'ZANZIBARR_ANDROID_KEYSTORE_PATH',
      'ZANZIBARR_ANDROID_KEYSTORE_PASSWORD',
      'ZANZIBARR_ANDROID_KEY_ALIAS',
      'ZANZIBARR_ANDROID_KEY_PASSWORD',
    ]) {
      expect(gradle, contains('System.getenv("$name")'));
    }
    expect(gradle, contains('signingConfigs.create("persistentRelease")'));
    expect(gradle, contains('signingConfigs.getByName("persistentRelease")'));
    // Local development remains convenient; the workflow itself must fail on
    // missing secrets before any release APK can be packaged.
    expect(gradle, contains('signingConfigs.getByName("debug")'));
    expect(
      gradle,
      contains(
        'Persistent Android signing secrets are required for CI release builds',
      ),
    );

    final workflow = File(
      '.github/workflows/android-build.yml',
    ).readAsStringSync();
    expect(workflow, contains('Prepare persistent Android release signing'));
    expect(workflow, contains('Missing Android signing secrets:'));
    expect(workflow, contains('Android keystore certificate verified:'));
    expect(
      workflow,
      contains('    env:\n      ZANZIBARR_ANDROID_KEYSTORE_BASE64:'),
      reason:
          'Gradle build steps need the job-level signing secrets, not only the prepare step',
    );
    expect(workflow, contains('Verify release signing continuity'));
    expect(workflow, contains('tools/verify_android_signing.sh'));
    expect(workflow, contains('if: always()'));
    expect(workflow, isNot(contains('REPLACE_WITH_PERSISTENT_CERT_SHA256')));

    final release = File('.github/workflows/release.yml').readAsStringSync();
    expect(
      release,
      contains(
        'android:\n    uses: ./.github/workflows/android-build.yml\n    secrets: inherit',
      ),
    );
  });

  test(
    'Android signing verifier accepts build-tools 36 and 37 output formats',
    () {
      const certificate =
          '91b2cb881ddc26b43eae6e50ce64650cb6437f709ee53a03d4a53f7db48f8510';
      final work = Directory.systemTemp.createTempSync('zanzibarr-apksigner');
      try {
        final apk = File('${work.path}/app.apk')..writeAsStringSync('fixture');
        final fake = File('${work.path}/apksigner');
        for (final prefix in ['Signer #1', 'V2 Signer', 'V3.0 Signer']) {
          fake.writeAsStringSync(
            '#!/usr/bin/env bash\n'
            "printf '%s\\n' '$prefix: certificate SHA-256 digest: $certificate'\n",
          );
          Process.runSync('chmod', ['+x', fake.path]);
          final result = Process.runSync(
            'tools/verify_android_signing.sh',
            [certificate, apk.path],
            environment: {...Platform.environment, 'APKSIGNER': fake.path},
          );
          expect(result.exitCode, 0, reason: '$prefix: ${result.stderr}');
        }
      } finally {
        work.deleteSync(recursive: true);
      }
    },
  );

  test('Android signing verifier has valid shell syntax', () {
    final result = Process.runSync('bash', [
      '-n',
      'tools/verify_android_signing.sh',
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
  });
}
