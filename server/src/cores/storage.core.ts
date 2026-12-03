import { basename, dirname, extname, join, resolve } from 'node:path';
import { validate as isUuid, v5 as uuidV5 } from 'uuid';
import { StorageAsset } from 'src/database.js';
import {
  AssetFileType,
  AssetPathType,
  ImageFormat,
  PathType,
  PersonPathType,
  RawExtractedFormat,
  StorageFolder,
  UserPathType,
} from 'src/enum.js';
import { AssetRepository } from 'src/repositories/asset.repository.js';
import { ConfigRepository } from 'src/repositories/config.repository.js';
import { CryptoRepository } from 'src/repositories/crypto.repository.js';
import { LoggingRepository } from 'src/repositories/logging.repository.js';
import { MoveRepository } from 'src/repositories/move.repository.js';
import { PersonRepository } from 'src/repositories/person.repository.js';
import { StorageRepository } from 'src/repositories/storage.repository.js';
import { SystemMetadataRepository } from 'src/repositories/system-metadata.repository.js';
import type { VideoInterfaces } from 'src/types.js';
import { getAssetFile } from 'src/utils/asset.util.js';
import { getConfig } from 'src/utils/config.js';
import { mimeTypes } from 'src/utils/mime-types.js';

export interface MoveRequest {
  entityId: string;
  /** a person is owned, so the owner is needed to save the new path */
  ownerId?: string;
  pathType: PathType;
  oldPath: string | null;
  newPath: string;
  timeoutMs?: number;
  resumeExistingTarget?: { id: string; oldPath: string };
  assetInfo?: {
    sizeInBytes: number;
    checksum: Buffer;
  };
}

export type ThumbnailPathEntity = { id: string; ownerId: string };

export type PersonThumbnailPathEntity = { personGroupId: string; ownerId: string };

export type HlsSessionFolder = { ownerId: string; sessionId: string };

export type HlsVariantFolder = { ownerId: string; sessionId: string; variantIndex: number };

export type ImagePathOptions = {
  fileType: AssetFileType;
  format: ImageFormat | RawExtractedFormat;
  isEdited: boolean;
  suffix?: string;
};

let instance: StorageCore | null;

let mediaLocation: string | undefined;

export class StorageCore {
  private constructor(
    private assetRepository: AssetRepository,
    private configRepository: ConfigRepository,
    private cryptoRepository: CryptoRepository,
    private moveRepository: MoveRepository,
    private personRepository: PersonRepository,
    private storageRepository: StorageRepository,
    private systemMetadataRepository: SystemMetadataRepository,
    private logger: LoggingRepository,
  ) {
    this.logger.setContext(StorageCore.name);
  }

  static create(
    assetRepository: AssetRepository,
    configRepository: ConfigRepository,
    cryptoRepository: CryptoRepository,
    moveRepository: MoveRepository,
    personRepository: PersonRepository,
    storageRepository: StorageRepository,
    systemMetadataRepository: SystemMetadataRepository,
    logger: LoggingRepository,
  ) {
    if (!instance) {
      instance = new StorageCore(
        assetRepository,
        configRepository,
        cryptoRepository,
        moveRepository,
        personRepository,
        storageRepository,
        systemMetadataRepository,
        logger,
      );
    }

    return instance;
  }

  static reset() {
    instance = null;
  }

  static getMediaLocation(): string {
    if (mediaLocation === undefined) {
      throw new Error('Media location is not set.');
    }

    return mediaLocation;
  }

  static setMediaLocation(location: string) {
    mediaLocation = location;
  }

  static getFolderLocation(folder: StorageFolder, userId: string) {
    return join(StorageCore.getBaseFolder(folder), userId);
  }

  static getLibraryFolder(user: { storageLabel: string | null; id: string }) {
    return join(StorageCore.getBaseFolder(StorageFolder.Library), user.storageLabel || user.id);
  }

  static getBaseFolder(folder: StorageFolder) {
    return join(StorageCore.getMediaLocation(), folder);
  }

  static getPersonThumbnailPath(person: PersonThumbnailPathEntity) {
    return StorageCore.getNestedPath(StorageFolder.Thumbnails, person.ownerId, `${person.personGroupId}.jpeg`);
  }

