import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'auth_session_scope.dart';
import 'book_recap_client_contract.dart';
import 'book_recap_local_guard.dart';

class RecapBookChoice {
  final String id, title;
  const RecapBookChoice({required this.id, required this.title});
}

/// Request-local, opaque cursor. It is not a server identity or sync ACK.
class RecapCatalogCursor {
  final Database _db;
  final String _owner, _origin, _stamp, _query, _key, _time;
  final int _epoch;
  RecapCatalogCursor._(
    this._db,
    AuthSessionScope session,
    this._stamp,
    this._query,
    this._key,
    this._time,
  ) : _owner = session.requireOwner(),
      _origin = session.origin,
      _epoch = session.epoch;
}

class RecapCatalogPage<T> {
  final List<T> items;
  final RecapCatalogCursor fence;
  final RecapCatalogCursor? nextCursor;
  final int excluded;
  bool get hasMore => nextCursor != null;
  RecapCatalogPage(
    Iterable<T> items,
    this.fence,
    this.nextCursor, {
    this.excluded = 0,
  }) : items = List.unmodifiable(items);
}

class RecapMaterialFilter {
  final String kind;
  final DateTime? from, until;
  const RecapMaterialFilter({this.kind = 'all', this.from, this.until});
  String get key => jsonEncode([
    kind,
    from?.toUtc().toIso8601String(),
    until?.toUtc().toIso8601String(),
  ]);
}

class RecapMaterialFollowUp {
  final String? remoteId;
  final String question;
  const RecapMaterialFollowUp({this.remoteId, required this.question});
}

class RecapMaterialChoice {
  final String localId;
  final String? remoteId;
  final String kind;

  /// Complete original text, not a truncated or deduplicated display snippet.
  final String preview;
  final String userText;
  final List<RecapMaterialFollowUp> followUps;

  /// A fixed, display-safe label. Non-null choices must not be selectable.
  final String? unavailableReason;

  RecapMaterialChoice({
    required this.localId,
    this.remoteId,
    required this.kind,
    required this.preview,
    required this.userText,
    required List<RecapMaterialFollowUp> followUps,
    this.unavailableReason,
  }) : followUps = List.unmodifiable(followUps);
}

class RecapMaterialCatalogException extends RecapClientException {
  const RecapMaterialCatalogException(super.code);

  @override
  String get message => switch (code) {
    'LOCAL_RESTORE_UNAVAILABLE' =>
      '\u672c\u673a\u7f3a\u5c11\u53ef\u6838\u9a8c\u7684\u539f\u59cb\u8bb0\u5f55\uff0c\u6682\u4e0d\u80fd\u6062\u590d\u8fd9\u4efd\u9009\u62e9\uff1b\u4e0d\u4f1a\u81ea\u52a8\u4e0b\u8f7d\u3002',
    'LOCAL_CATALOG_UNAVAILABLE' =>
      '\u6682\u65f6\u65e0\u6cd5\u6838\u9a8c\u672c\u5730\u6750\u6599\uff0c\u8bf7\u7a0d\u540e\u91cd\u8bd5\u3002',
    'LOCAL_CATALOG_CHANGED' => '阅读材料已变化，请刷新目录并重新选择。',
    'LOCAL_CATALOG_PAGE_LIMIT' => '本页材料过大，暂时无法加载；这不是模型生成额度不足。',
    'LOCAL_CATALOG_PAGINATION_REQUIRED' => '材料尚未加载完整，请使用分页目录。',
    _ => super.message,
  };
}

/// Read-only, request-local projections. No book service, network, or body cache.
/// A catalog result is not authorization: consumers must still use the guard
/// when confirming/generating. Catalog pages are independent of model budgets.
class BookRecapMaterialCatalog {
  static const pageSize = 30;
  static const maxFollowUpRows = 640;
  static const maxTotalFollowUpRows = 2560;
  static const maxPayloadBytes = 512 * 1024;
  static const _sources = [
    'highlight',
    'thought',
    'manual',
    'ai_explanation',
    'ai_question',
  ];
  static const _columns = [
    'id',
    'bmob_id',
    'source',
    'original_text',
    'user_input',
    'metadata_json',
  ];

  final Future<Database> Function() database;
  final BookRecapLocalGuard _guard;

  BookRecapMaterialCatalog(this.database)
    : _guard = BookRecapLocalGuard(database);

  static const _sourceSql =
      "source IN ('highlight','thought','manual','ai_explanation','ai_question')";

