import 'dart:convert';
import 'package:ai_reader/services/book_service.dart';
import 'package:ai_reader/services/database_service.dart';
import 'package:ai_reader/services/reading_sync_store.dart';
import 'package:ai_reader/services/reliable_upload_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'reading_sync_boundaries_test.dart' as f;

void main() {
  f.setupReadingSyncFixture();
  for (final condition in ['old_server', 'switch', 'switch_back']) {
    test(
      'preflight $condition cannot dispatch a trace to the wrong server/session',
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
        var puts = 0;
        f.handler = (r) async {
          puts++;
          r.response.statusCode = 500;
        };
        if (condition == 'old_server') {
          f.conditionalSupport = false;
        } else {
          f.capabilityHook = () async {
            await f.account(f.other);
            if (condition == 'switch_back') await f.account(f.owner);
          };
        }
        await uploader.drain();
        expect(puts, 0);
        expect(await f.db.query('pending_upload_operations'), hasLength(1));
        expect(await f.db.query('reading_sync_baselines'), isEmpty);
      }),
    );
  }
  Future<void> pull(Map<String, dynamic> row) async {
    f.handler = (r) async => r.response.write(
      jsonEncode({
        'entries': [row],
      }),
    );
    await BookService.getUserEntries(bookId: 'book');
  }

  test(
    'unknown base preserves both bodies and never reverse uploads',
    () => f.online(() async {
      await f.entry();
      await pull(f.remote());
      final conflict = (await f.db.query('reading_sync_conflicts')).single;
      expect(conflict['local_json'], contains('local edit'));
      expect(conflict['remote_json'], contains('old cloud'));
      expect(
        (await f.db.query('user_entries')).single['user_input'],
        'local edit',
      );
      expect(await f.db.query('reading_sync_baselines'), isEmpty);
      expect(await f.db.query('pending_upload_operations'), isEmpty);
      await expectLater(f.inspect(), throwsA(anything));
    }),
  );
  test(
    'matching unknown content establishes READ confirmation, never fabricated ACK',
    () => f.online(() async {
      await f.entry();
      await f.establishReadBaseline();
      expect(
        (await f.db.query(
          'reading_sync_baselines',
        )).single['confirmation_kind'],
        'read',
      );
      expect(await f.db.query('upload_entity_revisions'), isEmpty);
    }),
  );
  test(
    'persisted baseline survives reopen and accepts cloud change regardless of clock',
    () => f.online(() async {
      await f.entry();
      await f.establishReadBaseline();
      await f.db.close();
      f.db = await DatabaseService.openForTesting('${f.dir.path}/synthetic.db');
      await f.db.update('user_entries', {'updated_at': '2099-01-01T00:00:00Z'});
      await pull(
        f.withProof({
          ...f.remote(),
          'user_input': 'accepted cloud',
          'updated_at': '2020-01-01T00:00:00Z',
        }, version: 3),
      );
      expect(
        (await f.db.query('user_entries')).single['user_input'],
        'accepted cloud',
      );
      expect(await f.db.query('reading_sync_conflicts'), isEmpty);
    }),
  );
  test(
    'untracked offline edit diverging from confirmed base is quarantined',
    () => f.online(() async {
      await f.entry();
      await f.establishReadBaseline();
      await f.db.update('user_entries', {'user_input': 'offline edit'});
      await pull(
        f.withProof({...f.remote(), 'user_input': 'other device'}, version: 3),
      );
      expect(
        (await f.db.query('user_entries')).single['user_input'],
        'offline edit',
      );
      expect(
        (await f.db.query('reading_sync_conflicts')).single['remote_json'],
        contains('other device'),
      );
    }),
  );
  for (final version in [0, 1]) {
    test(
      'older or same-version different body cannot replace confirmed content v=$version',
      () => f.online(() async {
        await f.entry();
        await f.establishReadBaseline();
        await pull(
          f.withProof({
            ...f.remote(),
            'user_input': 'bad old body',
          }, version: version),
        );
        expect(
          (await f.db.query('user_entries')).single['user_input'],
          'local edit',
        );
      }),
    );
  }
  for (final defect in [
    'missing',
    'owner',
    'book',
    'client',
    'writer',
    'revision',
    'body',
  ]) {
    test(
      'mismatched $defect ACK retains queue and creates no confirmation',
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
        f.handler = (request) async {
          final sent =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          final row = f.mockAcknowledgement(sent);
          switch (defect) {
            case 'missing':
              row.remove('sync_confirmation');
            case 'owner':
              row['user_id'] = f.other;
            case 'book':
              row['book_id'] = 'other';
            case 'client':
              row['client_entry_id'] = 'other';
            case 'writer':
              (row['sync_confirmation'] as Map)['writer_id'] = f.other;
            case 'revision':
              (row['sync_confirmation'] as Map)['client_revision'] = 999;
            case 'body':
              row['user_input'] = 'not submitted';
          }
          request.response.write(jsonEncode({'entry': row}));
        };
        await uploader.drain();
        expect(await f.db.query('pending_upload_operations'), hasLength(1));
        expect(await f.db.query('reading_sync_baselines'), isEmpty);
        expect(
          (await f.db.query('user_entries')).single['user_input'],
          'local edit',
        );
      }),
    );
  }
  test(
    'conflict never disappears on subsequent equal-content pull or different login',
    () => f.online(() async {
      await f.entry();
      await pull(f.remote());
      await pull(
        f.withProof({...f.remote(), 'user_input': 'local edit'}, version: 4),
      );
      expect(await ReadingSyncStore.conflicted(f.db, f.owner, 'trace'), true);
      await f.account(f.other);
      expect(await ReadingSyncStore.conflicted(f.db, f.other, 'trace'), false);
      expect((await f.db.query('user_entries')).single['user_id'], f.owner);
    }),
  );
  test(
    'explicit deletion clears private conflict but keeps tombstone preventing restore',
    () => f.online(() async {
      await f.entry();
      await pull(f.remote());
      await f.revision('delete');
      await f.db.delete('user_entries');
      await pull(f.remote());
      expect(await f.db.query('user_entries'), isEmpty);
      expect(await f.db.query('reading_sync_conflicts'), isEmpty);
      expect(await f.db.query('upload_entity_revisions'), hasLength(1));
    }),
  );
}
