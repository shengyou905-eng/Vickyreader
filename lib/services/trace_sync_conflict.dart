/// Private body exists only until quarantined in the owning account's SQLite.
/// Never interpolate this object or its payload in logs.
class TraceSyncConflict implements Exception {
  final Map<String, dynamic>? current;
  const TraceSyncConflict(this.current);
  @override
  String toString() => 'TraceSyncConflict';
}
