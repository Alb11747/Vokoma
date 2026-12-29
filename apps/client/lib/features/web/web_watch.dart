import 'package:flutter/foundation.dart';

import '../../api/library.dart';
import '../../engine/player_engine.dart';
import '../../sync/watch_state.dart';
import '../player/player_controller.dart';

/// Where watch state joins the web app. This one keeps nothing: every video
/// starts at its beginning. Storage and sync for the browser extend it, and
/// `main_web.dart` passes theirs to `WebApp`.
class WebWatch {
  const WebWatch();

  /// The files that a folder has now.
  void listed(MediaPlace place, Iterable<FileEntry> files) {}

  /// Where [file] opens. An error counts as the beginning.
  Future<Duration> startOf(FileEntry file, MediaPlace place) async => Duration.zero;

  /// [file] is open in [controller]. What this returns is called once when the
  /// player closes, before the engine does. A player that fails later and is
  /// tried again does not call this again. From the failure until then the
  /// engine is [EngineState.idle] and its position is 0, which must not be
  /// saved.
  VoidCallback? opened(PlayerController controller, FileEntry file, MediaPlace place) => null;

  /// Sends what the server does not have yet. Signing out waits for it.
  Future<void> beforeSignOut() async {}
}
