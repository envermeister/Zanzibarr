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

    final workflow = File(
      '.github/workflows/android-build.yml',
    ).readAsStringSync();
    expect(workflow, contains('Prepare persistent Android release signing'));
    expect(workflow, contains('Missing Android signing secrets:'));
    expect(workflow, contains('Android keystore certificate verified:'));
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

  test('Android signing verifier has valid shell syntax', () {
    final result = Process.runSync('bash', [
      '-n',
      'tools/verify_android_signing.sh',
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
  });
}
