import 'dart:convert';
import 'dart:io';

import 'package:ai_reader/services/bmob_api.dart';
import 'package:ai_reader/services/book_service.dart';
import 'package:ai_reader/services/database_service.dart';
import 'package:ai_reader/services/reliable_upload_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Database db;
  late Directory directory;

  setUp(() async {
    // No token: business methods may enqueue, but cannot dispatch real HTTP.
    SharedPreferences.setMockInitialValues({'auth_user_id': 'a'});
    await BmobApi.instance.init();
    databaseFactory = databaseFactoryFfi;
    directory = await Directory.systemTemp.createTemp('zhidu-local-owner-');
    db = await DatabaseService.openForTesting('${directory.path}/synthetic.db');
    await db.insert('books', {
      'id': 'book',
      'user_id': 'a',
      'title': 'synthetic',
      'author': '',
      'filePath': '',
      'addedAt': '2026-01-01',
      'lastOpenedAt': '2026-01-01',
    });
    for (final owner in ['a', 'b', '']) {
      await db.insert('highlights', {
        'id': 'h-$owner',
        'user_id': owner,
        'bookId': 'book',
        'chapterIndex': '0',
        'selectedText': 'synthetic-$owner',
        'startOffset': 0,
        'endOffset': 1,
        'note': 'original-$owner',
        'createdAt': '2026-01-01',
      });
      await db.insert('user_entries', {
        'id': 'trace-$owner',
        'user_id': owner,
        'book_id': 'book',
        'source': 'highlight',
        'user_input': 'original-$owner',
        'bmob_id': 'remote-$owner',
        'created_at': '2026-01-01',
        'metadata_json': jsonEncode({'source_record_id': 'h-$owner'}),
      });
      for (final parent in ['trace-$owner', 'remote-$owner']) {
        await db.insert('user_entry_follow_ups', {
          'id': 'follow-$parent',
          'user_id': owner,
          'entry_id': parent,
          'question': 'synthetic',
          'answer': 'synthetic',
          'created_at': '2026-01-01',
        });
      }
    }
  });
  tearDown(() async {
    ReliableUploadService.instance.stop();
    await db.close();
    await directory.delete(recursive: true);
  });

  for (final action in ['edit', 'delete']) {
    for (final owner in ['b', '']) {
      test('$action rejects foreign/unknown highlight owner=$owner', () async {
        final before = await db.query('user_entries');
        await expectLater(
          action == 'edit'
              ? BookService.updateHighlightNote('h-$owner', 'changed')
              : BookService.deleteHighlight('h-$owner'),
          throwsStateError,
        );
        expect(await db.query('user_entries'), before);
        expect(await db.query('highlights'), hasLength(3));
        expect(await db.query('user_entry_follow_ups'), hasLength(6));
        expect(await db.query('pending_upload_operations'), isEmpty);
      });
    }
  }
  test(
    'owned highlight edits atomically and preserves foreign/unknown traces',
    () async {
      await BookService.updateHighlightNote('h-a', 'changed');
      final rows = await db.query('user_entries', orderBy: 'id');
      expect(
        rows.singleWhere((r) => r['user_id'] == 'a')['user_input'],
        'changed',
      );
      for (final owner in ['b', '']) {
        expect(
          rows.singleWhere((r) => r['user_id'] == owner)['user_input'],
          'original-$owner',
        );
      }
      expect(
        (await db.query('pending_upload_operations')).single['user_id'],
        'a',
      );
      expect(
        (await db.query(
          'highlights',
          where: 'id = ?',
          whereArgs: ['h-a'],
        )).single['note'],
        'changed',
      );
    },
  );
  test(
    'owned highlight deletion cleans both parent aliases, not another owner',
    () async {
      await db.insert('user_entry_follow_ups', {
        'id': 'foreign-alias',
        'user_id': 'b',
        'entry_id': 'trace-a',
        'question': 'synthetic',
        'answer': '',
        'created_at': '2026-01-01',
      });
      await BookService.deleteHighlight('h-a');
      expect(await db.query('highlights'), hasLength(2));
      expect(await db.query('user_entries'), hasLength(2));
      final follows = await db.query('user_entry_follow_ups');
      expect(follows, hasLength(5));
      expect(follows.any((r) => r['user_id'] == 'a'), isFalse);
      expect(
        (await db.query('pending_upload_operations')).single['operation'],
        'delete',
      );
    },
  );
  test(
    'permanent deletion preserves same-book foreign/unknown history',
    () async {
      await BookService.permanentlyDeleteBookData('book');
      for (final table in ['highlights', 'user_entries']) {
        final rows = await db.query(table);
        expect(rows, hasLength(2));
        expect(rows.any((r) => r['user_id'] == 'a'), isFalse);
      }
      expect(await db.query('user_entry_follow_ups'), hasLength(4));
      expect((await db.query('locally_deleted_books')).single['user_id'], 'a');
      expect(
        (await db.query(
          'pending_upload_operations',
        )).every((r) => r['user_id'] == 'a'),
        isTrue,
      );
    },
  );
  for (final owner in ['b', '']) {
    test(
      'permanent deletion rejects foreign/unknown book owner=$owner',
      () async {
        await db.update('books', {'user_id': owner});
        await expectLater(
          BookService.permanentlyDeleteBookData('book'),
          throwsStateError,
        );
        expect(await db.query('user_entries'), hasLength(3));
        expect(await db.query('highlights'), hasLength(3));
        expect(await db.query('locally_deleted_books'), isEmpty);
        expect(await db.query('pending_upload_operations'), isEmpty);
      },
    );
  }
  test(
    'duplicate owned trace mapping is quarantined by rejection, never guessed',
    () async {
      final row = (await db.query(
        'user_entries',
        where: 'id = ?',
        whereArgs: ['trace-a'],
      )).single;
      await db.insert('user_entries', {...row, 'id': 'duplicate'});
      await expectLater(
        BookService.updateHighlightNote('h-a', 'changed'),
        throwsStateError,
      );
      expect(await db.query('pending_upload_operations'), isEmpty);
      expect(
        (await db.query(
          'highlights',
          where: 'id = ?',
          whereArgs: ['h-a'],
        )).single['note'],
        'original-a',
      );
    },
  );
  test(
    'queue failure rolls back highlight, trace and revision together',
    () async {
      await db.execute(
        """CREATE TRIGGER reject_queue BEFORE INSERT ON pending_upload_operations
      BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END""",
      );
      await expectLater(
        BookService.updateHighlightNote('h-a', 'changed'),
        throwsA(isA<DatabaseException>()),
      );
      expect(
        (await db.query(
          'user_entries',
          where: 'id = ?',
          whereArgs: ['trace-a'],
        )).single['user_input'],
        'original-a',
      );
      expect(
        (await db.query(
          'highlights',
          where: 'id = ?',
          whereArgs: ['h-a'],
        )).single['note'],
        'original-a',
      );
      expect(await db.query('upload_entity_revisions'), isEmpty);
      expect(await db.query('pending_upload_operations'), isEmpty);
    },
  );
}
