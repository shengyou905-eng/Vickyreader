import 'dart:convert';
import 'dart:io';

import 'package:ai_reader/services/book_service.dart';
import 'package:ai_reader/services/reading_sync_store.dart';
import 'package:ai_reader/services/reading_trace_read_fence.dart';
import 'package:ai_reader/services/reading_trace_merge.dart';
import 'package:ai_reader/services/trace_server_content_hash.dart';
import 'package:ai_reader/services/reliable_upload_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'reading_sync_boundaries_test.dart' as f;

void main() {
  f.setupReadingSyncFixture();
  var root = Directory.current;
  while (!File(
    '${root.path}/backend/test-support/trace-content-hash-v1.json',
  ).existsSync()) {
    if (root.parent.path == root.path) {
      throw StateError('Missing shared vectors');
    }
    root = root.parent;
  }
  final vectors =
      jsonDecode(
            File(
              '${root.path}/backend/test-support/trace-content-hash-v1.json',
            ).readAsStringSync(),
          )
          as List;
  for (final v in vectors) {
    test('Node raw-hash vector: ${v['name']}', () {
      expect(TraceServerContentHash.hash(v['row'] as Map), v['hash']);
    });
  }
  test('raw hash is independent of local normalization', () {
    final row = f.remote();
    final other = {
      ...row,
      'metadata_json': {'local_id': 'another'},
    };
    expect(
      ReadingSyncStore.contentHash(row),
      ReadingSyncStore.contentHash(other),
    );
    expect(
      TraceServerContentHash.hash(row),
      isNot(TraceServerContentHash.hash(other)),
    );
    expect(ReadingSyncStore.validProof(other), false);
    expect(
      () => TraceServerContentHash.hash({
        'metadata_json': {'n': double.nan},
      }),
      throwsFormatException,
    );
    expect(
      TraceServerContentHash.hash({
        'metadata_json': {'n': -0.0},
      }),
      TraceServerContentHash.hash({
        'metadata_json': {'n': 0},
      }),
    );
  });

  Future<void> pull(Map<String, dynamic> row) async {
    f.handler = (r) async => r.response.write(
      jsonEncode({
        'entries': [row],
      }),
    );
    await BookService.getUserEntries(bookId: 'book');
  }

  test(
    'book-scoped GET cannot import an unrelated remote-only book',
    () => f.online(() async {
      await pull(f.withProof({...f.remote(), 'book_id': 'not-requested'}));
      expect(await f.db.query('user_entries'), isEmpty);
      expect(await f.db.query('reading_sync_baselines'), isEmpty);
    }),
  );

  for (final established in [false, true]) {
    test(
      'tampered raw body cannot merge/confirm (baseline=$established)',
      () => f.online(() async {
        await f.entry();
        if (established) await f.establishReadBaseline();
        final before = await f.db.query('user_entries');
        final bases = await f.db.query('reading_sync_baselines');
        await pull({...f.remote(), 'user_input': 'tampered without new proof'});
        expect(await f.db.query('user_entries'), before);
        expect(await f.db.query('reading_sync_baselines'), bases);
        expect(await f.db.query('pending_upload_operations'), isEmpty);
      }),
    );
  }
  for (final conflict in [
    'owner',
    'unknown_owner',
    'book',
    'remote',
    'client',
    'legacy_hint',
    'deleted_hint',
  ]) {
    test(
      'identity conflict rejected: $conflict',
      () => f.online(() async {
        await f.entry();
        var row = f.remote();
        switch (conflict) {
          case 'owner':
            row['user_id'] = f.other;
          case 'unknown_owner':
            await f.db.update('user_entries', {'user_id': null});
          case 'book':
            row['book_id'] = 'other-book';
          case 'remote':
            row['id'] = f.followId;
          case 'client':
            row['client_entry_id'] = 'other-client';
          case 'legacy_hint':
            row['client_entry_id'] = null;
            row['id'] = f.followId;
          case 'deleted_hint':
            await f.revision('delete');
            await f.db.delete('user_entries');
            row['client_entry_id'] = null;
        }
        final before = await f.db.query('user_entries');
        await pull(f.withProof(row));
        expect(await f.db.query('user_entries'), before);
        expect(await f.db.query('reading_sync_baselines'), isEmpty);
      }),
    );
  }
  test(
    'already bound legacy UUID retains local identity without trusting hint',
    () => f.online(() async {
      await f.entry();
      await pull(
        f.withProof({
          ...f.remote(),
          'client_entry_id': null,
          'user_input': 'local edit',
        }),
      );
      expect((await f.db.query('user_entries')).single['id'], 'trace');
      expect(
        (await f.db.query(
          'reading_sync_baselines',
        )).single['confirmation_kind'],
        'read',
      );
      expect(await f.db.query('pending_upload_operations'), isEmpty);
    }),
  );
  for (final localOwner in [null, f.other]) {
    test(
      'remote alias cannot duplicate unknown/foreign local identity ($localOwner)',
      () => f.online(() async {
        await f.entry();
        await f.db.update('user_entries', {
          'id': 'different-local',
          'user_id': localOwner,
        });
        final before = await f.db.query('user_entries');
        await pull(f.remote());
        expect(await f.db.query('user_entries'), before);
        expect(await f.db.query('reading_sync_baselines'), isEmpty);
      }),
    );
  }
  test(
    'JSON-string legacy hint cannot bypass a retired identity',
    () => f.online(() async {
      await f.revision('delete');
      await pull(
        f.withProof({
          ...f.remote(),
          'client_entry_id': null,
          'metadata_json': jsonEncode({'local_id': 'trace'}),
        }),
      );
      expect(await f.db.query('user_entries'), isEmpty);
      expect(await f.db.query('reading_sync_baselines'), isEmpty);
      expect(await f.db.query('upload_entity_revisions'), hasLength(1));
    }),
  );

  Future<ReadingTraceReadFence> bounded({Set<String>? ids}) =>
      ReadingTraceReadFence.captureScoped(
        f.db,
        f.owner,
        bookId: 'book',
        identities: ids ?? {'trace', f.remoteId},
      );
  Future<bool> unchanged(ReadingTraceReadFence fence, {Set<String>? ids}) =>
      f.db.transaction(
        (tx) => fence.unchanged(tx, f.owner, ids ?? {'trace', f.remoteId}),
      );

  test(
    'scoped fence survives neither ACK nor cleared pending generation',
    () => f.online(() async {
      await f.entry();
      final uploader = ReliableUploadService(
        databaseProvider: () async => f.db,
      );
      await f.db.transaction(
        (tx) => uploader.enqueueTrace(
          tx,
          userId: f.owner,
          entityId: 'trace',
          operation: 'update',
          payload: {
            'source': 'thought',
            'book_id': 'book',
            'user_input': 'local edit',
          },
        ),
      );
      final scoped = await bounded();
      final full = await ReadingTraceReadFence.capture(f.db, f.owner);
      f.handler = (r) async {
        expect(r.method, 'PUT');
        final sent = jsonDecode(await utf8.decoder.bind(r).join()) as Map;
        r.response.write(jsonEncode({'entry': f.mockAcknowledgement(sent)}));
      };
      await uploader.drain();
      expect(await f.db.query('pending_upload_operations'), isEmpty);
      expect(
        (await f.db.query(
          'reading_sync_baselines',
        )).single['confirmation_kind'],
        'ack',
      );
      expect(await unchanged(scoped), false);
      expect(await unchanged(full), false);
      expect(await unchanged(await bounded()), true);
    }),
  );

  test('scoped verified merge and read baseline roll back together', () async {
    await f.entry();
    final row = (await f.db.query('user_entries')).single;
    final scoped = await bounded();
    final remote = f.withProof({...f.remote(), 'user_input': 'local edit'});
    await expectLater(
      f.db.transaction((tx) async {
        final merged = await ReadingTraceMerge.allowedRow(
          tx,
          f.owner,
          row,
          scoped,
          remoteRow: remote,
        );
        expect(merged, isNotNull);
        expect(
          (await tx.query(
            'reading_sync_baselines',
          )).single['confirmation_kind'],
          'read',
        );
        await tx.update(
          'user_entries',
          merged!,
          where: 'id = ?',
          whereArgs: ['trace'],
        );
        throw StateError('synthetic rollback');
      }),
      throwsStateError,
    );
    expect(await f.db.query('reading_sync_baselines'), isEmpty);
    expect((await f.db.query('user_entries')).single, row);
    expect(await f.db.query('pending_upload_operations'), isEmpty);
  });
  for (final mutation in [
    'none',
    'revision',
    'pending',
    'baseline',
    'book_delete',
    'switch_back',
  ]) {
    test(
      'scoped and full fence preserve safety: $mutation',
      () => f.online(() async {
        await f.entry();
        final full = await ReadingTraceReadFence.capture(f.db, f.owner);
        final scoped = await bounded();
        switch (mutation) {
          case 'revision':
            await f.revision('update');
          case 'pending':
            await f.db.insert('pending_upload_operations', {
              'operation_id': 'op',
              'user_id': f.owner,
              'entity_type': 'trace',
              'entity_id': 'trace',
              'operation': 'upsert',
              'payload_json': '{}',
              'generation': 1,
              'client_revision': 1,
              'created_at': '2026-01-01T00:00:00Z',
              'updated_at': '2026-01-01T00:00:00Z',
              'next_retry_at': '2026-01-01T00:00:00Z',
            });
          case 'baseline':
            await f.establishReadBaseline();
          case 'book_delete':
            await f.db.insert('locally_deleted_books', {
              'user_id': f.owner,
              'book_id': 'book',
            });
          case 'switch_back':
            await f.account(f.other);
            await f.account(f.owner);
        }
        expect(await unchanged(scoped), mutation == 'none');
        if (mutation != 'book_delete') {
          expect(await unchanged(full), mutation == 'none');
        }
        final row = (await f.db.query('user_entries')).single;
        if (mutation == 'book_delete') {
          expect(
            await ReadingTraceMerge.hasLocalFence(f.db, f.owner, row),
            true,
          );
        }
      }),
    );
  }
  test(
    'scope refuses missing aliases, other books and changed mapping',
    () async {
      await f.entry();
      final scoped = await bounded(ids: {'trace'});
      expect(await unchanged(scoped), false);
      expect(
        await f.db.transaction(
          (tx) => scoped.acceptsBook(tx, f.owner, 'other-book', {'trace'}),
        ),
        false,
      );
      await f.db.update('user_entries', {'book_id': 'other-book'});
      expect(await unchanged(scoped, ids: {'trace'}), false);
    },
  );
  test(
    'bounded capture has an explicit identity limit and rejects unknown owner',
    () async {
      expect(() => bounded(ids: {}), throwsArgumentError);
      expect(
        () => bounded(ids: {for (var i = 0; i < 129; i++) 'id$i'}),
        throwsArgumentError,
      );
      await f.entry();
      await f.db.update('user_entries', {'user_id': null});
      await expectLater(bounded(), throwsStateError);
    },
  );
  test(
    'unrelated account/book revisions do not invalidate bounded scope',
    () async {
      await f.entry();
      final scoped = await bounded();
      for (var i = 0; i < 1000; i++) {
        await f.db.insert('upload_entity_revisions', {
          'user_id': f.owner,
          'entity_type': 'trace',
          'entity_id': 'unrelated$i',
          'last_revision': 1,
          'state_hash': 'synthetic',
          'book_id': 'other-book',
        });
      }
      expect(await unchanged(scoped), true);
    },
  );
}
