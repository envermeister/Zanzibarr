import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// Minimal media_kit player for a downloaded local trailer. The shared catalog
/// does not import this backend; main.dart registers it through PlayerLauncher.
class LocalVideoPlayer extends StatefulWidget {
  const LocalVideoPlayer({super.key, required this.uri, required this.onError});

  final Uri uri;
  final VoidCallback onError;

  @override
  State<LocalVideoPlayer> createState() => _LocalVideoPlayerState();
}

class _LocalVideoPlayerState extends State<LocalVideoPlayer> {
  late final Player _player;
  late final VideoController _controller;

  @override
  void initState() {
    super.initState();
    _player = Player();
    _controller = VideoController(_player);
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      await _player.open(Media(widget.uri.toString()));
    } catch (_) {
      if (mounted) widget.onError();
    }
  }

  @override
  void dispose() {
    unawaited(_player.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Video(controller: _controller);
}
