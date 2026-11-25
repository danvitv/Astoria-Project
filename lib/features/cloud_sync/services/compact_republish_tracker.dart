import 'package:shared_preferences/shared_preferences.dart';

/// Which sessions this device has already uploaded in the form its storage
/// has now.
///
/// Compacting a session's Ledger history does not change its sync hash, so
/// a plain hash comparison would never upload the smaller journal and the
/// cloud copy would keep the old volume until the chat changed. An entry is
/// therefore published once more when its local storage is compact and the
/// session is not in this set. Only finished publications are recorded, so
/// an interrupted sync simply tries again.
class CompactRepublishTracker {
  CompactRepublishTracker(this._prefs);

  static const preferenceKey = 'gz_sync_compact_reconciliation_published';

  final SharedPreferences _prefs;

  bool isPublished(String sessionId) =>
      _prefs.getStringList(preferenceKey)?.contains(sessionId) ?? false;

  Future<void> markPublished(String sessionId) async {
    final ids = _prefs.getStringList(preferenceKey)?.toSet() ?? <String>{};
    if (!ids.add(sessionId)) return;
    await _prefs.setStringList(preferenceKey, ids.toList()..sort());
  }

  Future<void> markUnpublished(String sessionId) async {
    final ids = _prefs.getStringList(preferenceKey)?.toSet();
    if (ids == null || !ids.remove(sessionId)) return;
    await _prefs.setStringList(preferenceKey, ids.toList()..sort());
  }

  /// Sessions that no longer exist locally must not accumulate in the set.
  Future<void> retain(Iterable<String> sessionIds) async {
    final ids = _prefs.getStringList(preferenceKey)?.toSet();
    if (ids == null) return;
    final kept = ids.intersection(sessionIds.toSet());
    if (kept.length == ids.length) return;
    await _prefs.setStringList(preferenceKey, kept.toList()..sort());
  }
}
