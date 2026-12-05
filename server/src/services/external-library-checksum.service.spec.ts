import { getQueueToken } from '@nestjs/bullmq';
import { ModuleRef, Reflector } from '@nestjs/core';
import { Test } from '@nestjs/testing';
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
    mocks.database.withLock.mockImplementation(async (_lock, callback) => callback());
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

  it('discards old content-hash jobs without reading media', async () => {
    await expect(sut.handleBackfillChecksums()).resolves.toBe(JobStatus.Skipped);
    expect(mocks.crypto.hashFile).not.toHaveBeenCalled();
    expect(mocks.storage.stat).not.toHaveBeenCalled();
  });

  it('submits path audit and duplicate repair retries with their delays', async () => {
    const reflector = new Reflector();
    const queue = { add: vi.fn().mockResolvedValue(undefined), addBulk: vi.fn().mockResolvedValue(undefined) };
    const moduleRef = {
      get: (service: string | { prototype: object }) => {
        if (service === Reflector) {
          return reflector;
        }
        if (service === getQueueToken(QueueName.Library)) {
          return queue;
        }
        return service === ExternalLibraryChecksumService
          ? sut
          : Object.create((service as { prototype: object }).prototype);
      },
    } as unknown as ModuleRef;
    const jobs = new JobRepository(moduleRef, mocks.config as never, mocks.event as never, mocks.logger as never);
    jobs.setup(services);

    await jobs.queue({ name: JobName.LibraryBackfillPathChecksums, data: { delay: 1000 } });
    await jobs.queue({ name: JobName.LibraryRepairDuplicatePaths, data: { delay: 300_000 } });

    expect(queue.add).toHaveBeenCalledWith(JobName.LibraryBackfillPathChecksums, { delay: 1000 }, { delay: 1000 });
    expect(queue.add).toHaveBeenCalledWith(JobName.LibraryRepairDuplicatePaths, { delay: 300_000 }, { delay: 300_000 });
    expect(queue.addBulk).not.toHaveBeenCalled();
  });

  describe('handleBackfillPathChecksums', () => {
    it('retries a pass with unresolved path checksum conflicts instead of marking it complete', async () => {
      mocks.systemMetadata.get.mockImplementation((key) =>
        Promise.resolve(
          key === SystemMetadataKey.ExternalLibraryDuplicateRepair
            ? repairComplete
            : key === SystemMetadataKey.ExternalLibraryPathChecksumBackfill
              ? { startedAt: '2026-01-01T00:00:00Z', scanned: 100, updated: 99, failed: 1 }
              : null,
        ),
      );
      mocks.asset.getExternalLibraryPathChecksumBackfillPage.mockResolvedValueOnce([]);

      await expect(sut.handleBackfillPathChecksums()).resolves.toBe(JobStatus.Success);
      expect(mocks.systemMetadata.set).toHaveBeenCalledWith(
        SystemMetadataKey.ExternalLibraryPathChecksumBackfill,
        expect.objectContaining({ retryCycle: 1, lastFailureCount: 1, scanned: 0, updated: 0, failed: 0 }),
      );
      expect(mocks.job.queue).toHaveBeenCalledWith({
        name: JobName.LibraryBackfillPathChecksums,
        data: { delay: 300_000 },
      });
    });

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
      expect(mocks.job.queue).toHaveBeenCalledWith({
        name: JobName.LibraryBackfillPathChecksums,
        data: { delay: 1000 },
      });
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
