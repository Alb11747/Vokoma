abstract interface class SyncApi {
  /// Build the body at send time so the clock offset includes offline edits.
  Future<Map<String, dynamic>> sync(Map<String, Object?> Function() body, {required Duration timeout});
}
