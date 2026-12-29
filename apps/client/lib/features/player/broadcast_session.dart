import 'dart:io';

import '../../api/api.dart';
import '../../sync/watch_state.dart';
import 'broadcast.dart';

/// Playback location can change between visits to the same verified part.
typedef PartSource = ({
  FileEntry file,
  MediaPlace place,
  Uri? local,
  Map<String, dynamic>? previews,
  File? image,
});

/// Metadata is frozen once per route. Download availability is checked again
/// before every switch. A missing copy must never turn into a stream.
class BroadcastSession {
  const BroadcastSession(this.timeline, this.files, this.initial, this.start, this.resolve);

  final BroadcastTimeline timeline;
  final Map<String, (FileEntry, MediaPlace)> files;
  final PartSource initial;
  final Duration start;
  final Future<PartSource?> Function(BroadcastPart part) resolve;
}
