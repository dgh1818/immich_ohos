import { Injectable } from '@nestjs/common';
import { OnJob } from 'src/decorators.js';
import { DatabaseLock, JobName, JobStatus, QueueName, SystemMetadataKey } from 'src/enum.js';
import { BaseService } from 'src/services/base.service.js';
import { ExternalLibraryPathChecksumBackfillState } from 'src/types.js';

const EXTERNAL_LIBRARY_HASH_RETRY_ATTEMPTS = 3;
const EXTERNAL_LIBRARY_PATH_BATCH_SIZE = 500;

@Injectable()
export class ExternalLibraryChecksumService extends BaseService {
  @OnJob({ name: JobName.LibraryRepairDuplicatePaths, queue: QueueName.Library })
  async handleRepairDuplicatePaths(): Promise<JobStatus> {
    const current = await this.systemMetadataRepository.get(SystemMetadataKey.ExternalLibraryDuplicateRepair);
    if (current?.complete) {
      return JobStatus.Skipped;
    }
    try {
      const result = await this.assetRepository.repairExternalDuplicatePaths();
      const complete = result.remaining === 0;
      await this.systemMetadataRepository.set(SystemMetadataKey.ExternalLibraryDuplicateRepair, {
        ...result,
        complete,
        checkedAt: new Date().toISOString(),
      });
      if (result.selected > 0 && !complete) {
        await this.jobRepository.queue({ name: JobName.LibraryRepairDuplicatePaths, data: { delay: 30_000 } });
      } else if (!complete) {
        this.logger.warn(`External duplicate repair left ${result.remaining} conflicting paths unchanged`);
      }
      const pending = await this.systemMetadataRepository.get(SystemMetadataKey.ExternalLibraryDuplicateReparse);
      if (pending?.pending?.[0]?.id) {
        await this.jobRepository.queue({
          name: JobName.AssetRepairExternalDuplicateDates,
          data: { id: pending.pending[0].id },
        });
      }
      return JobStatus.Success;
    } catch (error: Error | any) {
      this.logger.warn(`External duplicate repair will retry: ${error}`);
      await this.jobRepository.queue({ name: JobName.LibraryRepairDuplicatePaths, data: { delay: 5 * 60_000 } });
      return JobStatus.Failed;
    }
  }

  // Jobs queued by older releases are acknowledged without reading file contents.
  @OnJob({ name: JobName.LibraryBackfillChecksums, queue: QueueName.Library })
  handleBackfillChecksums(): Promise<JobStatus> {
    return Promise.resolve(JobStatus.Skipped);
  }

  @OnJob({ name: JobName.LibraryBackfillPathChecksums, queue: QueueName.Library })
  async handleBackfillPathChecksums(): Promise<JobStatus> {
    return this.databaseRepository.withLock(DatabaseLock.ExternalLibraryPathChecksumBackfill, () =>
      this.backfillPathChecksums(),
    );
  }

  private async backfillPathChecksums(): Promise<JobStatus> {
    const repair = await this.systemMetadataRepository.get(SystemMetadataKey.ExternalLibraryDuplicateRepair);
    if (!repair?.complete) {
      // Do not mark path-hash collisions as permanently failed before the
      // automatic duplicate repair has run.
      await this.jobRepository.queue({ name: JobName.LibraryRepairDuplicatePaths, data: { delay: 5 * 60_000 } });
      await this.jobRepository.queue({ name: JobName.LibraryBackfillPathChecksums, data: { delay: 5 * 60_000 } });
      return JobStatus.Skipped;
    }

    const currentState = await this.systemMetadataRepository.get(SystemMetadataKey.ExternalLibraryPathChecksumBackfill);
    if (currentState?.completedAt) {
      return JobStatus.Skipped;
    }

    const state: ExternalLibraryPathChecksumBackfillState = {
      startedAt: currentState?.startedAt ?? new Date().toISOString(),
      scanned: currentState?.scanned ?? 0,
      updated: currentState?.updated ?? 0,
      failed: currentState?.failed ?? 0,
      retryCycle: currentState?.retryCycle,
      lastFailureCount: currentState?.lastFailureCount,
      afterId: currentState?.afterId,
      retry: currentState?.retry,
    };

    const assets = await this.assetRepository.getExternalLibraryPathChecksumBackfillPage({
      afterId: state.afterId,
      limit: EXTERNAL_LIBRARY_PATH_BATCH_SIZE,
    });

    if (assets.length === 0) {
      if (state.failed > 0) {
        // A concurrent edit or checksum collision may become resolvable after
        // another batch. Do not report success while any paths remain unchecked.
        // Back off to avoid repeatedly loading small NAS databases.
        const failureCount = state.failed;
        state.retryCycle = (state.retryCycle ?? 0) + 1;
        state.lastFailureCount = failureCount;
        state.scanned = 0;
        state.updated = 0;
        state.failed = 0;
        delete state.afterId;
        delete state.retry;
        const delay = Math.min(6 * 60 * 60_000, 5 * 60_000 * 2 ** Math.min(state.retryCycle - 1, 8));
        await this.systemMetadataRepository.set(SystemMetadataKey.ExternalLibraryPathChecksumBackfill, state);
        await this.jobRepository.queue({ name: JobName.LibraryBackfillPathChecksums, data: { delay } });
        this.logger.warn(`External library path audit will retry ${failureCount} conflicting or changed entries`);
        return JobStatus.Success;
      }
      state.completedAt = new Date().toISOString();
      delete state.afterId;
      delete state.retry;
      delete state.lastFailureCount;
      await this.systemMetadataRepository.set(SystemMetadataKey.ExternalLibraryPathChecksumBackfill, state);
      this.logger.log(
        `Finished external library path checksum audit: ${state.scanned} scanned, ${state.updated} verified, ${state.failed} failed`,
      );
      return JobStatus.Success;
    }

    const lastId = assets.at(-1)!.id;

    try {
      const updated = await this.assetRepository.updateAllExternalToPathHash(assets);
      state.updated += updated;
      state.failed += assets.length - updated;
      state.afterId = lastId;
      state.scanned += assets.length;
      delete state.retry;
    } catch (error: Error | any) {
      const attempts = state.retry?.id === lastId ? state.retry.attempts + 1 : 1;
      if (attempts < EXTERNAL_LIBRARY_HASH_RETRY_ATTEMPTS) {
        state.retry = { id: lastId, attempts };
        this.logger.error(
          `Failed to update path checksums for batch ending at ${lastId}; retry ${attempts}/${EXTERNAL_LIBRARY_HASH_RETRY_ATTEMPTS}: ${error}`,
        );
      } else {
        this.logger.error(
          `Failed to update path checksums for batch ending at ${lastId} after ${attempts} attempts: ${error}`,
        );
        state.failed += assets.length;
        state.afterId = lastId;
        state.scanned += assets.length;
        delete state.retry;
      }
    }

    await this.systemMetadataRepository.set(SystemMetadataKey.ExternalLibraryPathChecksumBackfill, state);
    this.logger.log(
      `External library path checksum audit progress: ${state.scanned} scanned, ${state.updated} verified, ${state.failed} failed`,
    );
    await this.jobRepository.queue({ name: JobName.LibraryBackfillPathChecksums, data: { delay: 1000 } });

    return JobStatus.Success;
  }
}