  static getImagePath(asset: ThumbnailPathEntity, { fileType, format, isEdited, suffix }: ImagePathOptions) {
    return StorageCore.getNestedPath(
      StorageFolder.Thumbnails,
      asset.ownerId,
      `${asset.id}_${fileType}${isEdited ? '_edited' : ''}${suffix ? `_${suffix}` : ''}.${format}`,
    );
  }

  static getEncodedVideoPath(asset: ThumbnailPathEntity) {
    return StorageCore.getNestedPath(StorageFolder.EncodedVideo, asset.ownerId, `${asset.id}.mp4`);
  }

  static getHlsSessionFolder({ ownerId, sessionId }: HlsSessionFolder) {
    return StorageCore.getNestedPath(StorageFolder.EncodedVideo, ownerId, sessionId);
  }

  static getHlsVariantFolder({ ownerId, sessionId, variantIndex }: HlsVariantFolder) {
    return join(StorageCore.getHlsSessionFolder({ ownerId, sessionId }), variantIndex.toString());
  }

  static getAndroidMotionPath(asset: ThumbnailPathEntity, uuid: string) {
    return StorageCore.getNestedPath(StorageFolder.EncodedVideo, asset.ownerId, `${uuid}-MP.mp4`);
  }

  static isAndroidMotionPath(originalPath: string) {
    return originalPath.startsWith(StorageCore.getBaseFolder(StorageFolder.EncodedVideo));
  }

  static isImmichPath(path: string) {
    const resolvedPath = resolve(path);
    const resolvedAppMediaLocation = StorageCore.getMediaLocation();
    const normalizedPath = resolvedPath.endsWith('/') ? resolvedPath : resolvedPath + '/';
    const normalizedAppMediaLocation = resolvedAppMediaLocation.endsWith('/')
      ? resolvedAppMediaLocation
      : resolvedAppMediaLocation + '/';
    return normalizedPath.startsWith(normalizedAppMediaLocation);
  }

  async moveAssetImage(asset: StorageAsset, fileType: AssetFileType, format: ImageFormat) {
    const { id: entityId, files } = asset;
    const oldPath = getAssetFile(files, fileType, { isEdited: false })?.path;
    const currentFormat = Object.values(ImageFormat).find(
      (candidate) => oldPath && mimeTypes.lookup(oldPath) === mimeTypes.lookup(`image.${candidate}`),
    );
    const options = { fileType, format: currentFormat ?? format, isEdited: false };
    const canonicalPath = StorageCore.getImagePath(asset, options);
    const prefix = `${asset.id}_${fileType}_`;
    const stem = oldPath ? basename(oldPath, extname(oldPath)) : '';
    const suffix = stem.startsWith(prefix) ? stem.slice(prefix.length) : undefined;
    const newPath =
      oldPath && oldPath !== canonicalPath
        ? StorageCore.getImagePath(asset, {
            ...options,
            suffix: suffix && isUuid(suffix) ? suffix : uuidV5(oldPath, uuidV5.URL),
          })
        : canonicalPath;
    return this.moveFile({
      entityId,
      pathType: fileType,
      oldPath: oldPath || null,
      newPath,
    });
  }

  async moveAssetVideo(asset: StorageAsset) {
    const encodedVideoFile = getAssetFile(asset.files, AssetFileType.EncodedVideo, { isEdited: false });
    return this.moveFile({
      entityId: asset.id,
      pathType: AssetPathType.EncodedVideo,
      oldPath: encodedVideoFile?.path || null,
      newPath: StorageCore.getEncodedVideoPath(asset),
    });
  }

  async movePersonFile(person: PersonThumbnailPathEntity & { thumbnailPath: string }, pathType: PersonPathType) {
    const { ownerId, personGroupId, thumbnailPath } = person;
    switch (pathType) {
      case PersonPathType.Face: {
        await this.moveFile({
          entityId: personGroupId,
          ownerId,
          pathType,
          oldPath: thumbnailPath,
          newPath: StorageCore.getPersonThumbnailPath(person),
        });
      }
    }
  }

