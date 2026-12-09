# Android builds and update signing

## Why older updates failed

Android allows an in-place update only when the package name and signing certificate are compatible. Older Zanzibarr CI jobs used `signingConfigs.getByName("debug")`; every fresh runner generated a different debug key. For example, the public v2.2 and v2.3 arm64 APKs have different certificate SHA-256 digests, so Android rejects the update even when the download itself succeeds.

Changing between split and universal APKs does **not** change this requirement. The universal APK remains available for manual installation, but it is not a signing fix.

## Persistent release identity

The release certificate SHA-256 is public and intentionally checked by CI:

```text
91b2cb881ddc26b43eae6e50ce64650cb6437f709ee53a03d4a53f7db48f8510
```

The private material is not in the repository. It is backed up in the owner's macOS keychain under service `zanzibarr` with these account names:

- `android-release-keystore-base64`
- `android-release-keystore-password`
- `android-release-key-password`
- `android-release-key-alias`

The same values are stored as GitHub Actions secrets with names prefixed by `ZANZIBARR_ANDROID_`:

- `ZANZIBARR_ANDROID_KEYSTORE_BASE64`
- `ZANZIBARR_ANDROID_KEYSTORE_PASSWORD`
- `ZANZIBARR_ANDROID_KEY_PASSWORD`
- `ZANZIBARR_ANDROID_KEY_ALIAS`

Do not generate or replace this identity during a routine release. Losing both backups means users cannot receive an in-place update under this certificate.

## CI behavior

`.github/workflows/android-build.yml`:

1. Exposes the signing secrets at job level so every Gradle build step receives the same identity, validates that all four values exist, decodes the keystore into `$RUNNER_TEMP` with owner-only permissions and exports its path through `ZANZIBARR_ANDROID_KEYSTORE_PATH`. The decoded keystore's public certificate is verified before compilation, and missing persistent signing is fatal under `CI=true`.
2. Uses the persistent identity for split and universal release APKs through `android/app/build.gradle.kts`.
3. Runs `tools/verify_android_signing.sh` against every APK before packaging. Both build-tools 36 (`Signer #1`) and 37 (`V2`/`V3` signer labels) output forms are covered by tests. A missing secret, malformed keystore or unexpected certificate fails the build.
4. Removes the temporary keystore with an `always()` cleanup step. Secret values are never printed or placed in command arguments.

Local development retains Flutter's debug signing fallback when the four environment variables are absent. Use the CI artifact when testing the release/update path; a locally debug-signed APK has a different identity and cannot update the CI-signed installation.

## One-time migration for existing installations

The first persistently signed package cannot match the random debug certificate used by an older installed build. Android therefore requires a **one-time uninstall followed by installation of the new package**. This is not something the app can bypass safely.

Uninstalling normally clears that app's local settings and history. The user must enter provider/indexer/subtitle settings again after reinstalling. Once the persistently signed package is installed, subsequent APK and OTA updates keep the same certificate and no further reinstall should be needed.

Existing published v2.1/v2.2/v2.3 assets remain unchanged. The migration begins with the first CI/release package produced after the persistent-signing workflow was introduced.

For users who cannot access the GitHub Artifacts UI, the independently verified CI APKs are also published in the separate **`ota-signing-test`** prerelease: <https://github.com/envermeister/Zanzibarr/releases/tag/ota-signing-test>. It provides direct arm64, v7a, x86_64 and universal APK downloads without changing latest stable v2.3 or its existing assets. The prerelease was subsequently updated with the Shield DV single-flight/output-verification and opt-in **Compatibility playback** recovery work; its direct links now serve those newer artifacts.
