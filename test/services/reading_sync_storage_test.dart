import 'dart:io';
import 'package:ai_reader/services/database_service.dart';
import 'package:ai_reader/services/reading_sync_schema.dart';
import 'package:ai_reader/services/reading_sync_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory dir;
  late Database db;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('zhidu-sync19-storage-');
    db = await openDatabase(
      '${dir.path}/synthetic.db',
      version: 18,
      onCreate: (db, _) async {
        await db.execute('''CREATE TABLE user_entries (id TEXT PRIMARY KEY,
          user_id TEXT, book_id TEXT, user_input TEXT, metadata_json TEXT)''');
        await db.insert('user_entries', {
          'id': 'legacy',
          'user_id': null,
          'book_id': 'book',
          'user_input': 'original private text',
          'metadata_json': '{"unknown":true}',
        });
      },
    );
  });
  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  test(
    'real upgrade refuses incompatible preexisting sync table without advancing version',
    () async {
      final before = await db.query('user_entries');
      await db.execute('CREATE TABLE reading_sync_baselines (unrelated TEXT)');
      await db.close();
      await expectLater(
        DatabaseService.openForTesting('${dir.path}/synthetic.db'),
        throwsStateError,
      );
      db = await openDatabase('${dir.path}/synthetic.db');
      expect(await db.getVersion(), 18);
      expect(await db.query('user_entries'), before);
      expect(
        await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE name='reading_sync_conflicts'",
        ),
        isEmpty,
      );
    },
  );

  test(
    '18 to 19 preserves every legacy field and creates no assumed ACK',
    () async {
      final before = await db.query('user_entries');
      await db.close();
      db = await DatabaseService.openForTesting('${dir.path}/synthetic.db');
      expect(await db.getVersion(), 19);
      expect(await db.query('user_entries'), before);
      expect(await db.query('reading_sync_baselines'), isEmpty);
      expect(await db.query('reading_sync_conflicts'), isEmpty);
      await db.transaction(createReadingSyncSchema);
      expect(await db.query('user_entries'), before);
    },
  );

  test(
    'failed migration rolls back DDL and leaves old records and version',
    () async {
      expect(
        () => db.transaction((tx) async {
          await createReadingSyncSchema(tx);
          throw StateError('synthetic failure');
        }),
        throwsStateError,
      );
      // Await the transaction before reading the connection again.
      await Future<void>.delayed(Duration.zero);
      expect(await db.getVersion(), 18);
      expect(
        (await db.query('user_entries')).single['user_input'],
        'original private text',
      );
      expect(
        await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE name = 'reading_sync_baselines'",
        ),
        isEmpty,
      );
    },
  );

  test(
    'conflict quarantine survives reopen, is owner-scoped and delete removes private copies',
    () async {
      await db.transaction(createReadingSyncSchema);
      await db.update('user_entries', {'user_id': 'A'});
      final local = (await db.query('user_entries')).single;
      final remote = {'id': 'remote', 'user_input': 'other text'};
      await db.transaction((tx) async {
        await ReadingSyncStore.quarantine(
          tx,
          'A',
          local,
          remote,
          'unknown_base',
        );
        await ReadingSyncStore.quarantine(
          tx,
          'A',
          local,
          remote,
          'unknown_base',
        );
      });
      await db.close();
      db = await openDatabase('${dir.path}/synthetic.db');
      expect(await ReadingSyncStore.conflicted(db, 'A', 'legacy'), isTrue);
      expect(await ReadingSyncStore.conflicted(db, 'B', 'legacy'), isFalse);
      expect(await db.query('reading_sync_conflicts'), hasLength(1));
      expect(
        (await db.query('reading_sync_conflicts')).single['local_json'],
        contains('original private text'),
      );
      await db.delete('user_entries', where: 'id = ?', whereArgs: ['legacy']);
      expect(await db.query('reading_sync_conflicts'), isEmpty);
    },
  );
}
