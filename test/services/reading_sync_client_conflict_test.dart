import 'dart:convert';

import 'package:ai_reader/services/book_service.dart';
import 'package:ai_reader/services/reliable_upload_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_sync_boundaries_test.dart' as fixture;

void main() {
  fixture.setupReadingSyncFixture();
  for (final (label, status, response) in [
    ('upgrade required', 428, {'error': 'Conditional trace sync is required'}),
    ('invalid', 400, {'error_code': 'INVALID_CLIENT_ENTRY_ID'}),
    ('ambiguous', 409, {'error_code': 'TRACE_IDENTITY_AMBIGUOUS'}),
    ('unavailable', 503, {'error_code': 'TRACE_STATE_UNAVAILABLE'}),
    (
      'legacy null',
      409,
      {'error_code': 'TRACE_SYNC_CONFLICT', 'current_entry': null},
    ),
    (
      'contradiction',
      409,
      {
        'error_code': 'TRACE_SYNC_CONFLICT',
        'remote_state': 'present',
        'current_entry': null,
      },
    ),
    (
      'legacy alias',
      409,
      {'error_code': 'TRACE_SYNC_CONFLICT', 'current_entry': fixture.remote()},
    ),
    (
      'missing',
      409,
      {
        'error_code': 'TRACE_SYNC_CONFLICT',
        'remote_state': 'missing',
        'current_entry': null,
      },
    ),
  ]) {
    test(
      'conflict response: $label preserves local edit and pending intent',
      () => fixture.online(() async {
        await fixture.entry();
        final id = label == 'legacy alias' ? fixture.remoteId : 'trace';
        await fixture.db.update('user_entries', {'id': id});
        final before = await fixture.db.query('user_entries');
        final service = ReliableUploadService(
          databaseProvider: () async => fixture.db,
        );
        await fixture.db.transaction(
          (tx) => service.enqueueTrace(
            tx,
            userId: fixture.owner,
            entityId: id,
            operation: 'update',
            payload: {'book_id': 'book', 'user_input': 'local edit'},
          ),
        );
        var attempted = 0;
        fixture.handler = (r) async {
          expect(r.method, 'PUT');
          attempted++;
          r.response.statusCode = status;
          r.response.write(jsonEncode(response));
        };
        await service.drain();
        expect(attempted, 1);
        expect(await fixture.db.query('user_entries'), before);
        expect(await fixture.db.query('reading_sync_baselines'), isEmpty);
        final op = (await fixture.db.query('pending_upload_operations')).single;
        expect(op['entity_id'], id);
        expect(op['payload_json'], contains('local edit'));
        final conflicts = await fixture.db.query('reading_sync_conflicts');
        if (label == 'missing') {
          expect(conflicts.single['reason'], 'server_missing');
        } else {
          expect(conflicts, isEmpty);
          expect(op['retry_count'], 1);
        }
      }),
    );
  }

  test(
    'legacy edit without revision must not be replaced solely by a faster server clock',
    () => fixture.online(() async {
      // An old-schema/offline edit exists before this GET. The revision-table
      // migration seeds pending operations, not every legacy user_entries row.
      final oldCloud = fixture.remote();
      await fixture.entry();
      await fixture.db.update('user_entries', {
        'user_input': 'new legacy local edit',
        'updated_at': '2025-12-31T23:59:00Z',
      });
      expect(await fixture.db.query('pending_upload_operations'), isEmpty);
      expect(await fixture.db.query('upload_entity_revisions'), isEmpty);
      fixture.handler = (request) async {
        expect(request.method, 'GET');
        request.response.write(
          jsonEncode({
            'entries': [oldCloud],
          }),
        );
      };
      await BookService.getUserEntries(bookId: 'book');
      expect(
        (await fixture.db.query('user_entries')).single['user_input'],
        'new legacy local edit',
        reason: 'Missing sync provenance is not proof that the server is newer',
      );
    }),
  );
}
