/// Backend-neutral visibility controls used by PlaybackTabsScreen.
/// media_kit PlayerScreen implements this interface; TV profiles do not need
/// to import media_kit just to compile the shared workspace.
abstract interface class PlaybackTabController {
  String get displayName;

  Future<void> pauseForBackground();

  Future<void> resumeForBackground();
}