  async moveFile(request: MoveRequest) {
    const { entityId, ownerId, pathType, oldPath, newPath, assetInfo, timeoutMs, resumeExistingTarget } = request;
    if (!oldPath || oldPath === newPath) {
      return true;
    }

    const abortController = timeoutMs ? new AbortController() : undefined;
    const timeout = abortController
      ? setTimeout(() => {
          const error = new Error(`Move timed out after ${timeoutMs}ms`);
          error.name = 'TimeoutError';
          abortController.abort(error);
        }, timeoutMs)
      : undefined;

    this.ensureFolders(newPath);

    try {
      let move = await this.moveRepository.getByEntity(entityId, pathType);
      if (
        resumeExistingTarget &&
        (!move ||
          move.id !== resumeExistingTarget.id ||
          move.oldPath !== resumeExistingTarget.oldPath ||
          move.newPath !== newPath)
      ) {
        return false;
      }
      if (move) {
        this.logger.log(`Attempting to finish incomplete move: ${move.oldPath} => ${move.newPath}`);
        const oldPathExists = await this.storageRepository.checkFileExists(move.oldPath, undefined, true);
        const newPathExists =
          resumeExistingTarget || !oldPathExists
            ? await this.storageRepository.checkFileExists(move.newPath, undefined, true)
            : false;
        if (resumeExistingTarget && (!newPathExists || (oldPathExists && move.oldPath !== move.newPath))) {
          return false;
        }
        if (
          resumeExistingTarget &&
          oldPath !== move.oldPath &&
          oldPath !== move.newPath &&
          (await this.storageRepository.checkFileExists(oldPath, undefined, true))
        ) {
          return false;
        }
        const newPathCheck = newPathExists ? move.newPath : null;
        const actualPath = resumeExistingTarget ? newPathCheck : oldPathExists ? move.oldPath : newPathCheck;
        if (!actualPath) {
          this.logger.warn('Unable to complete move. File does not exist at either location.');
          return false;
        }

        const fileAtNewLocation = actualPath === move.newPath;
        const completedVersionedImageMove =
          !assetInfo &&
          !resumeExistingTarget &&
          !oldPathExists &&
          move.oldPath === oldPath &&
          move.newPath === newPath &&
          (pathType === AssetFileType.FullSize ||
            pathType === AssetFileType.Preview ||
            pathType === AssetFileType.Thumbnail) &&
          isUuid(basename(newPath, extname(newPath)).split('_').at(-1) ?? '');
        this.logger.log(`Found file at ${fileAtNewLocation ? 'new' : 'old'} location`);

        if (
          fileAtNewLocation &&
          !completedVersionedImageMove &&
          !(await this.verifyNewPathContentsMatchesExpected(
            move.oldPath,
            move.newPath,
            assetInfo,
            abortController?.signal,
          ))
        ) {
          this.logger.fatal(
            `Skipping move as file verification failed, old file is missing and new file is different to what was expected`,
          );
          return false;
        }

        move = await this.moveRepository.update(move.id, { id: move.id, oldPath: actualPath, newPath });
      } else {
        move = await this.moveRepository.create({ entityId, pathType, oldPath, newPath });
      }

      if (pathType === AssetPathType.Original && !assetInfo) {
        this.logger.warn(`Unable to complete move. Missing asset info for ${entityId}`);
        return false;
      }

      if (move.oldPath !== newPath) {
        try {
          this.logger.debug(`Attempting to rename file: ${move.oldPath} => ${newPath}`);
          await this.storageRepository.rename(move.oldPath, newPath);
        } catch (error: any) {
          if (error.code !== 'EXDEV') {
            this.logger.warn(
              `Unable to complete move. Error renaming file with code ${error.code} and message: ${error.message}`,
            );
            return false;
          }
          this.logger.debug(`Unable to rename file. Falling back to copy, verify and delete`);
          try {
            await this.storageRepository.copyFile(move.oldPath, newPath, abortController?.signal);

            if (
              !(await this.verifyNewPathContentsMatchesExpected(
                move.oldPath,
                newPath,
                assetInfo,
                abortController?.signal,
              ))
            ) {
              this.logger.warn(`Skipping move due to file size mismatch`);
              await this.storageRepository.unlink(newPath);
              return false;
            }
          } catch (error) {
            await this.storageRepository.unlink(newPath).catch((unlinkError: Error) => {
              this.logger.warn(`Unable to delete incomplete copied file ${newPath}: ${unlinkError.message}`);
            });
            throw error;
          }

          const { atime, mtime } = await this.storageRepository.stat(move.oldPath);
          await this.storageRepository.utimes(newPath, atime, mtime);

          try {
            await this.storageRepository.unlink(move.oldPath);
          } catch (error: any) {
            this.logger.warn(`Unable to delete old file, it will now no longer be tracked by Immich: ${error.message}`);
          }
        }
      }

      await this.savePath(pathType, entityId, newPath, ownerId);
      await this.moveRepository.delete(move.id);
      return true;
    } finally {
      if (timeout) {
        clearTimeout(timeout);
      }
    }
  }

