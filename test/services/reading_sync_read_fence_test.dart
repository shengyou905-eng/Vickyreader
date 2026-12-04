import 'dart:async';
import 'dart:convert';

import 'package:ai_reader/services/book_service.dart';
import 'package:ai_reader/services/reading_trace_read_fence.dart';
import 'package:ai_reader/services/reliable_upload_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_sync_boundaries_test.dart' as fixture;

Future<void> _enqueue(ReliableUploadService uploader) =>
    fixture.db.transaction((tx) async {
      await uploader.enqueueTrace(
        tx,
        userId: fixture.owner,
        entityId: 'trace',
        operation: 'update',
        payload: {
          'source': 'thought',
          'book_id': 'book',
          'user_input': 'local edit',
        },
      );
    });

Future<bool> _unchanged(
  ReadingTraceReadFence fence, {
  String owner = fixture.owner,
}) => fixture.db.transaction((tx) => fence.unchanged(tx, owner, {'trace'}));

void main() {
  fixture.setupReadingSyncFixture();

  test(
    'stable historical revision accepts a newer cloud update',
    () => fixture.online(() async {
      await fixture.entry();
      await fixture.revision('update');
      await fixture.establishReadBaseline();
      fixture.handler = (request) async {
        request.response.write(
          jsonEncode({
            'entries': [
              fixture.withProof({
                ...fixture.remote(),
                'user_input': 'new cloud',
                'updated_at': '2026-03-01T00:00:00Z',
              }),
            ],
          }),
        );
      };
      await BookService.getUserEntries(bookId: 'book');
      expect(
        (await fixture.db.query('user_entries')).single['user_input'],
        'new cloud',
      );
      expect(
        (await fixture.db.query(
          'upload_entity_revisions',
        )).single['last_revision'],
        2,
      );
      expect(await fixture.db.query('pending_upload_operations'), isEmpty);
    }),
  );

  test(
    'same-revision pending generation change invalidates a read fence',
    () async {
      final uploader = ReliableUploadService(
        databaseProvider: () async => fixture.db,
      );
      await _enqueue(uploader);
      final fence = await ReadingTraceReadFence.capture(
        fixture.db,
        fixture.owner,
      );
      expect(await _unchanged(fence), true);
      final revision = (await fixture.db.query(
        'upload_entity_revisions',
      )).single;
      await fixture.db.rawUpdate(
        'UPDATE pending_upload_operations SET generation = generation + 1',
      );
      expect(
        (await fixture.db.query('upload_entity_revisions')).single,
        revision,
      );
      expect(await _unchanged(fence), false);
    },
  );

  test('fence compares only matching owner and row identities', () async {
    await fixture.revision('update');
    final fence = await ReadingTraceReadFence.capture(
      fixture.db,
      fixture.owner,
    );
    for (final identity in [
      ('unrelated', fixture.owner),
      ('trace', fixture.other),
    ]) {
      await fixture.db.insert('upload_entity_revisions', {
        'user_id': identity.$2,
        'entity_type': 'trace',
        'entity_id': identity.$1,
        'last_revision': 9,
        'state_hash': 'synthetic',
        'book_id': 'book',
      });
    }
    expect(await _unchanged(fence), true);
    expect(await _unchanged(fence, owner: fixture.other), false);
  });

  test(
    'pre-existing pending ACK fences late GET but permits next fresh GET',
    () => fixture.online(() async {
      await fixture.entry();
      await fixture.db.update('user_entries', {
        'updated_at': '2025-12-01T00:00:00Z',
      });
      final uploader = ReliableUploadService(
        databaseProvider: () async => fixture.db,
      );
      await _enqueue(uploader);
      final revisionBefore = (await fixture.db.query(
        'upload_entity_revisions',
      )).single;
      final received = Completer<void>(), release = Completer<void>();
      fixture.releases.add(release);
      var gets = 0, puts = 0;
      fixture.handler = (request) async {
        if (request.method == 'GET') {
          gets++;
          if (gets == 1) {
            received.complete();
            await release.future;
          }
          request.response.write(
            jsonEncode({
              'entries': [
                fixture.withProof({
                  ...fixture.remote(),
                  if (gets > 1) 'user_input': 'fresh after ACK',
                }, version: gets > 1 ? 3 : 1),
              ],
            }),
          );
        } else {
          expect(request.method, 'PUT');
          puts++;
          final sent =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          request.response.write(
            jsonEncode({'entry': fixture.mockAcknowledgement(sent)}),
          );
        }
      };
      final pull = BookService.getUserEntries(bookId: 'book');
      await received.future;
      await uploader.drain();
      expect(puts, 1);
      expect(await fixture.db.query('pending_upload_operations'), isEmpty);
      expect(
        (await fixture.db.query('upload_entity_revisions')).single,
        revisionBefore,
      );
      release.complete();
      await pull;
      expect(
        (await fixture.db.query('user_entries')).single['user_input'],
        'local edit',
      );
      await BookService.getUserEntries(bookId: 'book');
      expect(gets, 2);
      expect(
        (await fixture.db.query('user_entries')).single['user_input'],
        'fresh after ACK',
      );
    }),
  );

  for (final permanentlyDeletedBook in [false, true]) {
    test(
      'deletion during GET remains fenced book=$permanentlyDeletedBook',
      () => fixture.online(() async {
        await fixture.entry();
        final received = Completer<void>(), release = Completer<void>();
        fixture.releases.add(release);
        fixture.handler = (request) async {
          received.complete();
          await release.future;
          request.response.write(
            jsonEncode({
              'entries': [fixture.remote()],
            }),
          );
        };
        final pull = BookService.getUserEntries(bookId: 'book');
        await received.future;
        if (permanentlyDeletedBook) {
          await fixture.db.insert('locally_deleted_books', {
            'user_id': fixture.owner,
            'book_id': 'book',
          });
        } else {
          await fixture.revision('delete');
        }
        await fixture.db.delete('user_entries');
        release.complete();
        await pull;
        expect(await fixture.db.query('user_entries'), isEmpty);
      }),
    );
  }
}
