import 'package:flutter/foundation.dart';

/// Monotonic revision of successful writes made through the web settings API.
/// Active screens listen and reload their current view of the same stores.
final settingsRevision = ValueNotifier<int>(0);
