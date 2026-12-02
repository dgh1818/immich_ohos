import { Stats } from 'node:fs';
import { defaults } from 'src/dtos/config.dto.js';
import { AssetPathType, JobStatus, SystemMetadataKey } from 'src/enum.js';
import { StorageTemplateService } from 'src/services/storage-template.service.js';
import { AssetFactory } from 'test/factories/asset.factory.js';
import { UserFactory } from 'test/factories/user.factory.js';
import { getForStorageTemplate } from 'test/mappers.js';
import { ServiceMocks, newTestService } from 'test/utils.js';

describe('Storage template recovery', () => {
  let sut: StorageTemplateService;
  let mocks: ServiceMocks;

  beforeEach(() => {
    ({ sut, mocks } = newTestService(StorageTemplateService));
    mocks.systemMetadata.get.mockResolvedValue({ storageTemplate: { enabled: true } });
    const config = structuredClone(defaults);
    config.storageTemplate.template = '{{y}}/{{y}}-{{MM}}-{{dd}}/{{filename}}';
    sut.onConfigInit({ newConfig: config });
  });

  const prepareRecovery = (updated = false) => {
    const user = UserFactory.create();
    const asset = AssetFactory.from({ fileCreatedAt: new Date('2022-06-19T12:00:00.000Z') })
      .owner(user)
      .exif({ fileSizeInByte: 5000 })
      .build();
    const newPath = `/data/library/${user.id}/2022/2022-06-19/${asset.originalFileName}`;
    const move = {
      id: '123',
      entityId: asset.id,
      pathType: AssetPathType.Original,
      oldPath: updated ? newPath : asset.originalPath,
      newPath,
    };
    mocks.user.get.mockResolvedValue(user);
    mocks.assetJob.getForStorageTemplateJob.mockResolvedValue(getForStorageTemplate(asset));
    return { asset, newPath, move };
  };

  const expectNoFileChanges = () => {
    expect(mocks.storage.rename).not.toHaveBeenCalled();
    expect(mocks.storage.copyFile).not.toHaveBeenCalled();
    expect(mocks.storage.unlink).not.toHaveBeenCalled();
    expect(mocks.storage.stat).not.toHaveBeenCalled();
    expect(mocks.asset.update).not.toHaveBeenCalled();
    expect(mocks.move.delete).not.toHaveBeenCalled();
  };

  it('records a failure when the template path cannot be resolved', async () => {
    const { asset } = prepareRecovery();
    sut.onConfigInit({ newConfig: defaults });
    mocks.album.getByAssetId.mockRejectedValue(new Error('Album lookup failed'));

    await expect(sut.handleMigrationSingle({ id: asset.id })).resolves.toBe(JobStatus.Failed);
    expect(mocks.storage.rename).not.toHaveBeenCalled();
    expect(mocks.systemMetadata.set).toHaveBeenCalledWith(
      SystemMetadataKey.StorageTemplateMigration,
      expect.objectContaining({
        failures: [
          expect.objectContaining({ assetId: asset.id, stage: 'resolve-template', reason: 'Album lookup failed' }),
        ],
      }),
    );
  });

  it.each([false, true])('keeps the resumed target (record updated: %s)', async (updated) => {
    const { asset, newPath, move } = prepareRecovery(updated);
    mocks.storage.checkFileExists.mockImplementation(async (path) => path === newPath);
    mocks.storage.stat.mockImplementation(async (path) => {
      if (path === asset.originalPath) {
        throw Object.assign(new Error('File not found'), { code: 'ENOENT' });
      }
      return { size: 5000 } as Stats;
    });
    mocks.crypto.hashFile.mockResolvedValue(asset.checksum);
    mocks.move.getByEntity.mockResolvedValue(move);
    mocks.move.update.mockResolvedValue({ ...move, oldPath: newPath });

    await expect(sut.handleMigrationSingle({ id: asset.id })).resolves.toBe(JobStatus.Success);
    expect(mocks.crypto.hashFile).toHaveBeenCalledWith(newPath, expect.any(AbortSignal));
    expect(mocks.storage.rename).not.toHaveBeenCalled();
    expect(mocks.asset.update).toHaveBeenCalledWith({ id: asset.id, originalPath: newPath });
    expect(mocks.move.delete).toHaveBeenCalledWith(move.id);
  });

  it('does not overwrite the target if the old path reappears during recovery', async () => {
    const { asset, newPath, move } = prepareRecovery();
    let oldPathChecks = 0;
    mocks.move.getByEntity.mockResolvedValue(move);
    mocks.storage.checkFileExists.mockImplementation(async (path) => {
      return path === asset.originalPath ? ++oldPathChecks > 1 : path === newPath;
    });

    await expect(sut.handleMigrationSingle({ id: asset.id })).resolves.toBe(JobStatus.Failed);
    expectNoFileChanges();
  });

  it('retains both paths if the original reappears after the move record was updated', async () => {
    const { asset, newPath, move } = prepareRecovery(true);
    mocks.storage.checkFileExists.mockImplementation(async (path) => path === newPath || path === asset.originalPath);
    mocks.move.getByEntity.mockResolvedValue(move);

    await expect(sut.handleMigrationSingle({ id: asset.id })).resolves.toBe(JobStatus.Failed);
    expectNoFileChanges();
  });

  it.each(['disappears', 'changes'])('retains the target if its move record %s during recovery', async (change) => {
    const { asset, newPath, move } = prepareRecovery();
    mocks.storage.checkFileExists.mockImplementation(async (path) => path === newPath);
    mocks.move.getByEntity
      .mockResolvedValueOnce(move)
      .mockResolvedValueOnce(change === 'changes' ? { ...move, id: '456' } : undefined);

    await expect(sut.handleMigrationSingle({ id: asset.id })).resolves.toBe(JobStatus.Failed);
    expectNoFileChanges();
  });

  it('resumes from the old path without accessing an obsolete target', async () => {
    const { asset, newPath, move } = prepareRecovery();
    const oldMove = { ...move, newPath: '/data/old-target/photo.jpg' };
    mocks.move.getByEntity.mockResolvedValue(oldMove);
    mocks.move.update.mockResolvedValue({ ...oldMove, newPath });
    mocks.storage.checkFileExists.mockImplementation(async (path) => {
      if (path === oldMove.newPath) {
        throw Object.assign(new Error('Permission denied'), { code: 'EACCES' });
      }
      return path === asset.originalPath;
    });

    await expect(sut.handleMigrationSingle({ id: asset.id })).resolves.toBe(JobStatus.Success);
    expect(mocks.storage.checkFileExists).not.toHaveBeenCalledWith(oldMove.newPath, undefined, true);
    expect(mocks.storage.rename).toHaveBeenCalledWith(asset.originalPath, newPath);
    expect(mocks.asset.update).toHaveBeenCalledWith({ id: asset.id, originalPath: newPath });
  });

  it('retains the move record when the old path cannot be accessed', async () => {
    const { asset, move } = prepareRecovery();
    mocks.move.getByEntity.mockResolvedValue(move);
    mocks.storage.checkFileExists.mockImplementation(async (path, _mode, strict) => {
      if (path === asset.originalPath) {
        expect(strict).toBe(true);
        throw Object.assign(new Error('Permission denied'), { code: 'EACCES' });
      }
      return false;
    });

    await expect(sut.handleMigrationSingle({ id: asset.id })).resolves.toBe(JobStatus.Failed);
    expect(mocks.storage.rename).not.toHaveBeenCalled();
    expect(mocks.asset.update).not.toHaveBeenCalled();
    expect(mocks.move.delete).not.toHaveBeenCalled();
    expect(mocks.systemMetadata.set).toHaveBeenCalledWith(
      SystemMetadataKey.StorageTemplateMigration,
      expect.objectContaining({ failures: [expect.objectContaining({ reason: 'Permission denied' })] }),
    );
  });
});
