import { Kysely, sql } from 'kysely';
import { DB } from 'src/schema/index.js';
import { repairExternalDuplicatePathsInTransaction } from 'src/schema/ohos-migrations/repair-external-library-paths-v2.js';

// Keep the fork's data-migration version in the existing metadata table rather
// than adding a fork-only entry to upstream's Kysely migration history.
const migrationKey = 'ohos-data-migration-restore-external-path-mode-v3';
const repairKey = 'external-library-duplicate-repair-v1';

export async function up(db: Kysely<DB>): Promise<boolean> {
  const existing = await sql<{ exists: boolean }>`
    SELECT EXISTS (SELECT 1 FROM system_metadata WHERE key = ${migrationKey}) AS "exists"
  `.execute(db);
  if (existing.rows[0].exists) {
    return false;
  }

  let state: Record<string, unknown>;
  await sql`SAVEPOINT ohos_external_path_repair`.execute(db);
  try {
    // A bounded first batch runs in the same upgrade transaction. Additional
    // batches continue automatically after startup without holding a long lock.
    const result = await repairExternalDuplicatePathsInTransaction(db);
    state = { ...result, complete: result.remaining === 0, checkedAt: new Date().toISOString() };
    await sql`RELEASE SAVEPOINT ohos_external_path_repair`.execute(db);
  } catch (error) {
    await sql`ROLLBACK TO SAVEPOINT ohos_external_path_repair`.execute(db);
    await sql`RELEASE SAVEPOINT ohos_external_path_repair`.execute(db);
    // The worker retries automatically. Never leave a partial batch behind or
    // prevent the server from starting because another process held a lock.
    state = {
      complete: false,
      deferred: true,
      reason: error instanceof Error ? error.name : 'UnknownError',
      checkedAt: new Date().toISOString(),
    };
  }

  await sql`
    INSERT INTO system_metadata(key, value) VALUES (${repairKey}, ${JSON.stringify(state)}::text::jsonb)
    ON CONFLICT (key) DO UPDATE SET value = excluded.value
  `.execute(db);
  // Check every external path, including rows already marked as path-based:
  // the marker alone does not prove that their stored checksums are correct.
  // This checkpoint drives a paced database-only background job.
  const checkpoint = { startedAt: new Date().toISOString(), scanned: 0, updated: 0, failed: 0 };
  await sql`
    INSERT INTO system_metadata(key, value)
    VALUES ('external-library-path-checksum-backfill', ${JSON.stringify(checkpoint)}::text::jsonb)
    ON CONFLICT (key) DO UPDATE SET value = excluded.value
  `.execute(db);

  // Remove the obsolete switch from persisted configuration. Config-file
  // installations are also safe: unknown keys are ignored by the parser.
  await sql`
    UPDATE system_metadata SET value = value #- '{library,useContentHash}'
    WHERE key = 'system-config' AND (value->'library') ? 'useContentHash'
  `.execute(db);

  await sql`
    INSERT INTO system_metadata(key, value)
    VALUES (${migrationKey}, ${JSON.stringify({ version: 3, appliedAt: new Date().toISOString() })}::text::jsonb)
  `.execute(db);
  return true;
}
