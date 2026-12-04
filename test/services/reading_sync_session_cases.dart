part of 'reading_sync_boundaries_test.dart';

void registerReadingSyncSessionCases() {
  for (final returning in [false, true]) {
    test(
      'late follow-up pull cannot restore a deleted parent returning=$returning',
      () => online(() async {
        await entry();
        final received = Completer<void>(), release = Completer<void>();
        releases.add(release);
        handler = (request) async {
          received.complete();
          await release.future;
          request.response.write(
            jsonEncode({
              'follow_ups': [
                {
                  'id': followId,
                  'entry_id': remoteId,
                  'question': 'q',
                  'answer': 'a',
                  'created_at': '2026-01-01T00:00:00Z',
                },
              ],
            }),
          );
        };
        final result = BookService.getUserEntryFollowUps('trace');
        await received.future;
        if (returning) {
          await revision('delete');
        } else {
          await db.delete('user_entries');
        }
        release.complete();
        expect(await result, isEmpty);
        expect(await db.query('user_entry_follow_ups'), isEmpty);
      }),
    );
    test(
      'entry pull discards late response after account switch returning=$returning',
      () => online(() async {
        final received = Completer<void>(), release = Completer<void>();
        releases.add(release);
        handler = (request) async {
          received.complete();
          await release.future;
          request.response.write(
            jsonEncode({
              'entries': [remote()],
            }),
          );
        };
        final result = BookService.getUserEntries(bookId: 'book');
        final rejected = expectLater(result, throwsA(isA<StaleAuthSession>()));
        await received.future;
        await account(other);
        if (returning) await account(owner);
        release.complete();
        await rejected;
        expect(await db.query('user_entries'), isEmpty);
      }),
    );
    test(
      'free-note sync stops after account switch, returning=$returning',
      () => online(() async {
        await db.insert('free_notes', {
          'id': 'note',
          'user_id': owner,
          'title': '',
          'content': 'synthetic private',
          'xiaou_authorized': 0,
          'created_at': '2026-01-01',
          'updated_at': '2026-01-01',
        });
        final received = Completer<void>(), release = Completer<void>();
        releases.add(release);
        var posts = 0;
        handler = (request) async {
          expect(request.uri.path, '/api/free-notes');
          if (request.method == 'GET') {
            received.complete();
            await release.future;
            request.response.write('{"notes":[]}');
          } else {
            posts++;
            await request.drain<void>();
            request.response.write('{"note":{}}');
          }
        };
        final syncing = BookService.syncFreeNotes();
        await received.future;
        await account(other);
        if (returning) await account(owner);
        release.complete();
        expect(await syncing, isFalse);
        expect(posts, 0);
        expect((await db.query('free_notes')).single['user_id'], owner);
      }),
    );
  }
  test(
    'stable free-note sync preserves local content and original account',
    () => online(() async {
      await db.insert('free_notes', {
        'id': 'note',
        'user_id': owner,
        'title': '',
        'content': 'synthetic private',
        'xiaou_authorized': 0,
        'created_at': '2026-01-01',
        'updated_at': '2026-02-01',
      });
      final posts = <Map>[];
      handler = (request) async {
        expect(
          request.headers.value('authorization'),
          'Bearer synthetic-$owner',
        );
        if (request.method == 'GET') {
          request.response.write(
            jsonEncode({
              'notes': [
                {
                  'id': 'note',
                  'user_id': owner,
                  'content': 'old',
                  'updated_at': '2026-01-01',
                },
                {'id': 'foreign', 'user_id': other, 'content': 'wrong account'},
              ],
            }),
          );
        } else {
          posts.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map);
          request.response.write('{"note":{}}');
        }
      };
      expect(await BookService.syncFreeNotes(), true);
      expect(
        (await db.query('free_notes')).single['content'],
        'synthetic private',
      );
      expect(posts.single['content'], 'synthetic private');
    }),
  );
}