  // Connection-local writes + other connections' commits. No device clock is
  // used. Any write conservatively expires the traversal, including rollbacks.
  static Future<String> _stamp(Database db) async => jsonEncode([
    await db.rawQuery('SELECT total_changes() AS n'),
    await db.rawQuery('PRAGMA data_version'),
  ]);

  static void _match(
    RecapCatalogCursor cursor,
    Database db,
    AuthSessionScope session,
    String stamp, [
    String? query,
  ]) {
    if (!identical(cursor._db, db) ||
        cursor._owner != session.userId ||
        cursor._epoch != session.epoch ||
        cursor._origin != session.origin ||
        cursor._stamp != stamp ||
        (query != null && cursor._query != query)) {
      throw const RecapMaterialCatalogException('LOCAL_CATALOG_CHANGED');
    }
  }

  Future<void> checkCurrent(
    AuthSessionScope session,
    RecapCatalogCursor fence,
  ) => _read(
    session,
    (db, _) async => _match(fence, db, session, await _stamp(db)),
  );

  Future<RecapCatalogPage<RecapBookChoice>> booksPage(
    AuthSessionScope session, {
    RecapCatalogCursor? cursor,
  }) => _read(session, (db, owner) async {
    final stamp = await _stamp(db);
    if (cursor != null) _match(cursor, db, session, stamp, 'books');
    final rows = await db.query(
      'user_entries',
      columns: ['book_id'],
      where:
          '''user_id = ? AND book_id IS NOT NULL AND book_id <> ''
        AND book_id = trim(book_id) AND length(book_id) <= 200 AND $_sourceSql
        AND NOT EXISTS (SELECT 1 FROM locally_deleted_books d
          WHERE d.user_id = ? AND d.book_id = user_entries.book_id)
        ${cursor == null ? '' : 'AND book_id > ?'}''',
      whereArgs: [owner, owner, if (cursor != null) cursor._key],
      groupBy: 'book_id',
      orderBy: 'book_id ASC',
      limit: pageSize + 1,
    );
    final choices = <RecapBookChoice>[];
    final budget = _CatalogBudget();
    for (final row in rows.take(pageSize)) {
      final id = _text(row['book_id']);
      final choice = await _bookChoice(db, session, owner, id);
      if (choice != null) {
        budget.add(choice.title);
        choices.add(choice);
      }
    }
    final fence = RecapCatalogCursor._(
      db,
      session,
      stamp,
      'books',
      rows.isEmpty ? '' : _text(rows.take(pageSize).last['book_id']),
      '',
    );
    _match(fence, db, session, await _stamp(db));
    return RecapCatalogPage(
      choices,
      fence,
      rows.length > pageSize ? fence : null,
      excluded: rows.take(pageSize).length - choices.length,
    );
  });

  static Future<RecapBookChoice?> _bookChoice(
    Database db,
    AuthSessionScope session,
    String owner,
    String id,
  ) async {
    String? after;
    // Inspect only bounded metadata batches, never all reading bodies. Private
    // provenance cannot supply a displayed book title, including history titles.
    while (true) {
      session.check();
      final candidates = await db.query(
        'user_entries',
        columns: ['id', 'book_title', 'source', 'metadata_json'],
        where: '''user_id = ? AND book_id = ? AND $_sourceSql
          AND NOT EXISTS (SELECT 1 FROM locally_deleted_books d
            WHERE d.user_id = ? AND d.book_id = user_entries.book_id)
          ${after == null ? '' : 'AND id > ?'}''',
        whereArgs: [owner, id, owner, ?after],
        orderBy: 'id ASC',
        limit: pageSize,
      );
      final eligible = candidates.where(_publicEntry).firstOrNull;
      if (eligible != null) {
        final title = _text(eligible['book_title']);
        return RecapBookChoice(
          id: id,
          title: title.trim().isEmpty ? id : title,
        );
      }
      if (candidates.length < pageSize) return null;
      after = _text(candidates.last['id']);
    }
  }

  /// Exact IDs from one bounded history page; no full catalog scan or title match.
  Future<Map<String, String>> bookNames(
    AuthSessionScope session,
    Iterable<String> bookIds,
  ) {
    final ids = bookIds.toSet().toList();
    if (ids.length > 50) {
      throw const RecapMaterialCatalogException('LOCAL_CATALOG_PAGE_LIMIT');
    }
    for (final id in ids) {
      _book(id);
    }
    return _read(session, (db, owner) async {
      final stamp = await _stamp(db);
      final result = <String, String>{};
      final budget = _CatalogBudget();
      for (final id in ids) {
        final choice = await _bookChoice(db, session, owner, id);
        if (choice != null) {
          budget.add(choice.title);
          result[id] = choice.title;
        }
      }
      _match(
        RecapCatalogCursor._(db, session, stamp, 'names', '', ''),
        db,
        session,
        await _stamp(db),
      );
      return Map.unmodifiable(result);
    });
  }

