import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_reader/services/auth_session_scope.dart';
import 'package:ai_reader/services/bmob_api.dart';
import 'package:ai_reader/services/book_recap_client_contract.dart';
import 'package:ai_reader/services/book_recap_local_guard.dart';
import 'package:ai_reader/services/book_service.dart';
import 'package:ai_reader/services/database_service.dart';
import 'package:ai_reader/services/upload_revision.dart';
import 'package:ai_reader/services/trace_server_content_hash.dart';
import 'package:ai_reader/services/reading_trace_merge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

part '../support/reading_sync_fixture.dart';
part 'reading_sync_session_cases.dart';

void main() {
  setupReadingSyncFixture();
  test(
    'remote pull preserves pending edits and queue payload',
    () => online(() async {
      await entry();
      await db.insert('pending_upload_operations', {
        'operation_id': 'pending',
        'user_id': owner,
        'entity_type': 'trace',
        'entity_id': 'trace',
        'operation': 'update',
        'payload_json': '{"new":true}',
        'created_at': '2026-01-01',
        'updated_at': '2026-01-01',
        'next_retry_at': '2099-01-01',
      });
      await BookService.getUserEntries(bookId: 'book');
      expect(
        (await db.query('user_entries')).single['user_input'],
        'local edit',
      );
      expect(
        (await db.query('pending_upload_operations')).single['payload_json'],
        '{"new":true}',
      );
    }),
  );
  test(
    'remote pull cannot resurrect a committed deletion',
    () => online(() async {
      await revision('delete');
      await BookService.getUserEntries(bookId: 'book');
      expect(await db.query('user_entries'), isEmpty);
    }),
  );
  test(
    'remote pull cannot resurrect a permanently deleted book',
    () => online(() async {
      await db.insert('locally_deleted_books', {
        'user_id': owner,
        'book_id': 'book',
      });
      await BookService.getUserEntries(bookId: 'book');
      expect(await db.query('user_entries'), isEmpty);
    }),
  );
  test(
    'remote pull preserves newer acknowledged local data',
    () => online(() async {
      await entry();
      await BookService.getUserEntries(bookId: 'book');
      expect(
        (await db.query('user_entries')).single['user_input'],
        'local edit',
      );
    }),
  );
  test(
    'remote-only trace is imported using client identity and server version',
    () => online(() async {
      await BookService.getUserEntries(bookId: 'book');
      final row = (await db.query('user_entries')).single;
      expect(row['id'], 'trace');
      expect(row['bmob_id'], remoteId);
      expect(row['updated_at'], '2026-01-01T00:00:00Z');
    }),
  );
  test(
    'newer acknowledged cloud state is accepted',
    () => online(() async {
      await entry();
      await establishReadBaseline();
      handler = (request) async => request.response.write(
        jsonEncode({
          'entries': [
            withProof({
              ...remote(),
              'updated_at': '2026-03-01T00:00:00Z',
              'user_input': 'new cloud',
            }),
          ],
        }),
      );
      await BookService.getUserEntries(bookId: 'book');
      expect(
        (await db.query('user_entries')).single['user_input'],
        'new cloud',
      );
    }),
  );
  for (final mismatch in ['owner', 'book', 'remote']) {
    test(
      'remote pull rejects $mismatch identity collision',
      () => online(() async {
        await entry();
        final change = switch (mismatch) {
          'owner' => {'user_id': other},
          'book' => {'book_id': 'different-book'},
          _ => {'bmob_id': other},
        };
        await db.update('user_entries', change);
        final before = await db.query('user_entries');
        await BookService.getUserEntries(bookId: 'book');
        expect(await db.query('user_entries'), before);
      }),
    );
  }
  test(
    'snapshot fence retains a previous delete even if an old row remains',
    () async {
      await entry();
      await revision('delete');
      final row = (await db.query('user_entries')).single;
      expect(
        await db.transaction(
          (tx) => ReadingTraceMerge.hasLocalFence(tx, owner, row),
        ),
        true,
      );
      expect(
        (await db.query('upload_entity_revisions')).single['last_revision'],
        2,
      );
    },
  );
  test(
    'same remote follow-up with transport timestamp differences is one identity',
    () async {
      await entry();
      await follow('local');
      await follow('mirror', time: '2026-01-01T00:00:02.000Z');
      expect(
        (await inspect(
          mode: RecapFollowScope.selected,
          ids: [followId],
        )).sources.single['follow_up_ids'],
        [followId],
      );
    },
  );
  test(
    'selected duplicate with different content still fails closed',
    () async {
      await entry();
      await follow('local');
      await follow('mirror', answer: 'different');
      await expectLater(
        inspect(mode: RecapFollowScope.all),
        throwsA(isA<RecapClientException>()),
      );
    },
  );
  test(
    'none excludes pending and unknown follow-ups without claiming them',
    () async {
      await entry();
      await follow('pending', synced: 0, remote: '');
      await follow('unknown', user: null);
      final before = await db.query('user_entry_follow_ups');
      expect((await inspect()).sources.single['follow_up_ids'], isEmpty);
      expect(await db.query('user_entry_follow_ups'), before);
      await expectLater(
        inspect(mode: RecapFollowScope.all),
        throwsA(isA<RecapClientException>()),
      );
    },
  );
  test('unselected follow-up edits do not alter none proof', () async {
    await entry();
    final before = await inspect();
    await follow('unselected', synced: 0, remote: '');
    expect((await inspect()).fingerprint, before.fingerprint);
  });
  test(
    'empty and subset scope do not scan unselected follow-up row budget',
    () async {
      await entry();
      await follow('selected');
      final batch = db.batch();
      for (var i = 0; i < 641; i++) {
        batch.insert('user_entry_follow_ups', {
          'id': 'pending-$i',
          'entry_id': 'trace',
          'user_id': owner,
          'question': 'q',
          'answer': 'a',
          'created_at': '2026-01-01',
          'remote_synced': 0,
          'remote_id': '',
        });
      }
      await batch.commit(noResult: true);
      await inspect();
      await inspect(mode: RecapFollowScope.selected, ids: [followId]);
      await expectLater(
        inspect(mode: RecapFollowScope.all),
        throwsA(
          isA<RecapClientException>().having(
            (e) => e.code,
            'code',
            'RECAP_SCOPE_TOO_LARGE',
          ),
        ),
      );
    },
  );
  test(
    'subset ignores unselected pending but rejects selected unknown alias',
    () async {
      await entry();
      await follow('selected');
      await follow('pending', synced: 0, remote: '');
      await inspect(mode: RecapFollowScope.selected, ids: [followId]);
      await follow('unknown', user: null);
      await expectLater(
        inspect(mode: RecapFollowScope.selected, ids: [followId]),
        throwsA(isA<RecapClientException>()),
      );
    },
  );
  test(
    'follow-up refresh reuses owned remote identity instead of adding a mirror',
    () => online(() async {
      await entry();
      await follow('local');
      handler = (request) async {
        expect(request.uri.path, '/api/entries/$remoteId/follow-ups');
        request.response.write(
          jsonEncode({
            'follow_ups': [
              {
                'id': followId,
                'entry_id': remoteId,
                'question': 'question',
                'answer': 'answer',
                'created_at': '2026-01-01T00:00:02.000Z',
              },
            ],
          }),
        );
      };
      await BookService.getUserEntryFollowUps('trace');
      expect(await db.query('user_entry_follow_ups'), hasLength(1));
    }),
  );
  registerReadingSyncSessionCases();
}
