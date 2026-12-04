import 'package:sqflite/sqflite.dart';

/// Additive v19 migration. Existing revisions are NOT server confirmations.
Future<void> createReadingSyncSchema(DatabaseExecutor db) async {
  await db.execute('''CREATE TABLE IF NOT EXISTS reading_sync_baselines (
    origin TEXT NOT NULL, user_id TEXT NOT NULL, entity_id TEXT NOT NULL,
    remote_id TEXT NOT NULL, book_id TEXT NOT NULL,
    server_version TEXT NOT NULL, server_hash TEXT NOT NULL,
    local_hash TEXT NOT NULL, confirmation_kind TEXT NOT NULL
      CHECK (confirmation_kind IN ('ack', 'read')),
    writer_id TEXT, client_revision INTEGER,
    PRIMARY KEY (origin, user_id, entity_id),
    UNIQUE (origin, user_id, remote_id)
  )''');
  await db.execute('''CREATE TABLE IF NOT EXISTS reading_sync_conflicts (
    origin TEXT NOT NULL, user_id TEXT NOT NULL, entity_id TEXT NOT NULL,
    remote_id TEXT NOT NULL, book_id TEXT NOT NULL, reason TEXT NOT NULL,
    local_hash TEXT NOT NULL, remote_hash TEXT NOT NULL,
    local_json TEXT NOT NULL, remote_json TEXT NOT NULL,
    PRIMARY KEY (origin, user_id, entity_id, local_hash, remote_hash)
  )''');
  await db.execute('''CREATE INDEX IF NOT EXISTS idx_reading_conflict_book
    ON reading_sync_conflicts(user_id, book_id)''');
  // Deleting private originals must not leave a hidden copy in quarantine.
  // Baselines contain hashes only and remain for conditional delete/replay.
  await db.execute('''CREATE TRIGGER IF NOT EXISTS reading_conflict_delete
    AFTER DELETE ON user_entries BEGIN
      DELETE FROM reading_sync_conflicts
      WHERE user_id = OLD.user_id AND entity_id = OLD.id;
    END''');
  for (final table in {
    'reading_sync_baselines': [
      'origin',
      'user_id',
      'entity_id',
      'remote_id',
      'book_id',
      'server_version',
      'server_hash',
      'local_hash',
      'confirmation_kind',
      'writer_id',
      'client_revision',
    ],
    'reading_sync_conflicts': [
      'origin',
      'user_id',
      'entity_id',
      'remote_id',
      'book_id',
      'reason',
      'local_hash',
      'remote_hash',
      'local_json',
      'remote_json',
    ],
  }.entries) {
    final columns = (await db.rawQuery(
      'PRAGMA table_info(${table.key})',
    )).map((r) => r['name']).toSet();
    if (!columns.containsAll(table.value)) {
      throw StateError('Reading sync schema mismatch; original data retained');
    }
  }
}
