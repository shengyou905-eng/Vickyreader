import 'package:ai_reader/services/auth_session_scope.dart';
import 'package:ai_reader/services/book_recap_client_contract.dart';
import 'package:ai_reader/services/book_recap_material_catalog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'reading_sync_boundaries_test.dart' as fixture;

// The query still executes against isolated SQLite. Only its completion races.
class _PreviewChange implements Database {
  final Database db;
  final Future<void> Function() change;
  bool fired = false;
  _PreviewChange(this.db, this.change);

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
    if (table == 'user_entry_follow_ups' && !fired) {
      fired = true;
      await change();
    }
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
  for (final change in ['delete', 'append', 'identity', 'pending', 'owner']) {
    test(
      'preview $change during read disables and removes stale questions',
      () async {
        await fixture.entry();
        await fixture.follow('local');
        final db = _PreviewChange(fixture.db, () async {
          switch (change) {
            case 'delete':
              await fixture.db.delete('user_entry_follow_ups');
            case 'append':
              await fixture.follow('new', remote: fixture.other);
            case 'identity':
              await fixture.db.update('user_entry_follow_ups', {
                'remote_id': fixture.other,
              });
            case 'pending':
              await fixture.db.update('user_entry_follow_ups', {
                'remote_synced': 0,
              });
            case 'owner':
              await fixture.db.update('user_entry_follow_ups', {
                'user_id': fixture.other,
              });
          }
        });
        final choice = (await BookRecapMaterialCatalog(
          () async => db,
        ).materials(AuthSessionScope.capture(), 'book')).single;
        expect(db.fired, true);
        expect(
          choice.unavailableReason,
          const RecapClientException('LOCAL_CHANGED').message,
        );
        expect(choice.followUps, isEmpty);
      },
    );
  }

  test(
    'stable unselected pending follow-up does not disable parent or subset',
    () async {
      await fixture.entry();
      await fixture.follow('selected');
      await fixture.follow('pending', synced: 0, remote: '');
      final choice = (await BookRecapMaterialCatalog(
        () async => fixture.db,
      ).materials(AuthSessionScope.capture(), 'book')).single;
      expect(choice.unavailableReason, isNull);
      expect(choice.followUps, hasLength(2));
      await fixture.inspect();
      await fixture.inspect(
        mode: RecapFollowScope.selected,
        ids: [fixture.followId],
      );
      await expectLater(
        fixture.inspect(mode: RecapFollowScope.all),
        throwsA(isA<RecapClientException>()),
      );
    },
  );
}
