import { Kysely } from 'kysely';
import { SystemMetadataKey } from 'src/enum.js';
import { DB } from 'src/schema/index.js';
import {
  repairExternalDuplicatePathsInTransaction,
  type ExternalDuplicateRepairResult,
} from 'src/schema/ohos-migrations/repair-external-library-paths-v1.js';
import type { ExternalDuplicateReparseItem, ExternalDuplicateReparseState } from 'src/types.js';

export async function repairExternalDuplicatePaths(db: Kysely<DB>): Promise<ExternalDuplicateRepairResult> {
  return db.transaction().execute(repairExternalDuplicatePathsInTransaction);
}

const sameDate = (actual: Date | null, original: string | null) =>
  actual === null ? original === null : original !== null && actual.getTime() === Date.parse(original);

/** Apply only the conflicted dates, while preserving concurrent user edits. */
export async function completeExternalDuplicateReparse(
  db: Kysely<DB>,
  expected: ExternalDuplicateReparseItem,
  dates: { dateTimeOriginal: Date; localDateTime: Date; timeZone: string | null } | null,
): Promise<'updated' | 'changed' | 'gone'> {
  return db.transaction().execute(async (tx) => {
    // The repair transaction locks asset before system_metadata; keep the same
    // order here to avoid a deadlock when several workers start together.
    const current = await tx
      .selectFrom('asset as a')
      .innerJoin('asset_exif as e', 'e.assetId', 'a.id')
      .select([
        'a.originalPath',
        'a.deletedAt',
        'a.isExternal',
        'a.fileCreatedAt',
        'a.localDateTime',
        'e.dateTimeOriginal',
        'e.timeZone',
        'e.lockedProperties',
      ])
      .where('a.id', '=', expected.id)
      .forUpdate()
      .executeTakeFirst();
    const stateRow = await tx
      .selectFrom('system_metadata')
      .select('value')
      .where('key', '=', SystemMetadataKey.ExternalLibraryDuplicateReparse)
      .forUpdate()
      .executeTakeFirst();
    const state = stateRow?.value as ExternalDuplicateReparseState | undefined;
    const queued = state?.pending.find((item) => item.id === expected.id);
    if (!state || !queued || JSON.stringify(queued) !== JSON.stringify(expected)) {
      return 'gone';
    }
    const changed =
      !dates ||
      !current ||
      current.deletedAt !== null ||
      !current.isExternal ||
      current.originalPath !== queued.originalPath ||
      !sameDate(current.fileCreatedAt, queued.fileCreatedAt) ||
      !sameDate(current.localDateTime, queued.localDateTime) ||
      !sameDate(current.dateTimeOriginal, queued.dateTimeOriginal) ||
      current.timeZone !== queued.timeZone ||
      current.lockedProperties?.some((property) => property === 'dateTimeOriginal' || property === 'timeZone');

    if (!changed && dates) {
      await tx
        .updateTable('asset')
        .set({ fileCreatedAt: dates.dateTimeOriginal, localDateTime: dates.localDateTime })
        .where('id', '=', expected.id)
        .execute();
      await tx
        .updateTable('asset_exif')
        .set({ dateTimeOriginal: dates.dateTimeOriginal, timeZone: dates.timeZone })
        .where('assetId', '=', expected.id)
        .execute();
    }

    const value: ExternalDuplicateReparseState = {
      ...state,
      pending: state.pending.filter((item) => item.id !== expected.id),
      ...(changed && {
        skipped: [...(state.skipped ?? []), { id: expected.id, reason: 'asset or locked dates changed' }],
      }),
    };
    await tx
      .updateTable('system_metadata')
      .set({ value })
      .where('key', '=', SystemMetadataKey.ExternalLibraryDuplicateReparse)
      .execute();
    return changed ? 'changed' : 'updated';
  });
}