  Future<RecapCatalogPage<RecapMaterialChoice>> materialsPage(
    AuthSessionScope session,
    String bookId, {
    RecapCatalogCursor? cursor,
    RecapMaterialFilter filter = const RecapMaterialFilter(),
  }) => _read(session, (db, owner) async {
    _book(bookId);
    final query = jsonEncode([bookId, filter.key]);
    final stamp = await _stamp(db);
    if (cursor != null) _match(cursor, db, session, stamp, query);
    final entries = await _materialIds(db, owner, bookId, filter, cursor);
    final items = await _project(
      db,
      owner,
      session,
      bookId,
      entries.take(pageSize).toList(),
    );
    final last = entries.take(pageSize).lastOrNull;
    final fence = RecapCatalogCursor._(
      db,
      session,
      stamp,
      query,
      _text(last?['id']),
      _text(last?['sort_time']),
    );
    _match(fence, db, session, await _stamp(db));
    return RecapCatalogPage(
      items,
      fence,
      entries.length > pageSize ? fence : null,
      excluded: entries.take(pageSize).length - items.length,
    );
  });

  static Future<List<Map<String, Object?>>> _materialIds(
    Database db,
    String owner,
    String book,
    RecapMaterialFilter filter,
    RecapCatalogCursor? cursor,
  ) {
    if ((filter.kind != 'all' && !_sources.contains(filter.kind)) ||
        (filter.from != null &&
            filter.until != null &&
            !filter.from!.isBefore(filter.until!))) {
      recapReject('INVALID_SELECTION');
    }
    // Normalize stored offsets for chronological ordering. Equal/missing times
    // are disambiguated by the immutable local ID, never device updated_at.
    const time = "COALESCE(strftime('%Y-%m-%dT%H:%M:%fZ', created_at), '')";
    return db.query(
      'user_entries',
      columns: ['id', '$time AS sort_time'],
      where:
          '''user_id = ? AND book_id = ? AND $_sourceSql
        ${filter.kind == 'all'
              ? ''
              : filter.kind == 'thought'
              ? "AND source IN ('thought','manual')"
              : 'AND source = ?'}
        ${filter.from == null ? '' : 'AND julianday(created_at) >= julianday(?)'}
        ${filter.until == null ? '' : 'AND julianday(created_at) < julianday(?)'}
        ${cursor == null ? '' : 'AND ($time < ? OR ($time = ? AND id > ?))'}''',
      whereArgs: [
        owner,
        book,
        if (filter.kind != 'all' && filter.kind != 'thought') filter.kind,
        if (filter.from != null) filter.from!.toUtc().toIso8601String(),
        if (filter.until != null) filter.until!.toUtc().toIso8601String(),
        if (cursor != null) ...[cursor._time, cursor._time, cursor._key],
      ],
      orderBy: '$time DESC, id ASC',
      limit: pageSize + 1,
    );
  }

  /// Compatibility for small callers; never disguises a first page as all data.
  Future<List<RecapBookChoice>> books(AuthSessionScope session) async {
    final page = await booksPage(session);
    if (page.hasMore) {
      throw const RecapMaterialCatalogException(
        'LOCAL_CATALOG_PAGINATION_REQUIRED',
      );
    }
    return page.items;
  }

  Future<List<RecapMaterialChoice>> materials(
    AuthSessionScope session,
    String bookId,
  ) => _read(session, (db, owner) async {
    _book(bookId);
    final entries = await _materialIds(
      db,
      owner,
      bookId,
      const RecapMaterialFilter(),
      null,
    );
    if (entries.length > pageSize) {
      throw const RecapMaterialCatalogException(
        'LOCAL_CATALOG_PAGINATION_REQUIRED',
      );
    }
    return _project(db, owner, session, bookId, entries);
  });

