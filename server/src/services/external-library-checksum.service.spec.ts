import { ModuleRef, Reflector } from '@nestjs/core';
import { Test } from '@nestjs/testing';
import { Stats } from 'node:fs';
import {
  ChecksumAlgorithm,
  ImmichWorker,
  JobName,
  JobStatus,
  MetadataKey,
  QueueName,
  SystemMetadataKey,
} from 'src/enum.js';
import { JobRepository } from 'src/repositories/job.repository.js';
import { BASE_SERVICE_DEPENDENCIES } from 'src/services/base.service.js';
import { ExternalLibraryChecksumService } from 'src/services/external-library-checksum.service.js';
import { services } from 'src/services/index.js';
import type { ILibraryChecksumBackfillJob } from 'src/types.js';
import { AssetFactory } from 'test/factories/asset.factory.js';
import { newUuid } from 'test/small.factory.js';
import { ServiceMocks, newTestService } from 'test/utils.js';

describe(ExternalLibraryChecksumService.name, () => {
  let sut: ExternalLibraryChecksumService;
  let mocks: ServiceMocks;
  const repairComplete = {
    complete: true,
    checkedAt: '2026-01-01T00:00:00.000Z',
    candidates: 0,
    selected: 0,
    refresh: 0,
    remaining: 0,
  };

  beforeEach(() => {
    ({ sut, mocks } = newTestService(ExternalLibraryChecksumService));
    mocks.config.getWorker.mockReturnValue(ImmichWorker.Microservices);
    mocks.systemMetadata.get.mockImplementation((key) => {
      if (key === SystemMetadataKey.ExternalLibraryChecksumBackfill) {
        return Promise.resolve({
          startedAt: '2026-01-01T00:00:00.000Z',
          completedAt: '2026-01-01T00:00:00.000Z',
          scanned: 0,
          updated: 0,
          duplicates: 0,
          failed: 0,
        });
      }
      return Promise.resolve(null);
    });
  });

  it('can be created by Nest with the normal service dependencies', async () => {
    const module = await Test.createTestingModule({
      providers: [
        ExternalLibraryChecksumService,
        ...BASE_SERVICE_DEPENDENCIES.map((provide) => ({ provide, useValue: { setContext: vi.fn() } })),
      ],
    }).compile();
    expect(module.get(ExternalLibraryChecksumService)).toBeInstanceOf(ExternalLibraryChecksumService);
    await module.close();
  });

  it('discovers and dispatches both checksum backfill jobs', async () => {
    const reflector = new Reflector();
    const moduleRef = {
      get: (service: { prototype: object }) => {
        if (service === Reflector) {
          return reflector;
        }
        return service === ExternalLibraryChecksumService ? sut : Object.create(service.prototype);
      },
    } as unknown as ModuleRef;
    const jobs = new JobRepository(moduleRef, mocks.config as never, mocks.event as never, mocks.logger as never);
    jobs.setup(services);
    expect(reflector.get(MetadataKey.JobConfig, sut.handleBackfillChecksums).queue).toBe(QueueName.Library);
    expect(reflector.get(MetadataKey.JobConfig, sut.handleBackfillPathChecksums).queue).toBe(QueueName.Library);

    mocks.systemMetadata.get.mockImplementation((key) =>
      Promise.resolve(key === SystemMetadataKey.ExternalLibraryDuplicateRepair ? repairComplete : null),
    );
    mocks.asset.getExternalLibraryPathChecksumBackfillPage.mockResolvedValue([]);
    await expect(jobs.run({ name: JobName.LibraryBackfillChecksums })).resolves.toBe(JobStatus.Skipped);
    await expect(jobs.run({ name: JobName.LibraryBackfillPathChecksums })).resolves.toBe(JobStatus.Success);
    expect(mocks.systemMetadata.set).toHaveBeenCalledWith(
      SystemMetadataKey.ExternalLibraryPathChecksumBackfill,
      expect.objectContaining({ completedAt: expect.any(String) }),
    );
  });

  describe('handleBackfillChecksums', () => {
    const backfillId = '2026-01-01T00:00:00.000Z';

    const mockBackfillState = (overrides: Record<string, unknown> = {}) => {
      mocks.systemMetadata.get.mockImplementation((key) => {
        if (key === SystemMetadataKey.SystemConfig) {
          return Promise.resolve({ library: { useContentHash: true } });
        }

        if (key === SystemMetadataKey.ExternalLibraryChecksumBackfill) {
          return Promise.resolve({
            startedAt: backfillId,
            scanned: 0,
            updated: 0,
            duplicates: 0,
            failed: 0,
            ...overrides,
          });
        }

        return Promise.resolve(null);
      });
    };

    const makeBackfillJob = (
      asset: ReturnType<typeof AssetFactory.create>,
      options: Partial<ILibraryChecksumBackfillJob> = {},
    ): ILibraryChecksumBackfillJob => ({
      backfillId,
      asset: { id: asset.id, ownerId: asset.ownerId, originalPath: asset.originalPath },
      ...options,
    });

    beforeEach(() => {
      mocks.storage.stat.mockResolvedValue({ size: 100, mtime: new Date('2026-01-01') } as Stats);
      mockBackfillState();
    });

    it('should skip after the backfill has completed', async () => {
      mocks.systemMetadata.get.mockImplementation((key) => {
        if (key === SystemMetadataKey.SystemConfig) {
          return Promise.resolve({ library: { useContentHash: true } });
        }

        if (key === SystemMetadataKey.ExternalLibraryChecksumBackfill) {
          return Promise.resolve({
            startedAt: '2026-01-01T00:00:00.000Z',
            completedAt: '2026-01-01T00:00:00.000Z',
            scanned: 0,
            updated: 0,
            duplicates: 0,
            failed: 0,
          });
        }

        return Promise.resolve(null);
      });

      await expect(sut.handleBackfillChecksums()).resolves.toBe(JobStatus.Skipped);

      expect(mocks.asset.getExternalLibraryChecksumBackfillPage).not.toHaveBeenCalled();
    });

    it('should queue one visible job per asset in the next page', async () => {
      const assets = [
        AssetFactory.create({ originalPath: '/data/user1/photo.jpg' }),
        AssetFactory.create({ originalPath: '/data/user1/video.mp4' }),
      ];
      mocks.asset.getExternalLibraryChecksumBackfillPage.mockResolvedValueOnce(assets);

      await expect(sut.handleBackfillChecksums()).resolves.toBe(JobStatus.Success);

      expect(mocks.crypto.hashFile).not.toHaveBeenCalled();
      expect(mocks.job.queueAll).toHaveBeenCalledWith([
        {
          name: JobName.LibraryBackfillChecksums,
          data: {
            backfillId,
            previousId: undefined,
            asset: { id: assets[0].id, ownerId: assets[0].ownerId, originalPath: assets[0].originalPath },
            isLast: false,
          },
        },
        {
          name: JobName.LibraryBackfillChecksums,
          data: {
            backfillId,
            previousId: assets[0].id,
            asset: { id: assets[1].id, ownerId: assets[1].ownerId, originalPath: assets[1].originalPath },
            isLast: true,
          },
        },
      ]);
    });

    it('should recalculate a queued external library checksum and continue after the last job', async () => {
      const checksum = Buffer.from('file checksum');
      const asset = AssetFactory.create({ originalPath: '/data/user1/photo.jpg' });
      mocks.crypto.hashFile.mockResolvedValue(checksum);

      await expect(sut.handleBackfillChecksums(makeBackfillJob(asset, { isLast: true }))).resolves.toBe(
        JobStatus.Success,
      );

      expect(mocks.crypto.hashFile).toHaveBeenCalledWith(asset.originalPath);
      expect(mocks.asset.updateChecksum).toHaveBeenCalledWith(asset.id, checksum, ChecksumAlgorithm.sha1File);
      expect(mocks.systemMetadata.set).toHaveBeenLastCalledWith(
        SystemMetadataKey.ExternalLibraryChecksumBackfill,
        expect.objectContaining({ scanned: 1, updated: 1, duplicates: 0, failed: 0, afterId: asset.id }),
      );
      expect(mocks.job.queue).toHaveBeenCalledWith({
        name: JobName.LibraryBackfillChecksums,
        data: { backfillId, afterId: asset.id },
      });
    });

    it('should defer a queued checksum until its predecessor has completed', async () => {
      const asset = AssetFactory.create({ originalPath: '/data/user1/photo.jpg' });
      const job = makeBackfillJob(asset, { previousId: newUuid() });

      await expect(sut.handleBackfillChecksums(job)).resolves.toBe(JobStatus.Success);

      expect(mocks.crypto.hashFile).not.toHaveBeenCalled();
      expect(mocks.job.queue).toHaveBeenCalledWith({ name: JobName.LibraryBackfillChecksums, data: job });
    });

    it('should skip duplicate external library checksums', async () => {
      const checksum = Buffer.from('file checksum');
      const asset = AssetFactory.create({ originalPath: '/data/user1/photo.jpg' });
      mocks.crypto.hashFile.mockResolvedValue(checksum);
      mocks.asset.updateChecksum.mockRejectedValue({ constraint_name: 'asset_ownerId_libraryId_checksum_idx' });

      await expect(sut.handleBackfillChecksums(makeBackfillJob(asset))).resolves.toBe(JobStatus.Success);

      expect(mocks.systemMetadata.set).toHaveBeenLastCalledWith(
        SystemMetadataKey.ExternalLibraryChecksumBackfill,
        expect.objectContaining({ scanned: 1, updated: 0, duplicates: 1, failed: 0 }),
      );
    });

    it('should skip content checksums that already exist for the owner', async () => {
      const checksum = Buffer.from('file checksum');
      const asset = AssetFactory.create({ originalPath: '/data/user1/photo.jpg' });
      mocks.crypto.hashFile.mockResolvedValue(checksum);
      mocks.asset.getExistingChecksums.mockResolvedValue(new Set([checksum.toString('base64')]));

      await expect(sut.handleBackfillChecksums(makeBackfillJob(asset))).resolves.toBe(JobStatus.Success);

      expect(mocks.asset.getExistingChecksums).toHaveBeenCalledWith(asset.ownerId, [checksum]);
      expect(mocks.asset.updateChecksum).not.toHaveBeenCalled();
      expect(mocks.systemMetadata.set).toHaveBeenLastCalledWith(
        SystemMetadataKey.ExternalLibraryChecksumBackfill,
        expect.objectContaining({ scanned: 1, updated: 0, duplicates: 1, failed: 0, afterId: asset.id }),
      );
    });

    it('should retry a failed checksum and then update it', async () => {
      const checksum = Buffer.from('file checksum');
      const asset = AssetFactory.create({ originalPath: '/data/user1/photo.jpg' });
      mocks.storage.stat
        .mockRejectedValueOnce(new Error('File is still being copied'))
        .mockResolvedValue({ size: 100, mtime: new Date('2026-01-01') } as Stats);
      mocks.crypto.hashFile.mockResolvedValue(checksum);

      await expect(sut.handleBackfillChecksums(makeBackfillJob(asset))).resolves.toBe(JobStatus.Success);

      expect(mocks.crypto.hashFile).toHaveBeenCalledTimes(1);
      expect(mocks.logger.warn).toHaveBeenCalledWith(expect.stringContaining('retry 1/3'));
      expect(mocks.systemMetadata.set).toHaveBeenLastCalledWith(
        SystemMetadataKey.ExternalLibraryChecksumBackfill,
        expect.objectContaining({ scanned: 1, updated: 1, failed: 0, afterId: asset.id }),
      );
    });

    it('should resume retry attempts and advance after the retry limit', async () => {
      const asset = AssetFactory.create({ originalPath: '/data/user1/photo.jpg' });
      mockBackfillState({ retry: { id: asset.id, attempts: 2 } });
      mocks.storage.stat.mockRejectedValue(new Error('File is still being copied'));

      await expect(sut.handleBackfillChecksums(makeBackfillJob(asset))).resolves.toBe(JobStatus.Success);

      expect(mocks.storage.stat).toHaveBeenCalledTimes(1);
      expect(mocks.systemMetadata.set).toHaveBeenLastCalledWith(
        SystemMetadataKey.ExternalLibraryChecksumBackfill,
        expect.objectContaining({ scanned: 1, updated: 0, failed: 1, afterId: asset.id }),
      );
      expect(mocks.systemMetadata.set.mock.lastCall?.[1]).not.toHaveProperty('retry');
    });
  });

  describe('handleBackfillPathChecksums', () => {
    it('should update one batch and queue the next batch', async () => {
      const asset = AssetFactory.create({
        checksumAlgorithm: ChecksumAlgorithm.sha1File,
        isExternal: true,
        libraryId: newUuid(),
      });

      mocks.systemMetadata.get.mockImplementation((key) =>
        Promise.resolve(key === SystemMetadataKey.ExternalLibraryDuplicateRepair ? repairComplete : null),
      );
      mocks.asset.getExternalLibraryPathChecksumBackfillPage.mockResolvedValueOnce([asset]);
      mocks.asset.updateAllExternalToPathHash.mockResolvedValueOnce(1);

      await expect(sut.handleBackfillPathChecksums()).resolves.toBe(JobStatus.Success);

      expect(mocks.asset.updateAllExternalToPathHash).toHaveBeenCalledWith([asset]);
      expect(mocks.systemMetadata.set).toHaveBeenLastCalledWith(
        SystemMetadataKey.ExternalLibraryPathChecksumBackfill,
        expect.objectContaining({ scanned: 1, updated: 1, failed: 0, afterId: asset.id }),
      );
      expect(mocks.job.queue).toHaveBeenCalledWith({ name: JobName.LibraryBackfillPathChecksums });
    });

    it('should count assets left unchanged instead of reporting them as updated', async () => {
      const asset = AssetFactory.create({ originalPath: '/图库/重复.jpg' });
      mocks.systemMetadata.get.mockImplementation((key) =>
        Promise.resolve(key === SystemMetadataKey.ExternalLibraryDuplicateRepair ? repairComplete : null),
      );
      mocks.asset.getExternalLibraryPathChecksumBackfillPage.mockResolvedValueOnce([asset]);
      mocks.asset.updateAllExternalToPathHash.mockResolvedValueOnce(0);

      await expect(sut.handleBackfillPathChecksums()).resolves.toBe(JobStatus.Success);

      expect(mocks.systemMetadata.set).toHaveBeenLastCalledWith(
        SystemMetadataKey.ExternalLibraryPathChecksumBackfill,
        expect.objectContaining({ scanned: 1, updated: 0, failed: 1, afterId: asset.id }),
      );
    });

    it('should retry a failed batch without advancing the checkpoint', async () => {
      const asset = AssetFactory.create({
        checksumAlgorithm: ChecksumAlgorithm.sha1File,
        isExternal: true,
        libraryId: newUuid(),
      });

      mocks.systemMetadata.get.mockImplementation((key) =>
        Promise.resolve(key === SystemMetadataKey.ExternalLibraryDuplicateRepair ? repairComplete : null),
      );
      mocks.asset.getExternalLibraryPathChecksumBackfillPage.mockResolvedValueOnce([asset]);
      mocks.asset.updateAllExternalToPathHash.mockRejectedValue(new Error('Database is busy'));

      await expect(sut.handleBackfillPathChecksums()).resolves.toBe(JobStatus.Success);

      expect(mocks.systemMetadata.set).toHaveBeenLastCalledWith(
        SystemMetadataKey.ExternalLibraryPathChecksumBackfill,
        expect.objectContaining({
          scanned: 0,
          updated: 0,
          failed: 0,
          afterId: undefined,
          retry: { id: asset.id, attempts: 1 },
        }),
      );
    });

    it('should advance past a path checksum batch after the retry limit', async () => {
      const asset = AssetFactory.create({
        checksumAlgorithm: ChecksumAlgorithm.sha1File,
        isExternal: true,
        libraryId: newUuid(),
      });

      mocks.systemMetadata.get.mockImplementation((key) =>
        Promise.resolve(
          key === SystemMetadataKey.ExternalLibraryDuplicateRepair
            ? repairComplete
            : key === SystemMetadataKey.ExternalLibraryPathChecksumBackfill
              ? {
                  startedAt: '2026-01-01T00:00:00.000Z',
                  scanned: 0,
                  updated: 0,
                  failed: 0,
                  retry: { id: asset.id, attempts: 2 },
                }
              : null,
        ),
      );
      mocks.asset.getExternalLibraryPathChecksumBackfillPage.mockResolvedValueOnce([asset]);
      mocks.asset.updateAllExternalToPathHash.mockRejectedValue(new Error('Database is busy'));

      await expect(sut.handleBackfillPathChecksums()).resolves.toBe(JobStatus.Success);

      expect(mocks.systemMetadata.set).toHaveBeenLastCalledWith(
        SystemMetadataKey.ExternalLibraryPathChecksumBackfill,
        expect.objectContaining({ scanned: 1, updated: 0, failed: 1, afterId: asset.id }),
      );
      expect(mocks.systemMetadata.set.mock.lastCall?.[1]).not.toHaveProperty('retry');
    });
  });

  describe('automatic duplicate repair', () => {
    it('defers path conversion until duplicate repair is complete', async () => {
      mocks.systemMetadata.get.mockResolvedValue(null);
      await expect(sut.handleBackfillPathChecksums()).resolves.toBe(JobStatus.Skipped);
      expect(mocks.asset.getExternalLibraryPathChecksumBackfillPage).not.toHaveBeenCalled();
      expect(mocks.job.queue).toHaveBeenCalledWith({
        name: JobName.LibraryRepairDuplicatePaths,
        data: { delay: 300_000 },
      });
      expect(mocks.job.queue).toHaveBeenCalledWith({
        name: JobName.LibraryBackfillPathChecksums,
        data: { delay: 300_000 },
      });
    });

    it('records completed repair and durable date-refresh count', async () => {
      mocks.systemMetadata.get.mockResolvedValue(null);
      mocks.asset.repairExternalDuplicatePaths.mockResolvedValue({
        candidates: 102,
        selected: 102,
        refresh: 7,
        remaining: 0,
      });
      await expect(sut.handleRepairDuplicatePaths()).resolves.toBe(JobStatus.Success);
      expect(mocks.systemMetadata.set).toHaveBeenCalledWith(
        SystemMetadataKey.ExternalLibraryDuplicateRepair,
        expect.objectContaining({ complete: true, candidates: 102, selected: 102, refresh: 7 }),
      );
    });

    it('retries a transient database failure without marking the repair complete', async () => {
      mocks.systemMetadata.get.mockResolvedValue(null);
      mocks.asset.repairExternalDuplicatePaths.mockRejectedValue(new Error('database busy'));
      await expect(sut.handleRepairDuplicatePaths()).resolves.toBe(JobStatus.Failed);
      expect(mocks.systemMetadata.set).not.toHaveBeenCalled();
      expect(mocks.job.queue).toHaveBeenCalledWith({
        name: JobName.LibraryRepairDuplicatePaths,
        data: { delay: 300_000 },
      });
    });
  });
});
