import 'dart:async';
import 'dart:convert';

import 'package:ai_reader/services/auth_session_scope.dart';
import 'package:ai_reader/services/book_recap_material_catalog.dart';
import 'package:ai_reader/services/book_service.dart';
import 'package:ai_reader/services/reliable_upload_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'reading_sync_boundaries_test.dart' as fixture;

// Real isolated SQLite; only the scheduling of a read is controlled.
class _AfterRead implements Database {
  final Database db;
  final Future<void> Function(String) after;
  _AfterRead(this.db, this.after);

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) async {
    final rows = await db.query(
      table,
      distinct: distinct,
      columns: columns,
      where: where,
      whereArgs: whereArgs,
      groupBy: groupBy,
      having: having,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
    );
    await after(table);
    return rows;
  }

  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction) action, {
    bool? exclusive,
  }) => db.transaction(action, exclusive: exclusive);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  fixture.setupReadingSyncFixture();

  test(
    'review: delayed GET must not overwrite an acknowledged edit with clock skew',
    () => fixture.online(() async {
      await fixture.entry();
      await fixture.db.update('user_entries', {
        'updated_at': '2026-01-01T00:00:00Z',
      });
      final readStarted = Completer<void>(), release = Completer<void>();
      fixture.releases.add(release);
      final oldCloud = {
        ...fixture.remote(),
        'updated_at': '2026-01-02T00:00:00Z',
      };
      fixture.handler = (request) async {
        if (request.method == 'GET') {
          expect(request.uri.path, '/api/entries');
          readStarted.complete();
          await release.future;
          request.response.write(
            jsonEncode({
              'entries': [oldCloud],
            }),
          );
        } else {
          expect(request.method, 'PUT');
          expect(request.uri.path, '/api/entries/client/trace');
          final sent =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          expect(sent['user_input'], 'acknowledged edit');
          request.response.write(
            jsonEncode({
              'entry': {
                ...fixture.mockAcknowledgement(sent),
                'user_input': 'acknowledged edit',
                'updated_at': '2026-01-03T00:00:00Z',
              },
            }),
          );
        }
      };
      final pull = BookService.getUserEntries(bookId: 'book');
      await readStarted.future;
      final uploader = ReliableUploadService(
        databaseProvider: () async => fixture.db,
      );
      await fixture.db.transaction((tx) async {
        await tx.update(
          'user_entries',
          {
            'user_input': 'acknowledged edit',
            'updated_at': '2026-01-01T00:01:00Z',
          },
          where: 'id = ?',
          whereArgs: ['trace'],
        );
        await uploader.enqueueTrace(
          tx,
          userId: fixture.owner,
          entityId: 'trace',
          operation: 'update',
          payload: {
            'source': 'thought',
            'book_id': 'book',
            'user_input': 'acknowledged edit',
          },
        );
      });
      await uploader.drain();
      expect(await fixture.db.query('pending_upload_operations'), isEmpty);
      release.complete();
      await pull;
      expect(
        (await fixture.db.query('user_entries')).single['user_input'],
        'acknowledged edit',
      );
    }),
  );

  test(
    'review: concurrently edited follow-up must not remain a selectable stale preview',
    () async {
      await fixture.entry();
      await fixture.follow('local');
      var changed = false;
      final db = _AfterRead(fixture.db, (table) async {
        if (table == 'user_entry_follow_ups' && !changed) {
          changed = true;
          await fixture.db.update('user_entry_follow_ups', {
            'question': 'revised question',
          });
        }
      });
      final choice = (await BookRecapMaterialCatalog(
        () async => db,
      ).materials(AuthSessionScope.capture(), 'book')).single;
      expect(changed, true);
      expect(
        (await fixture.db.query('user_entry_follow_ups')).single['question'],
        'revised question',
      );
      final staleSelectable =
          choice.unavailableReason == null &&
          choice.followUps.single.question == 'question';
      expect(
        staleSelectable,
        false,
        reason:
            'Refresh the preview or require reconfirmation when its evidence changes',
      );
    },
  );

  for (final metadataId in [true, false]) {
    test(
      'review: legacy null client ID uses remote identity (metadata=$metadataId)',
      () => fixture.online(() async {
        fixture.handler = (request) async {
          request.response.write(
            jsonEncode({
              'entries': [
                fixture.withProof({
                  ...fixture.remote(),
                  'client_entry_id': null,
                  'metadata_json': metadataId ? {'local_id': 'legacy'} : {},
                }),
              ],
            }),
          );
        };
        await BookService.getUserEntries(bookId: 'book');
        final row = (await fixture.db.query('user_entries')).single;
        expect(row['id'], fixture.remoteId);
        expect(row['user_id'], fixture.owner);
      }),
    );
  }
}