  private async verifyNewPathContentsMatchesExpected(
    oldPath: string,
    newPath: string,
    assetInfo?: { sizeInBytes: number; checksum: Buffer },
    signal?: AbortSignal,
  ) {
    const newStat = await this.storageRepository.stat(newPath);
    const oldPathSize = assetInfo ? assetInfo.sizeInBytes : (await this.storageRepository.stat(oldPath)).size;
    const newPathSize = newStat.size;
    this.logger.debug(`File size check: ${newPathSize} === ${oldPathSize}`);
    if (newPathSize !== oldPathSize) {
      this.logger.warn(`Unable to complete move. File size mismatch: ${newPathSize} !== ${oldPathSize}`);
      return false;
    }
    const repos = {
      configRepo: this.configRepository,
      metadataRepo: this.systemMetadataRepository,
      logger: this.logger,
    };
    const config = await getConfig(repos, { withCache: true });
    if (assetInfo && config.storageTemplate.hashVerificationEnabled) {
      const { checksum } = assetInfo;
      const newChecksum = await this.cryptoRepository.hashFile(newPath, signal);
      if (!newChecksum.equals(checksum)) {
        this.logger.warn(
          `Unable to complete move. File checksum mismatch: ${newChecksum.toString('base64')} !== ${checksum.toString(
            'base64',
          )}`,
        );
        return false;
      }
      this.logger.debug(`File checksum check: ${newChecksum.toString('base64')} === ${checksum.toString('base64')}`);
    }
    return true;
  }

  ensureFolders(input: string) {
    this.storageRepository.mkdirSync(dirname(input));
  }

  removeEmptyDirs(folder: StorageFolder) {
    return this.storageRepository.removeEmptyDirs(StorageCore.getBaseFolder(folder));
  }

  async getVideoInterfaces(): Promise<VideoInterfaces> {
    const [dri, mali] = await Promise.all([this.getDevices(), this.hasMaliOpenCL()]);
    return { dri, mali };
  }

  private savePath(pathType: PathType, id: string, newPath: string, ownerId?: string) {
    switch (pathType) {
      case AssetPathType.Original: {
        return this.assetRepository.update({ id, originalPath: newPath });
      }

      case AssetFileType.FullSize:
      case AssetFileType.EncodedVideo:
      case AssetFileType.Thumbnail:
      case AssetFileType.Preview:
      case AssetFileType.Sidecar:
      case AssetPathType.EncodedVideo: {
        return this.assetRepository.upsertFile({ assetId: id, type: pathType as AssetFileType, path: newPath });
      }

      case PersonPathType.Face: {
        if (!ownerId) {
          this.logger.warn('Unable to save person path without an owner');
          return;
        }

        return this.personRepository.update({ ownerId, personGroupId: id, thumbnailPath: newPath });
      }

      case UserPathType.Profile: {
        this.logger.warn('Unexpected path type:', pathType);
        return;
      }
    }
  }

  static getNestedFolder(folder: StorageFolder, ownerId: string, filename: string): string {
    return join(StorageCore.getFolderLocation(folder, ownerId), filename.slice(0, 2), filename.slice(2, 4));
  }

  static getNestedPath(folder: StorageFolder, ownerId: string, filename: string): string {
    return join(StorageCore.getNestedFolder(folder, ownerId, filename), filename);
  }

  private async getDevices() {
    try {
      return await this.storageRepository.readdir('/dev/dri');
    } catch {
      this.logger.debug('No devices found in /dev/dri.');
      return [];
    }
  }

  private async hasMaliOpenCL() {
    try {
      const [maliIcdStat, maliDeviceStat] = await Promise.all([
        this.storageRepository.stat('/etc/OpenCL/vendors/mali.icd'),
        this.storageRepository.stat('/dev/mali0'),
      ]);
      return maliIcdStat.isFile() && maliDeviceStat.isCharacterDevice();
    } catch {
      this.logger.debug('OpenCL not available for transcoding, so RKMPP acceleration will use CPU tonemapping');
      return false;
    }
  }
}