  Future<List<RecapMaterialChoice>> _project(
    Database db,
    String owner,
    AuthSessionScope session,
    String bookId,
    List<Map<String, Object?>> entries,
  ) async {
    final result = <RecapMaterialChoice>[];
    final budget = _CatalogBudget();
    var totalFollows = 0;
    for (final entry in entries) {
      session.check();
      final localId = _text(entry['id']);
      String? reason;
      RecapLocalProof? before;
      try {
        before = await _guard.inspect(session, bookId, [
          RecapLocalSelection(localId),
        ]);
      } catch (error) {
        reason = _unavailable(session, error);
      }
      // Parent proofs protect the trace. Follow-up previews have their own
      // comparison below; none intentionally excludes them from generation.
      final rows = await db.query(
        'user_entries',
        columns: _columns,
        where: 'user_id = ? AND book_id = ? AND id = ?',
        whereArgs: [owner, bookId, localId],
        limit: 2,
      );
      session.check();
      if (rows.length != 1) continue;
      final row = rows.single;
      budget.add(row);
      if (!_publicEntry(row)) continue;
      final remote = _optionalId(row['bmob_id']);
      final follows = await _followPreview(db, owner, localId, remote);
      _catalogCount(follows.length, maxFollowUpRows);
      totalFollows += follows.length;
      _catalogCount(totalFollows, maxTotalFollowUpRows);
      budget.add(follows);
      try {
        final after = await _guard.inspect(session, bookId, [
          RecapLocalSelection(localId),
        ]);
        if (before != null && before.fingerprint != after.fingerprint) {
          reason = const RecapClientException('LOCAL_CHANGED').message;
        }
      } catch (error) {
        reason = _unavailable(session, error);
      }
      final latestPreview = await _followPreview(db, owner, localId, remote);
      session.check();
      _catalogCount(latestPreview.length, maxFollowUpRows);
      _CatalogBudget().add(latestPreview);
      final previewChanged = jsonEncode(follows) != jsonEncode(latestPreview);
      if (previewChanged) {
        reason = const RecapClientException('LOCAL_CHANGED').message;
      }
      final seen = <String>{};
      result.add(
        RecapMaterialChoice(
          localId: localId,
          remoteId: remote,
          kind: _text(row['source']),
          preview: _text(row['original_text']),
          userText: _text(row['user_input']),
          followUps: [
            for (final follow
                in previewChanged ? <Map<String, Object?>>[] : follows)
              if (_optionalId(follow['remote_id']) == null ||
                  seen.add(_text(follow['remote_id'])))
                RecapMaterialFollowUp(
                  remoteId: _optionalId(follow['remote_id']),
                  question: _text(follow['question']),
                ),
          ],
          unavailableReason: reason,
        ),
      );
    }
    return List.unmodifiable(result);
  }

  static Future<List<Map<String, Object?>>> _followPreview(
    Database db,
    String owner,
    String localId,
    String? remote,
  ) => db.query(
    'user_entry_follow_ups',
    columns: ['id', 'entry_id', 'remote_id', 'remote_synced', 'question'],
    where: remote == null
        ? 'user_id = ? AND entry_id = ?'
        : 'user_id = ? AND entry_id IN (?, ?)',
    whereArgs: [owner, localId, ?remote],
    orderBy: 'created_at ASC, id ASC',
    limit: maxFollowUpRows + 1,
  );

  /// Maps only exact owner/book/bmob_id identities, never title or source text.
  /// Explicit empty follow_up_ids restores `none`, never `all`.
  Future<List<RecapLocalSelection>> restoreSelection(
    AuthSessionScope session,
    String bookId,
    List<Map<String, dynamic>> sources,
  ) async {
    // Snapshot caller-owned input before the first await.
    _owner(session);
    _book(bookId);
    _count(sources.length, 80);
    if (sources.isEmpty) recapReject('INVALID_SELECTION');
    final seen = <String>{};
    var totalFollows = 0;
    final parsed = <(String, List<String>)>[];
    for (final source in sources) {
      recapKeys(source, ['entry_id', 'follow_up_ids']);
      final remote = recapId(source['entry_id']);
      if (!seen.add(remote)) recapReject('INVALID_SELECTION');
      final raw = source['follow_up_ids'];
      if (raw is! List) recapReject('INVALID_SELECTION');
      _count(raw.length, 320);
      final follows = raw.map(recapId).toList();
      if (follows.toSet().length != follows.length) {
        recapReject('INVALID_SELECTION');
      }
      totalFollows += follows.length;
      _count(totalFollows, 320);
      parsed.add((remote, follows));
    }
    return _read(session, (db, owner) async {
      final selection = <RecapLocalSelection>[];
      for (final (remote, follows) in parsed) {
        final rows = await db.query(
          'user_entries',
          columns: ['id', 'source', 'metadata_json'],
          where: 'user_id = ? AND book_id = ? AND bmob_id = ?',
          whereArgs: [owner, bookId, remote],
          limit: 2,
        );
        session.check();
        if (rows.length != 1 || !_publicEntry(rows.single)) {
          throw const RecapMaterialCatalogException(
            'LOCAL_RESTORE_UNAVAILABLE',
          );
        }
        selection.add(
          RecapLocalSelection(
            _text(rows.single['id']),
            followScope: follows.isEmpty
                ? RecapFollowScope.none
                : RecapFollowScope.selected,
            followUpIds: follows,
          ),
        );
      }
      try {
        final proof = await _guard.inspect(session, bookId, selection);
        proof.checkResolved([
          for (final (remote, follows) in parsed)
            {'entry_id': remote, 'follow_up_ids': follows},
        ]);
      } on RecapClientException catch (error) {
        if (error.code == 'LOCAL_IDENTITY_MISSING') {
          throw const RecapMaterialCatalogException(
            'LOCAL_RESTORE_UNAVAILABLE',
          );
        }
        rethrow;
      }
      return List.unmodifiable(selection);
    });
  }

