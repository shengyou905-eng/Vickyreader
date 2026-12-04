import 'dart:convert';
import 'package:sqflite/sqflite.dart';

import 'upload_revision.dart';
import 'reading_trace_read_fence.dart';
import 'reading_sync_store.dart';

/// Call inside the same transaction as the remote-to-local write.
class ReadingTraceMerge {
  static Future<Map<String, Object?>?> allowedRow(
    DatabaseExecutor tx,
    String owner,
    Map<String, Object?> incoming,
    ReadingTraceReadFence requestFence, {
    Map<String, dynamic>? remoteRow,
  }) async {
    if (incoming['user_id'] != owner || owner.isEmpty) return null;
    final id = incoming['id']?.toString() ?? '';
    final remote = incoming['bmob_id']?.toString() ?? '';
    if (id.isEmpty || remote.isEmpty) return null;
    if (remoteRow == null ||
        !ReadingSyncStore.validProof(remoteRow) ||
        remoteRow['user_id'] != owner ||
        remoteRow['id'] != remote ||
        remoteRow['book_id'] != incoming['book_id'] ||
        (remoteRow['client_entry_id'] ?? remote) != id) {
      return null;
    }
    final existing = await tx.query(
      'user_entries',
      where: 'id = ? OR bmob_id = ?',
      whereArgs: [id, remote],
    );
    if (existing.length > 1 || existing.any((row) => row['user_id'] != owner)) {
      return null;
    }
    final previous = existing.isEmpty ? null : existing.single;
    final previousRemote = previous?['bmob_id']?.toString() ?? '';
    if (previousRemote.isNotEmpty && previousRemote != remote) return null;
    if (previous != null && previous['book_id'] != incoming['book_id']) {
      return null;
    }
    final localId = previous?['id']?.toString() ?? id;
    // A remote UUID may retain an already bound legacy row. Metadata is never
    // sufficient to establish that binding or override a trusted client ID.
    if (remoteRow['client_entry_id'] != null && localId != id) return null;
    var metadata = remoteRow['metadata_json'];
    if (metadata is String) {
      try {
        metadata = jsonDecode(metadata);
      } on FormatException {
        metadata = null;
      }
    }
    final hint = metadata is Map ? metadata['local_id'] : null;
    if (remoteRow['client_entry_id'] == null &&
        hint is String &&
        hint.isNotEmpty &&
        hint != localId) {
      final aliases = await tx.query(
        'user_entries',
        columns: ['id'],
        where: 'id = ?',
        whereArgs: [hint],
        limit: 1,
      );
      if (aliases.isNotEmpty) return null;
      // An untrusted hint must not resurrect a retired local identity under a
      // fresh UUID. It may veto an import, but can never establish ownership.
      for (final table in [
        'upload_entity_revisions',
        'pending_upload_operations',
      ]) {
        final aliases = await tx.query(
          table,
          columns: ['entity_id'],
          where: "user_id = ? AND entity_type = 'trace' AND entity_id = ?",
          whereArgs: [owner, hint],
          limit: 1,
        );
        if (aliases.isNotEmpty) return null;
      }
      if (await ReadingSyncStore.baseline(tx, owner, hint) != null) return null;
    }
    if (!await requestFence.acceptsBook(tx, owner, incoming['book_id'], {
      id,
      localId,
      remote,
    })) {
      return null;
    }
    if (!await requestFence.unchanged(tx, owner, {id, localId, remote})) {
      return null;
    }
    if (await hasLocalFence(tx, owner, {
      ...incoming,
      'id': localId,
    }, extraId: id)) {
      return null;
    }
    final base = await ReadingSyncStore.baseline(tx, owner, localId);
    final same =
        previous != null &&
        ReadingSyncStore.contentHash(previous) ==
            ReadingSyncStore.contentHash(incoming);
    if (await ReadingSyncStore.conflicted(tx, owner, localId)) return null;
    if (previous != null &&
        !same &&
        (base == null ||
            base['local_hash'] != ReadingSyncStore.contentHash(previous))) {
      await ReadingSyncStore.quarantine(
        tx,
        owner,
        previous,
        remoteRow,
        'unknown_or_diverged_base',
      );
      return null;
    }
    final p = remoteRow['sync_confirmation'] as Map;
    if (base != null) {
      if (base['remote_id'] != remote ||
          base['book_id'] != incoming['book_id']) {
        return null;
      }
      final order = BigInt.parse(
        '${p['server_version']}',
      ).compareTo(BigInt.parse('${base['server_version']}'));
      if (order < 0 ||
          (order == 0 && p['content_hash'] != base['server_hash'])) {
        return null;
      }
    }
    final merged = {
      ...incoming,
      'id': localId,
      if (previous != null) 'embedding': previous['embedding'] ?? '',
    };
    await ReadingSyncStore.confirm(
      tx,
      owner,
      localId,
      merged,
      remoteRow,
      'read',
    );
    return merged;
  }

  /// Automatic pulls/snapshots must never supersede explicit local operations.
  static Future<bool> hasLocalFence(
    DatabaseExecutor tx,
    String owner,
    Map<String, Object?> row, {
    String? extraId,
  }) async {
    final id = extraId ?? row['id']?.toString() ?? '';
    final localId = row['id']?.toString() ?? '';
    final remote = row['bmob_id']?.toString() ?? '';
    final identities = {id, localId, remote}.toList();
    final placeholders = List.filled(identities.length, '?').join(',');
    final pending = await tx.query(
      'pending_upload_operations',
      columns: ['operation_id'],
      where:
          "user_id = ? AND entity_type = 'trace' AND entity_id IN ($placeholders)",
      whereArgs: [owner, ...identities],
      limit: 1,
    );
    if (pending.isNotEmpty) return true;
    final tombstones = await tx.query(
      'upload_entity_revisions',
      columns: ['entity_id'],
      where:
          "user_id = ? AND entity_type = 'trace' AND entity_id IN ($placeholders) AND state_hash = ?",
      whereArgs: [owner, ...identities, uploadStateHash('delete', const {})],
      limit: 1,
    );
    if (tombstones.isNotEmpty) return true;
    final books = await tx.query(
      'locally_deleted_books',
      columns: ['book_id'],
      where: 'user_id = ? AND book_id = ?',
      whereArgs: [owner, row['book_id']],
      limit: 1,
    );
    return books.isNotEmpty;
  }
}
