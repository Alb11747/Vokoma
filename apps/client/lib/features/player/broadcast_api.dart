import '../../api/api.dart';
import 'broadcast.dart';

extension BroadcastApi on Api {
  /// Call once when opening an item. Keep the returned snapshot through all
  /// file switches, even if a later lookup returns a different revision.
  /// Null means play the requested item alone. Other errors propagate.
  Future<BroadcastTimeline?> broadcast(String itemId) async {
    if (!validBroadcastId(itemId)) throw ArgumentError.value(itemId, 'itemId');
    final json = await broadcastMetadata(itemId);
    return json == null ? null : BroadcastTimeline.fromJson(itemId, json);
  }
}