  Future<T> _read<T>(
    AuthSessionScope session,
    Future<T> Function(Database, String) action,
  ) async {
    try {
      final owner = _owner(session);
      final db = await database();
      session.check();
      final result = await action(db, owner);
      session.check();
      return result;
    } catch (error) {
      session.check();
      if (error is RecapClientException) rethrow;
      if (session.userId == null) recapReject('RECAP_AUTH_REQUIRED');
      throw const RecapMaterialCatalogException('LOCAL_CATALOG_UNAVAILABLE');
    }
  }

  static String _unavailable(AuthSessionScope session, Object error) {
    session.check();
    if (error is RecapClientException) {
      if (error.code == 'RECAP_SCOPE_TOO_LARGE') {
        throw const RecapMaterialCatalogException('LOCAL_CATALOG_PAGE_LIMIT');
      }
      return error.message;
    }
    return const RecapMaterialCatalogException(
      'LOCAL_CATALOG_UNAVAILABLE',
    ).message;
  }

  static void _count(int count, int limit) {
    if (count > limit) recapReject('RECAP_SCOPE_TOO_LARGE');
  }

  static void _catalogCount(int count, int limit) {
    if (count > limit) {
      throw const RecapMaterialCatalogException('LOCAL_CATALOG_PAGE_LIMIT');
    }
  }

  static String _text(Object? value) => value is String ? value : '';
  static String _owner(AuthSessionScope session) {
    session.check();
    if (session.userId == null) recapReject('RECAP_AUTH_REQUIRED');
    return session.requireOwner();
  }

  static String? _optionalId(Object? value) =>
      value is String && value.isNotEmpty ? value : null;
  static bool _validBook(String id) =>
      id.isNotEmpty && id.trim() == id && id.length <= 200;
  static void _book(String id) {
    if (!_validBook(id)) recapReject('INVALID_SELECTION');
  }

  static bool _publicEntry(Map<String, Object?> row) {
    if (!_sources.contains(row['source'])) return false;
    final raw = row['metadata_json'];
    if (raw == null || raw == '') return true;
    try {
      final metadata = raw is String ? jsonDecode(raw) : raw;
      return metadata is Map && !_privateMetadata(metadata);
    } catch (_) {
      return false;
    }
  }

  // Mirrors the guard's privacy exclusion before any text reaches the UI.
  static bool _privateMetadata(Object? value) {
    if (value is Map) {
      for (final entry in value.entries) {
        if (const [
          'free_note_id',
          'freeNoteId',
          'free_note',
          'free_notes',
          'authorized_free_note',
        ].contains(entry.key)) {
          return true;
        }
        if (entry.key == 'origin' &&
            !const ['reader', 'xiaou_asks', null, ''].contains(entry.value)) {
          return true;
        }
        if (_privateMetadata(entry.value)) return true;
      }
    }
    return value is List && value.any(_privateMetadata);
  }
}

class _CatalogBudget {
  int _bytes = 0;
  void add(Object value) {
    _bytes += utf8.encode(jsonEncode(value)).length;
    BookRecapMaterialCatalog._catalogCount(
      _bytes,
      BookRecapMaterialCatalog.maxPayloadBytes,
    );
  }
}
