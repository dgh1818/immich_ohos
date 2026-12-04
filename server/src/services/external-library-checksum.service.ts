import { Injectable } from '@nestjs/common';
import { JOBS_LIBRARY_PAGINATION_SIZE } from 'src/constants.js';
import { OnJob } from 'src/decorators.js';
import { ChecksumAlgorithm, JobName, JobStatus, QueueName, SystemMetadataKey } from 'src/enum.js';
import { BaseService } from 'src/services/base.service.js';
import {
  ExternalLibraryChecksumBackfillState,
  ExternalLibraryPathChecksumBackfillState,
  type JobOf,
} from 'src/types.js';
import { isAssetChecksumConstraint } from 'src/utils/database.js';
import {
  EXTERNAL_LIBRARY_IMAGE_HASH_BATCH_SIZE,
  hashExternalFile,
  queueExternalLibraryChecksumBackfill,
} from 'src/utils/external-library-checksum.js';

const EXTERNAL_LIBRARY_HASH_RETRY_ATTEMPTS = 3;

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

  @OnJob({ name: JobName.LibraryBackfillChecksums, queue: QueueName.Library })
  async handleBackfillChecksums(job: JobOf<JobName.LibraryBackfillChecksums> = {}): Promise<JobStatus> {
    const config = await this.getConfig({ withCache: true });
    if (!config.library.useContentHash) {
      return JobStatus.Skipped;
    }

    const currentState = await this.systemMetadataRepository.get(SystemMetadataKey.ExternalLibraryChecksumBackfill);
    if (currentState?.completedAt) {
      return JobStatus.Skipped;
    }

    if (job.backfillId && job.backfillId !== currentState?.startedAt) {
      return JobStatus.Skipped;
    }

    const state: ExternalLibraryChecksumBackfillState = {
      startedAt: currentState?.startedAt ?? new Date().toISOString(),
      scanned: currentState?.scanned ?? 0,
      updated: currentState?.updated ?? 0,
      duplicates: currentState?.duplicates ?? 0,
      failed: currentState?.failed ?? 0,
      afterId: currentState?.afterId,
      retry: currentState?.retry,
    };

    if (job.asset) {
      return this.handleBackfillChecksumAsset(job, state);
    }

    if (job.backfillId && job.afterId !== state.afterId) {
      return JobStatus.Skipped;
    }

    const assets = await this.assetRepository.getExternalLibraryChecksumBackfillPage({
      afterId: state.afterId,
      limit: EXTERNAL_LIBRARY_IMAGE_HASH_BATCH_SIZE,
    });

    if (assets.length === 0) {
      state.completedAt = new Date().toISOString();
      delete state.afterId;
      delete state.retry;
      await this.systemMetadataRepository.set(SystemMetadataKey.ExternalLibraryChecksumBackfill, state);
      this.logger.log(
        `Finished external library checksum backfill: ${state.scanned} scanned, ${state.updated} updated, ${state.duplicates} duplicates, ${state.failed} failed`,
      );
      return JobStatus.Success;
    }

    await this.systemMetadataRepository.set(SystemMetadataKey.ExternalLibraryChecksumBackfill, state);
    await this.jobRepository.queueAll(
      assets.map((asset, index) => ({
        name: JobName.LibraryBackfillChecksums,
        data: {
          backfillId: state.startedAt,
          previousId: index === 0 ? state.afterId : assets[index - 1].id,
          asset: { id: asset.id, ownerId: asset.ownerId, originalPath: asset.originalPath },
          isLast: index === assets.length - 1,
        },
      })),
    );
    this.logger.log(`Queued ${assets.length} external library checksum backfill job(s)`);

    return JobStatus.Success;
  }

  private async handleBackfillChecksumAsset(
    job: NonNullable<JobOf<JobName.LibraryBackfillChecksums>>,
    state: ExternalLibraryChecksumBackfillState,
  ): Promise<JobStatus> {
    const asset = job.asset!;

    if (state.afterId === asset.id || (state.afterId && state.afterId > asset.id)) {
      if (job.isLast) {
        await queueExternalLibraryChecksumBackfill(this.systemMetadataRepository, this.jobRepository);
      }
      return JobStatus.Skipped;
    }

    if (state.afterId !== job.previousId) {
      await this.jobRepository.queue({ name: JobName.LibraryBackfillChecksums, data: job });
      return JobStatus.Success;
    }

    let checksum: Buffer | undefined;
    let failure: unknown;
    let outcome: 'updated' | 'duplicate' | undefined;
    let attempts = state.retry?.id === asset.id ? state.retry.attempts : 0;

    while (!outcome && attempts < EXTERNAL_LIBRARY_HASH_RETRY_ATTEMPTS) {
      checksum = undefined;
      failure = undefined;

      try {
        ({ checksum } = await hashExternalFile(asset.originalPath, this.storageRepository, this.cryptoRepository));
        const existingChecksums = await this.assetRepository.getExistingChecksums(asset.ownerId, [checksum]);
        if (existingChecksums.has(checksum.toString('base64'))) {
          outcome = 'duplicate';
        } else {
          await this.assetRepository.updateChecksum(asset.id, checksum, ChecksumAlgorithm.sha1File);
          outcome = 'updated';
        }
      } catch (error: Error | any) {
        if (checksum && isAssetChecksumConstraint(error)) {
          outcome = 'duplicate';
          break;
        }

        failure = error;
        attempts++;
        if (attempts < EXTERNAL_LIBRARY_HASH_RETRY_ATTEMPTS) {
          state.retry = { id: asset.id, attempts };
          await this.systemMetadataRepository.set(SystemMetadataKey.ExternalLibraryChecksumBackfill, state);
          this.logger.warn(
            `Unable to update checksum for external asset ${asset.id}: ${asset.originalPath}; retry ${attempts}/${EXTERNAL_LIBRARY_HASH_RETRY_ATTEMPTS}: ${failure}`,
          );
        }
      }
    }

    state.scanned++;
    state.afterId = asset.id;
    delete state.retry;

    if (!outcome) {
      state.failed++;
      this.logger.warn(
        `Unable to update checksum for external asset ${asset.id}: ${asset.originalPath}; skipping after ${attempts} attempts: ${failure}`,
      );
    } else if (outcome === 'updated') {
      state.updated++;
    } else {
      state.duplicates++;
      this.logger.warn(
        `Skipping external asset ${asset.id}: ${asset.originalPath}: checksum ${checksum!.toString(
          'base64',
        )} already exists for this owner`,
      );
    }

    await this.systemMetadataRepository.set(SystemMetadataKey.ExternalLibraryChecksumBackfill, state);
    this.logger.log(
      `External library checksum backfill progress: ${state.scanned} scanned, ${state.updated} updated, ${state.duplicates} duplicates, ${state.failed} failed`,
    );

    if (job.isLast) {
      await this.jobRepository.queue({
        name: JobName.LibraryBackfillChecksums,
        data: { backfillId: state.startedAt, afterId: state.afterId },
      });
    }

    return JobStatus.Success;
  }

  @OnJob({ name: JobName.LibraryBackfillPathChecksums, queue: QueueName.Library })
  async handleBackfillPathChecksums(): Promise<JobStatus> {
    const config = await this.getConfig({ withCache: true });
    if (config.library.useContentHash) {
      return JobStatus.Skipped;
    }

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
      afterId: currentState?.afterId,
      retry: currentState?.retry,
    };

    const assets = await this.assetRepository.getExternalLibraryPathChecksumBackfillPage({
      afterId: state.afterId,
      limit: JOBS_LIBRARY_PAGINATION_SIZE,
    });

    if (assets.length === 0) {
      state.completedAt = new Date().toISOString();
      delete state.afterId;
      delete state.retry;
      await this.systemMetadataRepository.set(SystemMetadataKey.ExternalLibraryPathChecksumBackfill, state);
      this.logger.log(
        `Finished external library path checksum backfill: ${state.scanned} scanned, ${state.updated} updated, ${state.failed} failed`,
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
      `External library path checksum backfill progress: ${state.scanned} scanned, ${state.updated} updated, ${state.failed} failed`,
    );
    await this.jobRepository.queue({ name: JobName.LibraryBackfillPathChecksums });

    return JobStatus.Success;
  }
}
