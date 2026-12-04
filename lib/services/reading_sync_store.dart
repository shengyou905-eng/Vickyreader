import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../config/constants.dart';
import 'upload_revision.dart';
import 'trace_server_content_hash.dart';

/// Private sync metadata, not a second reading history or an AI source.
class ReadingSyncStore {
  static String get origin => AppConstants.apiBaseUrl;
  static const fields = [
    'source',
    'book_id',
    'book_title',
    'chapter_index',
    'chapter_title',
    'original_text',
    'user_input',
    'ai_explanation',
    'auto_summary',
  ];

  static dynamic _json(Object? value, dynamic fallback) {
    if (value == null || value == '') return fallback;
    if (value is! String) return value;
    try {
      return jsonDecode(value);
    } catch (_) {
      return value;
    }
  }

  static String contentHash(Map row) {
    final raw = _json(row['metadata_json'], <String, dynamic>{});
    final metadata = raw is Map
        ? Map<String, dynamic>.from(raw)
        : {'invalid': raw};
    metadata.remove(
      'local_id',
    ); // Identity is verified separately, not inferred from metadata.
    if ('${row['chapter_title'] ?? ''}'.isNotEmpty) {
      metadata['chapter_title'] = row['chapter_title'];
    }
    final tags = _json(row['auto_tags'], <String>[]);
    return uploadStateHash('upsert', {
      for (final field in fields) field: row[field]?.toString() ?? '',
      'metadata_json': metadata,
      'auto_tags': tags is List
          ? tags
          : tags
                .toString()
                .split(',')
                .map((v) => v.trim())
                .where((v) => v.isNotEmpty)
                .toList(),
      'is_important': row['is_important'] == true || row['is_important'] == 1,
    });
  }

  static bool validProof(Map row) {
    final p = row['sync_confirmation'];
    final shaped =
        p is Map &&
        p['protocol'] == 1 &&
        RegExp(r'^(0|[1-9][0-9]*)$').hasMatch('${p['server_version']}') &&
        RegExp(r'^[a-f0-9]{64}$').hasMatch('${p['content_hash']}') &&
        row['id'] is String &&
        (row['id'] as String).isNotEmpty &&
        row['user_id'] is String &&
        (row['user_id'] as String).isNotEmpty &&
        (row['client_entry_id'] == null ||
            (row['client_entry_id'] is String &&
                (row['client_entry_id'] as String).isNotEmpty));
    if (!shaped) return false;
    try {
      return p['content_hash'] == TraceServerContentHash.hash(row);
    } on FormatException {
      return false;
    }
  }

  static Future<Map<String, Object?>?> baseline(
    DatabaseExecutor db,
    String owner,
    String id,
  ) async {
    final rows = await db.query(
      'reading_sync_baselines',
      where: 'origin = ? AND user_id = ? AND entity_id = ?',
      whereArgs: [origin, owner, id],
    );
    return rows.isEmpty ? null : rows.single;
  }

  static Future<bool> conflicted(
    DatabaseExecutor db,
    String owner,
    String id,
  ) async => (await db.query(
    'reading_sync_conflicts',
    columns: ['entity_id'],
    where: 'origin = ? AND user_id = ? AND entity_id = ?',
    whereArgs: [origin, owner, id],
    limit: 1,
  )).isNotEmpty;

  static Future<void> quarantine(
    DatabaseExecutor db,
    String owner,
    Map<String, Object?> local,
    Map remote,
    String reason,
  ) async {
    await db.insert('reading_sync_conflicts', {
      'origin': origin,
      'user_id': owner,
      'entity_id': local['id'],
      'remote_id': remote['id'],
      'book_id': local['book_id'],
      'reason': reason,
      'local_hash': contentHash(local),
      'remote_hash': contentHash(remote),
      'local_json': jsonEncode(local),
      'remote_json': jsonEncode(remote),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  static Future<void> confirm(
    DatabaseExecutor db,
    String owner,
    String id,
    Map local,
    Map remote,
    String kind,
  ) async {
    if (owner.isEmpty ||
        !validProof(remote) ||
        remote['user_id'] != owner ||
        local['user_id'] != owner ||
        (local['book_id'] ?? '') != (remote['book_id'] ?? '') ||
        (remote['client_entry_id'] != null &&
            remote['client_entry_id'] != id)) {
      throw StateError('Invalid sync confirmation');
    }
    final p = remote['sync_confirmation'] as Map;
    final writer = await db.query('upload_writer');
    final revision = p['client_revision'];
    if (writer.isNotEmpty &&
        p['writer_id'] == writer.single['writer_id'] &&
        revision is int &&
        revision > 0 &&
        revision <= 9007199254740991) {
      // Advance the writer's revision floor, not an ACK. Keep its state hash.
      final localRevision = await db.query(
        'upload_entity_revisions',
        where: "user_id = ? AND entity_type = 'trace' AND entity_id = ?",
        whereArgs: [owner, id],
      );
      if (localRevision.isNotEmpty &&
          (localRevision.single['last_revision'] as int) < revision) {
        await db.update(
          'upload_entity_revisions',
          {'last_revision': revision},
          where: "user_id = ? AND entity_type = 'trace' AND entity_id = ?",
          whereArgs: [owner, id],
        );
      }
    }
    await db.insert('reading_sync_baselines', {
      'origin': origin,
      'user_id': owner,
      'entity_id': id,
      'remote_id': remote['id'],
      'book_id': local['book_id'] ?? '',
      'server_version': p['server_version'],
      'server_hash': p['content_hash'],
      'local_hash': contentHash(local),
      'confirmation_kind': kind,
      'writer_id': p['writer_id'],
      'client_revision': p['client_revision'],
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Map<String, dynamic> condition(Map<String, Object?>? base) =>
      base == null
      ? {'protocol': 1, 'mode': 'absent'}
      : {
          'protocol': 1,
          'mode': 'match',
          'remote_id': base['remote_id'],
          'server_version': base['server_version'],
          'content_hash': base['server_hash'],
        };
}
