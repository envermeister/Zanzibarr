import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import 'update_service.dart';

/// New-version dialog shared by startup and the manual Settings check.
/// Android downloads the APK; other platforms open the release page.
class UpdateDialog extends StatefulWidget {
  const UpdateDialog({
    super.key,
    required this.release,
    required this.service,
    required this.l10n,
  });

  final ReleaseInfo release;
  final UpdateService service;
  final AppLocalizations l10n;

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog> {
  bool _downloading = false;
  double _progress = 0;

  Future<void> _install() async {
    final l10n = widget.l10n;
    setState(() => _downloading = true);
    try {
      await widget.service.install(
        widget.release,
        onProgress: (value) {
          if (mounted) setState(() => _progress = value);
        },
      );
      if (mounted) Navigator.of(context).pop();
    } catch (error) {
      if (!mounted) return;
      setState(() => _downloading = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.updateFailed('$error'))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = widget.l10n;
    final release = widget.release;
    return PopScope(
      canPop: !_downloading,
      child: AlertDialog(
        title: Text(l10n.updateAvailable),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Text(
              release.notes.trim(),
              style: const TextStyle(fontSize: 12.5, height: 1.45),
            ),
          ),
        ),
        actions: [
          if (_downloading)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: LinearProgressIndicator(
                value: _progress > 0 ? _progress : null,
                semanticsLabel: l10n.updateDownloading,
              ),
            )
          else ...[
            TextButton(
              onPressed: () {
                widget.service.skipVersion(release.version);
                Navigator.of(context).pop();
              },
              child: Text(l10n.updateSkip),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(l10n.updateLater),
            ),
            FilledButton(
              onPressed: _install,
              child: Text(
                widget.service.canAutoInstall
                    ? l10n.updateNow
                    : l10n.updateOpenPage,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
