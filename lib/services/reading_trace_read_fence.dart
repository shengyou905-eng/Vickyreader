import 'dart:convert';

import 'package:sqflite/sqflite.dart';
import 'reading_sync_store.dart';
import 'auth_session_scope.dart';

/// Request-local metadata only. Persistent revisions survive upload ACKs;
/// pending identity/generation also detects an ACK of a pre-existing operation.
class ReadingTraceReadFence {
  final String owner;
  final Map<String, String> _revisions, _pending, _confirmed;
  final AuthSessionScope _session;
  final String _origin;
  final String? bookId;
  final Set<String>? _identities;

  ReadingTraceReadFence._(
    this.owner,
    this._revisions,
    this._pending,
    this._confirmed,
    this._session, {
    this.bookId,
    Set<String>? identities,
  }) : _origin = ReadingSyncStore.origin,
       _identities = identities == null ? null : Set.unmodifiable(identities);

  static const _confirmationColumns = [
    'entity_id',
    'remote_id',
    'book_id',
    'server_version',
    'server_hash',
    'local_hash',
    'confirmation_kind',
    'writer_id',
    'client_revision',
  ];
  static Future<Map<String, String>> _confirmations(
    DatabaseExecutor tx,
    String owner, [
    List<String>? ids,
  ]) async => _index(
    await tx.query(
      'reading_sync_baselines',
      columns: _confirmationColumns,
      where:
          'origin = ? AND user_id = ?${ids == null ? '' : ' AND entity_id IN (${List.filled(ids.length, '?').join(',')})'}',
      whereArgs: [ReadingSyncStore.origin, owner, ...?ids],
    ),
    _confirmationColumns,
  );

  static const _revisionColumns = [
    'entity_id',
    'last_revision',
    'state_hash',
    'book_id',
  ];
  static const _pendingColumns = [
    'entity_id',
    'operation_id',
    'generation',
    'client_revision',
    'operation',
  ];

  static Future<ReadingTraceReadFence> capture(Database db, String owner) =>
      _capture(db, owner);

  /// Exact, pre-request identity set bound to one book. Include every known
  /// local/client/remote alias. This is not a license for unknown page rows.
  static Future<ReadingTraceReadFence> captureScoped(
    Database db,
    String owner, {
    required String bookId,
    required Set<String> identities,
  }) {
    if (bookId.isEmpty ||
        identities.isEmpty ||
        identities.length > 128 ||
        identities.any((id) => id.isEmpty)) {
      throw ArgumentError('A bounded book identity scope is required');
    }
    return _capture(
      db,
      owner,
      bookId: bookId,
      identities: Set.unmodifiable(identities),
    );
  }

  static Future<ReadingTraceReadFence> _capture(
    Database db,
    String owner, {
    String? bookId,
    Set<String>? identities,
  }) async {
    final session = AuthSessionScope.capture();
    if (session.requireOwner() != owner) throw const StaleAuthSession();
    final ids = identities?.toList();
    final suffix = ids == null
        ? ''
        : ' AND entity_id IN (${List.filled(ids.length, '?').join(',')})';
    return db.transaction(
      (tx) => _captureIn(tx, owner, session, ids, suffix, bookId, identities),
    );
  }

  /// Capture aliases resolved in this same transaction, before HTTP dispatch.
  static Future<ReadingTraceReadFence> scopedIn(
    Transaction tx,
    AuthSessionScope session,
    String bookId,
    Set<String> identities,
  ) {
    if (bookId.isEmpty ||
        identities.isEmpty ||
        identities.length > 128 ||
        identities.contains('')) {
      throw ArgumentError('Invalid bounded identity set');
    }
    final ids = identities.toList();
    return _captureIn(
      tx,
      session.requireOwner(),
      session,
      ids,
      ' AND entity_id IN (${List.filled(ids.length, '?').join(',')})',
      bookId,
      identities,
    );
  }

  static Future<ReadingTraceReadFence> _captureIn(
    Transaction tx,
    String owner,
    AuthSessionScope session,
    List<String>? ids,
    String suffix,
    String? bookId,
    Set<String>? identities,
  ) async {
    final revisions = await tx.query(
      'upload_entity_revisions',
      columns: _revisionColumns,
      where: "user_id = ? AND entity_type = 'trace'$suffix",
      whereArgs: [owner, ...?ids],
    );
    final pending = await tx.query(
      'pending_upload_operations',
      columns: _pendingColumns,
      where: "user_id = ? AND entity_type = 'trace'$suffix",
      whereArgs: [owner, ...?ids],
    );
    final fence = ReadingTraceReadFence._(
      owner,
      _index(revisions, _revisionColumns),
      _index(pending, _pendingColumns),
      await _confirmations(tx, owner, ids),
      session,
      bookId: bookId,
      identities: identities,
    );
    session.check();
    if (bookId != null &&
        !await fence.acceptsBook(tx, owner, bookId, identities!)) {
      throw StateError('Invalid read fence identity scope');
    }
    return fence;
  }

  Future<bool> acceptsBook(
    DatabaseExecutor tx,
    String owner,
    Object? book,
    Set<String> identities,
  ) async {
    if (!_session.isCurrent ||
        _session.userId != owner ||
        this.owner != owner ||
        _origin != ReadingSyncStore.origin) {
      return false;
    }
    if (bookId == null) return true;
    if (book != bookId || !_identities!.containsAll(identities)) return false;
    final ids = identities.toList();
    final marks = List.filled(ids.length, '?').join(',');
    final rows = await tx.rawQuery(
      'SELECT user_id, book_id FROM user_entries '
      'WHERE id IN ($marks) OR bmob_id IN ($marks) LIMIT 129',
      [...ids, ...ids],
    );
    if (rows.length > 128 ||
        rows.any((r) => r['user_id'] != owner || r['book_id'] != bookId)) {
      return false;
    }
    for (final table in ['upload_entity_revisions', 'reading_sync_baselines']) {
      final rows = await tx.query(
        table,
        columns: ['book_id'],
        where:
            'user_id = ? AND entity_id IN ($marks)${table == 'reading_sync_baselines' ? ' AND origin = ?' : " AND entity_type = 'trace'"}',
        whereArgs: [
          owner,
          ...ids,
          if (table == 'reading_sync_baselines') _origin,
        ],
      );
      if (rows.any((r) => r['book_id'] != bookId)) return false;
    }
    final deleted = await tx.query(
      'locally_deleted_books',
      columns: ['book_id'],
      where: 'user_id = ? AND book_id = ?',
      whereArgs: [owner, bookId],
      limit: 1,
    );
    return deleted.isEmpty && _session.isCurrent;
  }

  /// Must run in the same transaction as the incoming row's write.
  Future<bool> unchanged(
    DatabaseExecutor tx,
    String owner,
    Set<String> identities,
  ) async {
    if (this.owner != owner ||
        !_session.isCurrent ||
        _session.userId != owner ||
        _origin != ReadingSyncStore.origin) {
      return false;
    }
    final ids = identities.where((id) => id.isNotEmpty).toList();
    if (ids.isEmpty) return false;
    if (_identities != null &&
        (!_identities.containsAll(ids) ||
            !await acceptsBook(tx, owner, bookId, ids.toSet()))) {
      return false;
    }
    final where =
        "user_id = ? AND entity_type = 'trace' AND entity_id IN "
        "(${List.filled(ids.length, '?').join(',')})";
    final revisions = _index(
      await tx.query(
        'upload_entity_revisions',
        columns: _revisionColumns,
        where: where,
        whereArgs: [owner, ...ids],
      ),
      _revisionColumns,
    );
    final pending = _index(
      await tx.query(
        'pending_upload_operations',
        columns: _pendingColumns,
        where: where,
        whereArgs: [owner, ...ids],
      ),
      _pendingColumns,
    );
    final confirmed = await _confirmations(tx, owner, ids);
    return _session.isCurrent &&
        ids.every(
          (id) =>
              _revisions[id] == revisions[id] &&
              _pending[id] == pending[id] &&
              _confirmed[id] == confirmed[id],
        );
  }

  static Map<String, String> _index(
    List<Map<String, Object?>> rows,
    List<String> columns,
  ) => Map.unmodifiable({
    for (final row in rows)
      row['entity_id']!.toString(): jsonEncode([
        for (final column in columns) row[column],
      ]),
  });
}
