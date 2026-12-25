import { common, sendableContextManager } from '@kit.AbilityKit'
import { photoAccessHelper, sendablePhotoAccessHelper } from '@kit.MediaLibraryKit';
import { dataSharePredicates } from '@kit.ArkData';
import { fileUri, hash } from '@kit.CoreFileKit';
import { fileUriService } from '@kit.ScenarioFusionKit';
import abilityAccessCtrl from '@ohos.abilityAccessCtrl';

import { NativeSyncApiOhos, SyncDelta, PlatformAsset, PlatformAlbum, Result, HashResult, CloudIdResult,
  FlutterError, PlatformAssetPlaybackStyle } from './Messages_ohos.g'
import { BusinessError } from '@kit.BasicServicesKit';
import fs from '@ohos.file.fs';
import { uri, taskpool } from '@kit.ArkTS';
import { wantAgent } from '@kit.AbilityKit';
import { notificationManager } from '@kit.NotificationKit';
import lazy { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { BackgroundWorkerLog } from '../../WorkSchedulerExtension/BackgroundWorkerLog';
import { BackupUploadLock } from '../Background/BackgroundEngineLock';

import util from '@ohos.util';
import { vibrator } from '@kit.SensorServiceKit';

interface AssetInfo {
  id: string;
  name: string;
  mediaType: number;
  createdAt: number;
  modifiedAt: number;
  width: number;
  height: number;
  duration: number;
  orientation: number;
  isFavorite: boolean;
  size: number;
  playbackStyle: PlatformAssetPlaybackStyle;
}

interface PhotoSizeInfo {
  id: string;
  size: number;
  modifiedAt: number;
  stillSize: number;
}

interface HashAssetParams {
  uri: string;
  isCloud: boolean;
  cacheDir: string;
}

@Concurrent
async function hashAssetTask(uri: string,
isCloud: boolean,
cacheDir: string): Promise<string> {
  let tmpPath: string | undefined;
  try {
    let path = new fileUri.FileUri(uri).path;
    // if (isCloud) {
    //   const cacheRoot = `${cacheDir}/originalPhoto`;
    //   if (!fs.accessSync(cacheRoot)) {
    //     fs.mkdirSync(cacheRoot);
    //   }
    //   const uuid = util.generateRandomUUID();
    //   const targetDirectoryPath = `${cacheRoot}/${uuid}`;
    //   fs.mkdirSync(targetDirectoryPath);
    //
    //   const inputFilePath = uri.substring(uri.lastIndexOf('/') + 1);
    //   const inputSplits = inputFilePath.split('.');
    //   const outputFileName = inputSplits[0];
    //   const extension = inputSplits.length == 2 ? `.${inputSplits[1]}` : '.jpg';
    //   tmpPath = `${targetDirectoryPath}/${outputFileName}${extension}`;
    //
    //   const dstDirUriLocal = fileUri.getUriFromPath(tmpPath);
    //   const copied = await new Promise<boolean>((resolve) => {
    //     fs.copy(uri, dstDirUriLocal, {}, (err: BusinessError | undefined) => {
    //       if (err) {
    //         console.error(`copy ${uri} failed`, err);
    //         resolve(false);
    //         return;
    //       }
    //       resolve(true);
    //     });
    //   });
    //   if (!copied) {
    //     return '';
    //   }
    //   path = tmpPath;
    // }



    let isAccessible = false;
    try {
      isAccessible = fs.accessSync(path);
    } catch (e) {
      console.error(`hashAssetTask access check failed for ${uri} with path ${path}`, e);
      return '';
    }

    if (!isAccessible) {
      console.error(`hashAssetTask access denied or missing for ${uri} with path ${path}`);
      return '';
    }

    return await new Promise<string>((resolve) => {
      try {
        if (isCloud) {
          resolve('');
        } else {
          hash.hash(path, "sha1", (err: BusinessError, digest: string) => {
            if (err) {
              resolve('');
              return;
            }
            const clean = digest.trim();
            const bytes = new Uint8Array(clean.length / 2);
            for (let i = 0; i < bytes.length; i++) {
              bytes[i] = parseInt(clean.substr(i * 2, 2), 16);
            }
            const helper = new util.Base64Helper();
            resolve(helper.encodeToString(bytes));
          });
        }

      } catch (_) {
        resolve('');
      }
    });
  } catch (e) {
    console.error(`hashAssetTask failed for ${uri}`, e);
    return '';
  } finally {
    if (tmpPath) {
      try {
        if (fs.accessSync(tmpPath)) {
          fs.unlinkSync(tmpPath);
        }
        const dir = tmpPath.substring(0, tmpPath.lastIndexOf('/'));
        if (fs.accessSync(dir)) {
          fs.rmdirSync(dir);
        }
      } catch (_) {
        // best-effort cleanup
      }
    }
  }
}

@Concurrent
async function getAssetIdsForAlbumTask(
  sendableCtx: sendableContextManager.SendableContext,
  albumPath: string
): Promise<string[]> {
  const assetsUri: string[] = [];
  let fetchResultAlbum: photoAccessHelper.FetchResult<photoAccessHelper.Album> | undefined;
  let photoFetchResult: photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset> | undefined;
  try {
    const ctx = sendableContextManager.convertToContext(sendableCtx);
    const phAccessHelper = photoAccessHelper.getPhotoAccessHelper(ctx);
    const assetForAlbumfetchColumns: string[] = [
      photoAccessHelper.PhotoKeys.URI,
      photoAccessHelper.PhotoKeys.POSITION,
      'owner_album_id',
    ];
    const predicates = new dataSharePredicates.DataSharePredicates();
    predicates.equalTo(photoAccessHelper.AlbumKeys.URI, albumPath);
    const fetchOptions: photoAccessHelper.FetchOptions = {
      fetchColumns: [photoAccessHelper.AlbumKeys.URI],
      predicates: predicates
    };
    fetchResultAlbum =
      await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.USER, photoAccessHelper.AlbumSubtype.ANY, fetchOptions);
    if (fetchResultAlbum.getCount() == 0) {
      fetchResultAlbum.close();
      fetchResultAlbum =
        await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SYSTEM, photoAccessHelper.AlbumSubtype.ANY, fetchOptions);
    }
    if (fetchResultAlbum.getCount() == 0) {
      fetchResultAlbum.close();
      fetchResultAlbum =
        await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SOURCE, photoAccessHelper.AlbumSubtype.ANY, fetchOptions);
    }
    if (fetchResultAlbum.getCount() == 0) {
      return assetsUri;
    }
    const album = await fetchResultAlbum.getFirstObject();
    if (!album) {
      throw new Error('Album query returned no album');
    }
    const photoFetchOptions: photoAccessHelper.FetchOptions = {
      fetchColumns: assetForAlbumfetchColumns,
      predicates: new dataSharePredicates.DataSharePredicates()
    };
    photoFetchResult = await album.getAssets(photoFetchOptions);
    if (!photoFetchResult) {
      throw new Error('Failed to query album assets');
    }

    while (!photoFetchResult.isAfterLast()) {
      const currentAsset = await photoFetchResult.getNextObject();
      const position = currentAsset.get(photoAccessHelper.PhotoKeys.POSITION) as photoAccessHelper.PositionType;
      if (position == photoAccessHelper.PositionType.CLOUD) {
        continue;
      }
      assetsUri.push(currentAsset.uri);
    }
  } catch (e) {
    console.error(`getAssetIdsForAlbumTask failed for ${albumPath}`, e);
    throw new Error(String(e));
  } finally {
    photoFetchResult?.close();
    fetchResultAlbum?.close();
  }
  return assetsUri;
}

@Concurrent
async function getAssetsForAlbumTask(
  sendableCtx: sendableContextManager.SendableContext,
  albumId: string,
  updatedTimeCond?: number
): Promise<AssetInfo[]> {
  const results: AssetInfo[] = [];
  let albumFetchResult: photoAccessHelper.FetchResult<photoAccessHelper.Album> | undefined;
  let photoFetchResult: photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset> | undefined;
  try {
    const ctx = sendableContextManager.convertToContext(sendableCtx);
    const phAccessHelper = photoAccessHelper.getPhotoAccessHelper(ctx);
    const assetForAlbumfetchColumns: string[] = [
      photoAccessHelper.PhotoKeys.URI,
      photoAccessHelper.PhotoKeys.DISPLAY_NAME,
      photoAccessHelper.PhotoKeys.DATE_TAKEN,
      photoAccessHelper.PhotoKeys.DATE_ADDED,
      photoAccessHelper.PhotoKeys.DATE_MODIFIED,
      photoAccessHelper.PhotoKeys.PHOTO_TYPE,
      photoAccessHelper.PhotoKeys.SIZE,
      photoAccessHelper.PhotoKeys.WIDTH,
      photoAccessHelper.PhotoKeys.HEIGHT,
      photoAccessHelper.PhotoKeys.DURATION,
      photoAccessHelper.PhotoKeys.ORIENTATION,
      photoAccessHelper.PhotoKeys.FAVORITE,
      photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE,
      photoAccessHelper.PhotoKeys.POSITION,
      'owner_album_id',
    ];

    const predicatesPhoto: dataSharePredicates.DataSharePredicates = new dataSharePredicates.DataSharePredicates();
    if (updatedTimeCond != undefined) {
      predicatesPhoto.greaterThanOrEqualTo(photoAccessHelper.PhotoKeys.CHANGE_TIME, updatedTimeCond * 1000);
    }
    const predicatesAlbum: dataSharePredicates.DataSharePredicates = new dataSharePredicates.DataSharePredicates();
    predicatesAlbum.equalTo(photoAccessHelper.AlbumKeys.URI, albumId);
    const albumFetchOptions: photoAccessHelper.FetchOptions = {
      fetchColumns: [],
      predicates: predicatesAlbum
    };
    albumFetchResult =
      await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.USER, photoAccessHelper.AlbumSubtype.ANY,
        albumFetchOptions);
    if (albumFetchResult.getCount() == 0) {
      albumFetchResult.close();
      albumFetchResult =
        await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SYSTEM, photoAccessHelper.AlbumSubtype.ANY,
          albumFetchOptions);
    }
    if (albumFetchResult.getCount() == 0) {
      albumFetchResult.close();
      albumFetchResult =
        await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SOURCE, photoAccessHelper.AlbumSubtype.ANY, albumFetchOptions);
    }
    if (albumFetchResult.getCount() == 0) {
      return results;
    }
    const album = await albumFetchResult.getFirstObject();
    if (!album) {
      throw new Error('Album query returned no album');
    }
    const photoFetchOptions: photoAccessHelper.FetchOptions = {
      fetchColumns: assetForAlbumfetchColumns,
      predicates: predicatesPhoto
    };
    photoFetchResult = await album.getAssets(photoFetchOptions);
    if (!photoFetchResult) {
      throw new Error('Failed to query album assets');
    }

    while (!photoFetchResult.isAfterLast()) {
      const currentAsset = await photoFetchResult.getNextObject();
      const position = currentAsset.get(photoAccessHelper.PhotoKeys.POSITION) as photoAccessHelper.PositionType;
      if (position == photoAccessHelper.PositionType.CLOUD) {
        continue;
      }

      const id = currentAsset.uri;
      if (!id) {
        continue;
      }

      const mediaType = currentAsset.photoType;
      const name = currentAsset.displayName ?? "";
      const createdAt: number = currentAsset.get(photoAccessHelper.PhotoKeys.DATE_TAKEN).valueOf() as number ??
        currentAsset.get(photoAccessHelper.PhotoKeys.DATE_ADDED) as number;
      const modifiedAt = currentAsset.get(photoAccessHelper.PhotoKeys.DATE_MODIFIED).valueOf() as number;
      const size = currentAsset.get(photoAccessHelper.PhotoKeys.SIZE).valueOf() as number;
      const width = currentAsset.get(photoAccessHelper.PhotoKeys.WIDTH).valueOf() as number;
      const height = currentAsset.get(photoAccessHelper.PhotoKeys.HEIGHT).valueOf() as number;
      const duration = Math.floor(currentAsset.get(photoAccessHelper.PhotoKeys.DURATION).valueOf() as number);
      const orientation = currentAsset.get(photoAccessHelper.PhotoKeys.ORIENTATION).valueOf() as number;
      const isFlipped = orientation === 90 || orientation === 270;
      const normalizedWidth = isFlipped ? height : width;
      const normalizedHeight = isFlipped ? width : height;
      const normalizedOrientation = isFlipped ? 0 : orientation;
      const isFavorite =
        (currentAsset.get(photoAccessHelper.PhotoKeys.FAVORITE).valueOf() as number) > 0 ? true : false;
      let subtype: number | undefined = undefined;
      try {
        subtype = currentAsset.get(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE).valueOf() as number;
      } catch (_) {
        subtype = undefined;
      }
      let playbackStyle = PlatformAssetPlaybackStyle.IMAGE;
      if (mediaType === photoAccessHelper.PhotoType.VIDEO) {
        playbackStyle = PlatformAssetPlaybackStyle.VIDEO;
      } else if (subtype === photoAccessHelper.PhotoSubtype.MOVING_PHOTO) {
        playbackStyle = PlatformAssetPlaybackStyle.LIVE_PHOTO;
      } else if (name.toLowerCase().endsWith('.gif')) {
        playbackStyle = PlatformAssetPlaybackStyle.IMAGE_ANIMATED;
      }

      results.push({
        id: id,
        name: name,
        mediaType: mediaType,
        createdAt: createdAt ?? 0,
        modifiedAt: modifiedAt ?? 0,
        width: normalizedWidth,
        height: normalizedHeight,
        duration: duration ?? 0,
        orientation: normalizedOrientation,
        isFavorite: isFavorite,
        size: size ?? 0,
        playbackStyle: playbackStyle,
      });
    }
  } catch (e) {
    console.error(`getAssetsForAlbumTask failed for ${albumId}`, e);
    throw new Error(String(e));
  } finally {
    photoFetchResult?.close();
    albumFetchResult?.close();
  }
  return results;
}

@Concurrent
async function getPhotoSizesTask(
  sendableCtx: sendableContextManager.SendableContext,
  assetIds: string[],
  stillAssetIds: string[]
): Promise<PhotoSizeInfo[]> {
  const results: PhotoSizeInfo[] = [];
  const stillWanted = new Set<string>(stillAssetIds);
  const helper = photoAccessHelper.getPhotoAccessHelper(sendableContextManager.convertToContext(sendableCtx));
  for (let offset = 0; offset < assetIds.length; offset += 128) {
    const batch = assetIds.slice(offset, offset + 128);
    const wanted = new Set<string>(batch);
    const names: string[] = [];
    let useNames = batch.length > 1;
    for (const uri of batch) {
      try {
        const name = decodeURIComponent(uri.substring(uri.lastIndexOf('/') + 1));
        if (!name) {
          useNames = false;
        }
        names.push(name);
      } catch (_) {
        useNames = false;
      }
    }
    const queries = useNames ? [''] : batch.slice();
    for (const uri of queries) {
      const predicates = new dataSharePredicates.DataSharePredicates();
      if (uri) {
        predicates.equalTo(photoAccessHelper.PhotoKeys.URI, uri);
      } else {
        predicates.in(photoAccessHelper.PhotoKeys.DISPLAY_NAME, names);
      }
      let fetchResult: photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset> | undefined;
      try {
        fetchResult = await helper.getAssets({
          fetchColumns: [photoAccessHelper.PhotoKeys.URI, photoAccessHelper.PhotoKeys.SIZE,
            photoAccessHelper.PhotoKeys.DATE_MODIFIED, photoAccessHelper.PhotoKeys.POSITION,
            photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE, 'owner_album_id'],
          predicates: predicates,
        });
        while (!fetchResult.isAfterLast()) {
          const asset = await fetchResult.getNextObject();
          if (!wanted.has(asset.uri)) {
            continue;
          }
          wanted.delete(asset.uri);
          try {
            if (asset.get(photoAccessHelper.PhotoKeys.POSITION) === photoAccessHelper.PositionType.CLOUD) {
              continue;
            }
            const size = asset.get(photoAccessHelper.PhotoKeys.SIZE).valueOf() as number;
            let stillSize = -1;
            if (stillWanted.has(asset.uri)) {
              stillSize = 0;
              if (asset.get(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE) === photoAccessHelper.PhotoSubtype.MOVING_PHOTO) {
                let file: fs.File | undefined;
                try {
                  file = fs.openSync(asset.uri, fs.OpenMode.READ_ONLY);
                  stillSize = fs.statSync(file.fd).size;
                } catch (_) {
                  stillSize = 0;
                } finally {
                  if (file) {
                    try {
                      fs.closeSync(file);
                    } catch (_) {
                    }
                  }
                }
              }
            }
            results.push({
              id: asset.uri,
              size: size,
              modifiedAt: asset.get(photoAccessHelper.PhotoKeys.DATE_MODIFIED).valueOf() as number,
              stillSize: stillSize,
            });
          } catch (_) {
          }
        }
      } catch (_) {
      } finally {
        fetchResult?.close();
      }
      if (!uri) {
        for (const missingUri of wanted) {
          queries.push(missingUri);
        }
      }
    }
  }
  return results;
}

export class MessagesImplBase extends NativeSyncApiOhos {
  private cancelRequested = false;
  private currentTasks: Array<taskpool.Task> = [];

  private isUiContext(ctx: common.Context | undefined): boolean {
    return !!ctx && (ctx as common.UIAbilityContext).abilityInfo !== undefined;
  }

  /**
   * Query a single PhotoAsset by uri and include position to know whether it's cloud/local.
   */
  private async getAssetByUri(uri: string): Promise<photoAccessHelper.PhotoAsset | null> {
    const phAccessHelper = photoAccessHelper.getPhotoAccessHelper(this.ctx);
    const predicates = new dataSharePredicates.DataSharePredicates();
    predicates.equalTo(photoAccessHelper.PhotoKeys.URI, uri);

    const fetchOption: photoAccessHelper.FetchOptions = {
      fetchColumns: [
        photoAccessHelper.PhotoKeys.URI,
        photoAccessHelper.PhotoKeys.POSITION,
      ],
      predicates: predicates,
    };
    fetchOption.fetchColumns?.push('owner_album_id');

    try {
      const fetchResult = await phAccessHelper.getAssets(fetchOption);
      try {
        return await fetchResult.getFirstObject();
      } finally {
        fetchResult.close();
      }
    } catch (e) {
      console.error(`getAssetByUri failed for ${uri}`, e);
      return null;
    }
  }

  override getTrashedAssets(): Map<string, Array<PlatformAsset>> {
    throw new FlutterError(
      'UNSUPPORTED_OS',
      'This feature is not supported on HarmonyOS.',
      'This feature is not supported on HarmonyOS.'
    );
  };

  override cancelHashing(): void {
    this.cancelRequested = true;
    for (const t of this.currentTasks) {
      try {
        taskpool.cancel(t);
      } catch (_) {
        // ignore cancel errors
      }
    }
    this.currentTasks = [];
  }

  override cancelSync(): void {
    this.cancelHashing();
  }

  override restoreFromTrashById(_mediaId: string, _type: number, result: Result<boolean>): void {
    result.error(
      new FlutterError(
        'UNSUPPORTED_OS',
        'This feature is not supported on HarmonyOS.',
        'This feature is not supported on HarmonyOS.'
      )
    );
  }

  override async hashAssets(assetIds: string[], allowNetworkAccess: boolean, result: Result<Array<HashResult>>) {
    this.cancelRequested = false;
    this.currentTasks = [];
    const executors: Array<Promise<string | undefined>> = [];
    //vibrator.HapticFeedback.EFFECT_HARD

    // await vibrator.startVibration({ type: 'preset', effectId: vibrator.HapticFeedback.EFFECT_HARD },
    //   { id: 0, usage: 'touch' });

    for (const id of assetIds) {
      try {
        const asset = await this.getAssetByUri(id);
        const position = asset?.get(photoAccessHelper.PhotoKeys.POSITION) as photoAccessHelper.PositionType | undefined;
        const isCloud = position === photoAccessHelper.PositionType.CLOUD;
        const task = new taskpool.Task(hashAssetTask, id, isCloud, this.ctx!.cacheDir);
        this.currentTasks.push(task);
        const executor = (taskpool.execute(task, taskpool.Priority.MEDIUM) as Promise<string | undefined>).catch((e: BusinessError | Error) => {
          if (!this.cancelRequested) {
            console.error(`hashAsset taskpool execute error for ${id}`, e);
          }
          return undefined;
        });
        executors.push(executor);
      } catch (e) {
        console.error(`hashAsset setup error for ${id}`, e);
        executors.push(Promise.resolve(undefined));
      }
    }

    const results: HashResult[] = [];
    for (let i = 0; i < assetIds.length; i++) {
      if (this.cancelRequested) {
        break;
      }

      const hr = new HashResult(assetIds[i]);
      hr.setAssetId(assetIds[i]);

      const b64 = (await executors[i]) ?? '';
      hr.setHash(b64.length === 0 ? '' : b64);
      // Always set error field so the list has a fixed length [assetId, error, hash].
      hr.setError(b64.length === 0 ? 'hash_failed' : '');

      results.push(hr);
    }

    result.success(results);
    this.currentTasks = [];
  }

  // public async hashPaths(paths: string[], result: Result<Uint8Array[]>) {
  //   const group = new taskpool.TaskGroup();
  //   this.currentTasks = [];

  //   for (const p of paths) {
  //     let path = new fileUri.FileUri(p).path;
  //     const task = new taskpool.Task(hashFileTask, path);
  //     group.addTask(task);
  //     this.currentTasks.push(task);
  //   }

  //   let hashes: Uint8Array[] = [];
  //   try {
  //     const res = await taskpool.execute(group, taskpool.Priority.HIGH) as Array<Uint8Array | undefined>;
  //     hashes = (res ?? []).map((digest) => digest ?? new Uint8Array());
  //     if (this.cancelRequested) {
  //       result.success([]);
  //       return;
  //     }
  //   } catch (e) {
  //     console.error(`hashPaths taskpool execute error: ${e}`);
  //     hashes = paths.map(() => new Uint8Array());
  //   }

  //   result.success(hashes);
  //   this.currentTasks = [];
  // }

  hexStringToBytes(hex: string): Uint8Array {
    const bytes = new Uint8Array(hex.length / 2);
    for (let i = 0; i < hex.length; i += 2) {
      bytes[i / 2] = parseInt(hex.substring(i, i + 2), 16);
    }
    return bytes;
  }

  override shouldFullSync(): boolean {
    return true
  }

  // No-op for Android 10 and below
  override checkpointSync() {
    // Cannot throw exception as this is called from the Dart side
    // during the full sync process as well
    return;
  }

  override clearSyncCheckpoint() {
    // No-op for Android 10 and below
    return;
  }

  override getMediaChanges(): SyncDelta {
    throw new Error();
  }

  private ctx?: common.Context;
  private liveNotificationId: number = -1;
  private lastLiveNotificationUpdatedAt: number = 0;
  private continuousTaskId: number = -1;

  constructor(context: common.Context) {
    super();
    this.ctx = context;
  }

  public override async getAlbums(result: Result<Array<PlatformAlbum>>) {
    const albums: PlatformAlbum[] = [];
    try {
      if (this.isUiContext(this.ctx)) {
        await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(this.ctx,
          ["ohos.permission.MEDIA_LOCATION", "ohos.permission.READ_IMAGEVIDEO", "ohos.permission.WRITE_IMAGEVIDEO"]);
      }
      const helper = photoAccessHelper.getPhotoAccessHelper(this.ctx);
      const types = [photoAccessHelper.AlbumType.SYSTEM, photoAccessHelper.AlbumType.USER,
        photoAccessHelper.AlbumType.SOURCE];
      for (const type of types) {
        const rows = await helper.getAlbums(type, photoAccessHelper.AlbumSubtype.ANY, {
          fetchColumns: [photoAccessHelper.AlbumKeys.CHANGE_TIME],
          predicates: new dataSharePredicates.DataSharePredicates()
        });
        try {
          while (!rows.isAfterLast()) {
            const entry = await rows.getNextObject();
            let name = entry.albumName ?? '';
            if (type === photoAccessHelper.AlbumType.SYSTEM && !name.trim()) {
              const subtype = entry.albumSubtype;
              switch (subtype) {
                case photoAccessHelper.AlbumSubtype.FAVORITE:
                  name = 'Favorites';
                  break;
                case photoAccessHelper.AlbumSubtype.VIDEO:
                  name = 'Videos';
                  break;
                case photoAccessHelper.AlbumSubtype.IMAGE:
                  name = 'Images';
                  break;
                default:
                  name = '';
                  break;
              }
            }
            const updatedAt = entry.changeTime === undefined ? -1 : Math.floor(entry.changeTime / 1000);
            albums.push(new PlatformAlbum(entry.albumUri ?? '', name, false, entry.count ?? 0, updatedAt));
          }
        } finally {
          rows.close();
        }
      }
    } catch (e) {
      result.error(new FlutterError('get-albums-failed', 'PhotoAccessHelper', String(e)));
      return;
    }

    // Sort albums by id to align with Android ordering expectations.
    albums.sort((a, b) => {
      const aid = a.getId() ?? '';
      const bid = b.getId() ?? '';
      return aid.localeCompare(bid);
    });
    result.success(albums);

    return;
  }

  private sortMapByValue<K, V>(map: Map<K, V>, compareFn?: (a: V, b: V) => number): Map<K, V> {
    console.error("MessagesImplBase 5 ")
    // 转数组并排序，默认升序
    const entries = Array.from(map.entries());
    entries.sort((a, b) => {
      if (compareFn) {
        return compareFn(a[1], b[1]);
      }
      // 默认 V 类型是 number 或可比较类型
      if (a[1] < b[1]) {
        return -1;
      }
      if (a[1] > b[1]) {
        return 1;
      }
      return 0;
    });

    return new Map(entries);
  }

  public override async getAssetIdsForAlbum(albumPath: string, result: Result<Array<string>>) {
    console.error("MessagesImplBase 6 ")
    if (!this.ctx) {
      result.error(new FlutterError('get-asset-ids-failed', 'PhotoAccessHelper', 'Context unavailable'));
      return;
    }
    if (this.isUiContext(this.ctx)) {
      await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(this.ctx,
        ["ohos.permission.MEDIA_LOCATION","ohos.permission.READ_IMAGEVIDEO","ohos.permission.WRITE_IMAGEVIDEO"])
        .catch((err: BusinessError) => console.error(`code: ${err.code}, message: ${err.message}`));
    }
    try {
      const sendableCtx = sendableContextManager.convertFromContext(this.ctx);
      const task = new taskpool.Task(getAssetIdsForAlbumTask, sendableCtx, albumPath);
      const assetsUri = await taskpool.execute(task, taskpool.Priority.MEDIUM) as string[] | undefined;
      if (!assetsUri) {
        throw new Error('Album asset ID query returned no result');
      }
      result.success(assetsUri);
    } catch (e) {
      console.error(`getAssetIdsForAlbum taskpool error for ${albumPath}`, e);
      result.error(new FlutterError('get-asset-ids-failed', 'PhotoAccessHelper', String(e)));
    }
  }

  public override async getAssetsCountSince(albumPath: string, timestamp: number, result: Result<number>) {
    console.error("MessagesImplBase 7 ")
    if (!this.ctx) {
      result.error(new FlutterError('get-assets-count-failed', 'PhotoAccessHelper', 'Context unavailable'));
      return;
    }
    if (this.isUiContext(this.ctx)) {
      await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(this.ctx,
        ["ohos.permission.MEDIA_LOCATION","ohos.permission.READ_IMAGEVIDEO","ohos.permission.WRITE_IMAGEVIDEO"])
        .catch((err: BusinessError) => console.error(`code: ${err.code}, message: ${err.message}`));
    }
    let assetsCountfetchColumns: string[] = [
      photoAccessHelper.PhotoKeys.URI,
      photoAccessHelper.PhotoKeys.DATE_ADDED,
      photoAccessHelper.PhotoKeys.POSITION,
      photoAccessHelper.PhotoKeys.DATE_MODIFIED,
      'owner_album_id',
      photoAccessHelper.PhotoKeys.CHANGE_TIME,
    ];

    let count: number = 0;
    let fetchResult: photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset> | undefined;
    let albumFetchResult: photoAccessHelper.FetchResult<photoAccessHelper.Album> | undefined;
    try {
      const phAccessHelper = photoAccessHelper.getPhotoAccessHelper(this.ctx);
      let albumId: photoAccessHelper.AlbumKeys = photoAccessHelper.AlbumKeys.URI;
      let predicates_album = new dataSharePredicates.DataSharePredicates();
      predicates_album.equalTo(albumId, albumPath);

      let fetchOptions: photoAccessHelper.FetchOptions = {
        fetchColumns: [],
        predicates: predicates_album
      };

      albumFetchResult =
        await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.USER, photoAccessHelper.AlbumSubtype.USER_GENERIC,
          fetchOptions);

      if (albumFetchResult.getCount() == 0) {
        albumFetchResult.close();
        albumFetchResult =
          await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SYSTEM, photoAccessHelper.AlbumSubtype.ANY,
            fetchOptions);
      }

      if (albumFetchResult.getCount() == 0) {
        albumFetchResult.close();
        albumFetchResult =
          await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SOURCE, photoAccessHelper.AlbumSubtype.ANY,
            fetchOptions);
      }

      if (albumFetchResult == undefined) {
        throw new Error('Album query returned no result');
      }
      if (albumFetchResult.getCount() == 0) {
        result.success(0);
        return;
      }

      let album_result = await albumFetchResult.getFirstObject();
      if (album_result == undefined) {
        throw new Error('Album query returned no album');
      }
      //console.error('7:albumFetchResult.getFirstObject() success')

      let predicates: dataSharePredicates.DataSharePredicates = new dataSharePredicates.DataSharePredicates();
      predicates.greaterThanOrEqualTo(photoAccessHelper.PhotoKeys.CHANGE_TIME, timestamp * 1000)

      let getAssetsCountetchOptions: photoAccessHelper.FetchOptions = {
        fetchColumns: assetsCountfetchColumns,
        predicates: predicates
      };

      fetchResult = await album_result.getAssets(getAssetsCountetchOptions);
      while (!fetchResult.isAfterLast()) {
        let current_asset = await fetchResult.getNextObject();
        let position = current_asset.get(photoAccessHelper.PhotoKeys.POSITION) as photoAccessHelper.PositionType;
        if (position == photoAccessHelper.PositionType.CLOUD) {
          continue;
        }
        count++;
      }
      result.success(count);
    } catch (err) {
      console.error('getAssetsCountSince failed', err);
      result.error(new FlutterError('get-assets-count-failed', 'PhotoAccessHelper', String(err)));
    } finally {
      fetchResult?.close();
      albumFetchResult?.close();
    }
  }

  /**
   * 启动长时任务（上传/下载），返回通知 id，供进度更新使用
   */
  public override async startBackgroundTransfer(result: Result<number>) {
    if (!this.ctx) {
      BackgroundWorkerLog.error('startBackgroundTransfer rejected: native context is null');
      result.error(new FlutterError('BACKGROUND_TRANSFER_NO_CONTEXT', 'BackgroundTaskError', 'Native context is null'));
      return;
    }
    BackgroundWorkerLog.info(`startBackgroundTransfer requested, uiAbilityContext=${this.isUiContext(this.ctx)}, existingNotificationId=${this.liveNotificationId}`);
    if (!this.isUiContext(this.ctx)) {
      const message = 'OpenHarmony Stage long-running tasks can only be requested from a UIAbility; WorkSchedulerExtensionAbility context is unsupported';
      BackgroundWorkerLog.error(`startBackgroundTransfer rejected: ${message}`);
      result.error(new FlutterError('BACKGROUND_TASK_UNSUPPORTED_CONTEXT', 'BackgroundTaskError', message));
      return;
    }
    this.transfers = this.transfers.then(async () => {
      this.transferWanted = true;
      try {
        result.success(await this.ensureTransfer());
      } catch (e) {
        const err = e as BusinessError;
        BackgroundWorkerLog.error(`DATA_TRANSFER start failed: code=${err.code}, message=${err.message}`);
        result.error(new FlutterError('BACKGROUND_TRANSFER_FAILED', 'BackgroundTaskError', err.message));
      }
    });
  }

  private transfers: Promise<void> = Promise.resolve();
  private transferWanted: boolean = false;
  private suspended: boolean = false;
  private legacyNotification: boolean = false;

  private cancelled = (event: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
    if (event.id !== this.continuousTaskId) return;
    BackgroundWorkerLog.error(`DATA_TRANSFER cancelled id=${event.id} reason=${event.reason}`);
    if (event.reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL ||
        event.reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL_REMOVE_NOTIFICATION) {
      this.transferWanted = false;
    }
    this.clearTransfer();
  };

  private suspend = (event: backgroundTaskManager.ContinuousTaskSuspendInfo): void => {
    if (event.continuousTaskId !== this.continuousTaskId) return;
    this.suspended = true;
    BackgroundWorkerLog.error(`DATA_TRANSFER suspended id=${event.continuousTaskId} reason=${event.suspendReason}`);
  };

  private active = (event: backgroundTaskManager.ContinuousTaskActiveInfo): void => {
    if (event.id !== this.continuousTaskId) return;
    this.suspended = false;
    BackgroundWorkerLog.info(`DATA_TRANSFER active id=${event.id}`);
  };

  observeTransfer(enable: boolean): void {
    if (deviceInfo.sdkApiVersion < 20) return;
    try {
      if (enable) {
        backgroundTaskManager.on('continuousTaskCancel', this.cancelled);
        backgroundTaskManager.on('continuousTaskSuspend', this.suspend);
        backgroundTaskManager.on('continuousTaskActive', this.active);
      } else {
        backgroundTaskManager.off('continuousTaskCancel', this.cancelled);
        backgroundTaskManager.off('continuousTaskSuspend', this.suspend);
        backgroundTaskManager.off('continuousTaskActive', this.active);
      }
    } catch (e) {
      BackgroundWorkerLog.warn(`DATA_TRANSFER observers enable=${enable}: ${e}`);
    }
  }

  private clearTransfer(): void {
    this.liveNotificationId = -1;
    this.continuousTaskId = -1;
    this.lastLiveNotificationUpdatedAt = 0;
    this.suspended = false;
    this.legacyNotification = false;
  }

  resumeTransfer(): void {
    this.transfers = this.transfers.then(async () => {
      if (!this.transferWanted) return;
      try {
        await this.ensureTransfer();
      } catch (e) {
        BackgroundWorkerLog.error(`DATA_TRANSFER resume failed: ${e}`);
      }
    });
  }

  private async ensureTransfer(): Promise<number> {
    if (deviceInfo.sdkApiVersion >= 20) {
      let tasks: backgroundTaskManager.ContinuousTaskInfo[] = [];
      try {
        tasks = await backgroundTaskManager.getAllContinuousTasks(this.ctx!, true);
      } catch (e) {
        BackgroundWorkerLog.warn(`DATA_TRANSFER query failed: ${e}`);
        if (this.liveNotificationId >= 0) throw e as Error;
      }
      const existing = tasks.find((item: backgroundTaskManager.ContinuousTaskInfo) =>
        item.abilityName === (this.ctx as common.UIAbilityContext).abilityInfo.name &&
        item.backgroundModes.includes('dataTransfer'));
      if (!this.transferWanted) throw new Error('Transfer cancelled by user');
      if (existing) {
        this.liveNotificationId = existing.notificationId;
        this.continuousTaskId = existing.continuousTaskId;
        this.suspended = existing.suspendState;
        if (this.suspended) throw new Error('DATA_TRANSFER suspended by system');
        BackgroundWorkerLog.info(`Reusing DATA_TRANSFER id=${this.continuousTaskId}, notificationId=${this.liveNotificationId}`);
        return this.liveNotificationId;
      }
      this.clearTransfer();
    } else if (this.liveNotificationId >= 0) {
      return this.liveNotificationId;
    }
    const wantAgentInfo: wantAgent.WantAgentInfo = {
      wants: [
        {
          bundleName: 'com.dgh18.immich',
          abilityName: 'EntryAbility',
        },
      ],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 0,
      wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
    };

    const agent = await wantAgent.getWantAgent(wantAgentInfo);
    if (deviceInfo.sdkApiVersion >= 12) {
      const task = await backgroundTaskManager.startBackgroundRunning(this.ctx!, ['dataTransfer'], agent);
      this.continuousTaskId = task.continuousTaskId ?? -1;
      this.liveNotificationId = task.notificationId;
      this.legacyNotification = task.contentType === notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT;
      BackgroundWorkerLog.info(`DATA_TRANSFER started id=${this.continuousTaskId} notificationId=${task.notificationId} contentType=${task.contentType} slot=${task.slotType}`);
      if (task.notificationId < 0) throw new Error('Invalid DATA_TRANSFER notification id');
    } else {
      await backgroundTaskManager.startBackgroundRunning(this.ctx!, backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent);
      this.liveNotificationId = 100;
      this.legacyNotification = true;
    }
    return this.liveNotificationId;
  }

  /**
   * 更新长时任务进度
   */
  public override async updateBackgroundTransferProgress(progress: number , title: string , fileName: string , result: Result<void>) {
    const targetId = this.liveNotificationId;
    if (targetId < 0 || this.suspended) {
      result.success();
      return;
    }
    const now = Date.now();
    if (now - this.lastLiveNotificationUpdatedAt < 1000) {
      result.success();
      return;
    }
    this.lastLiveNotificationUpdatedAt = now;
    const integerProgress = Math.trunc(progress);

    let request: notificationManager.NotificationRequest = {
      id: targetId,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: title,
          text: fileName,
          additionalText: integerProgress.toString(),
        }
      },
      // 构造进度条模板，name字段当前需要固定配置为downloadTemplate
      template: {
        name: 'downloadTemplate',
        data: { title: title, fileName: fileName, progressValue: integerProgress, progressMaxValue: 100, isProgressIndeterminate: false }
      },
      notificationSlotType:notificationManager.SlotType.OTHER_TYPES
    }

    if (!this.legacyNotification) {
      request.content = {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
        systemLiveView: { typeCode: 8, title: title, text: fileName }
      };
      request.notificationSlotType = notificationManager.SlotType.LIVE_VIEW;
    }
    try {
      await notificationManager.publish(request);
      if (!this.legacyNotification) BackgroundWorkerLog.info(`DATA_TRANSFER live progress=${integerProgress} id=${targetId}`);
    } catch (e) {
      const err = e as BusinessError;
      BackgroundWorkerLog.error(`DATA_TRANSFER publish failed id=${targetId} code=${err.code} ${err.message}`);
      if (targetId === this.liveNotificationId && !this.legacyNotification && err.code === 201) {
        this.legacyNotification = true;
      }
    }
    result.success();
  }

  /**
   * 停止长时任务
   */
  public override async stopBackgroundTransfer(result: Result<void>) {
    this.transfers = this.transfers.then(() => this.stopTransfer(result)).catch((e: Error) => {
      BackgroundWorkerLog.error(`DATA_TRANSFER stop failed: ${e}`);
      result.error(e);
    });
  }

  private async stopTransfer(result: Result<void>): Promise<void> {
    if (!this.ctx || !this.isUiContext(this.ctx)) {
      result.success();
      return;
    }

    // Hashing can finish while the foreground engine is still uploading directly.
    let lock: fs.File | undefined;
    let pairingLock: fs.File | undefined;
    try {
      pairingLock = BackupUploadLock.tryLock(this.ctx, 'immich-livephoto-pairing.lock');
      if (!pairingLock) {
        result.success();
        return;
      }
      lock = BackupUploadLock.tryLock(this.ctx);
    } catch (error) {
      if (pairingLock) {
        fs.closeSync(pairingLock);
      }
      result.error(new FlutterError('BACKGROUND_TRANSFER_STOP_FAILED', 'BackgroundTaskError', String(error)));
      return;
    }
    if (!lock) {
      if (pairingLock) {
        fs.closeSync(pairingLock);
      }
      result.success();
      return;
    }
    const wasRequested = this.transferWanted || this.liveNotificationId >= 0;
    this.transferWanted = false;
    if (!wasRequested) {
      fs.closeSync(lock);
      fs.closeSync(pairingLock);
      result.success();
      return;
    }
    BackgroundWorkerLog.info(`stopBackgroundTransfer requested, notificationId=${this.liveNotificationId}`);
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.ctx);
      BackgroundWorkerLog.info('backgroundTaskManager.stopBackgroundRunning completed');
    } catch (e) {
      const err = e as BusinessError;
      BackgroundWorkerLog.warn(`backgroundTaskManager.stopBackgroundRunning failed: code=${err.code}, message=${err.message}`);
      result.error(new FlutterError('BACKGROUND_TRANSFER_STOP_FAILED', 'BackgroundTaskError', err.message));
      return;
    } finally {
      fs.closeSync(lock);
      if (pairingLock) {
        fs.closeSync(pairingLock);
      }
      this.clearTransfer();
    }
    result.success();
  }

  public override async getAssetsForAlbum(albumId: string, updatedTimeCond: number, result: Result<Array<PlatformAsset>>) {
    console.error("MessagesImplBase 8 ")
    if (!this.ctx) {
      result.error(new FlutterError('get-assets-for-album-failed', 'PhotoAccessHelper', 'Context unavailable'));
      return;
    }
    if (this.isUiContext(this.ctx)) {
      let atManager = abilityAccessCtrl.createAtManager();
      await atManager.requestPermissionsFromUser(this.ctx, ["ohos.permission.MEDIA_LOCATION","ohos.permission.READ_IMAGEVIDEO","ohos.permission.WRITE_IMAGEVIDEO"]).then((data) => {
        // console.info("data permissions:" + data.permissions);
        // console.info("data permissions:" + data.authResults);

      }).catch((err: BusinessError) => {
        console.error(`code: ${err.code}, message: ${err.message}`);
      })
    } else {
      console.info("No UI context, skip permission request in getAssetsForAlbum");
    }
    let assetResult: Array<PlatformAsset> = [];
    try {
      const sendableCtx = sendableContextManager.convertFromContext(this.ctx);
      const hasUpdatedTimeCond = updatedTimeCond !== undefined && updatedTimeCond !== null;
      const task = !hasUpdatedTimeCond
        ? new taskpool.Task(getAssetsForAlbumTask, sendableCtx, albumId)
        : new taskpool.Task(getAssetsForAlbumTask, sendableCtx, albumId, updatedTimeCond);
      const assetInfos = await taskpool.execute(task, taskpool.Priority.MEDIUM) as AssetInfo[] | undefined;
      if (!assetInfos) {
        throw new Error('Album asset query returned no result');
      }
      for (const info of assetInfos) {
        const asset: PlatformAsset = new PlatformAsset(
          info.id,
          info.name ?? "",
          info.mediaType,
          info.duration ?? 0,
          info.orientation ?? 0,
          info.isFavorite,
          info.playbackStyle,
          info.createdAt ?? 0,
          info.modifiedAt ?? 0,
          info.width ?? 0,
          info.height ?? 0,
          -1,
          199.9,
          199.9,
        );
        assetResult.push(asset);
      }
    } catch (e) {
      console.error(`getAssetsForAlbum taskpool error for ${albumId}`, e);
      result.error(new FlutterError('get-assets-for-album-failed', 'PhotoAccessHelper', String(e)));
      return;
    }
    result.success(assetResult);
    return;
  }

  public override async getPhotoSizes(assetIds: string[], stillAssetIds: string[], result: Result<Map<string, Array<number>>>) {
    if (!this.ctx) {
      result.error(new FlutterError('get-photo-sizes-failed', 'PhotoAccessHelper', 'Context unavailable'));
      return;
    }
    try {
      const sendableCtx = sendableContextManager.convertFromContext(this.ctx);
      const task = new taskpool.Task(getPhotoSizesTask, sendableCtx, assetIds, stillAssetIds);
      const sizes = await taskpool.execute(task, taskpool.Priority.MEDIUM) as PhotoSizeInfo[];
      const mapped = new Map<string, Array<number>>();
      for (const size of sizes) {
        mapped.set(size.id, [size.size, size.modifiedAt, size.stillSize]);
      }
      result.success(mapped);
    } catch (error) {
      result.error(new FlutterError('get-photo-sizes-failed', 'PhotoAccessHelper', String(error)));
    }
  }

  override getPathFromUri(uri: string, result: Result<string>): void {
    let obj = new fileUri.FileUri(uri);
    let path = obj.path;
    result.success(path);
  }

  override getCloudIdForAssetIds(assetIds: Array<string>, result: Result<Array<CloudIdResult>>): void {
    result.success([]);
  }
}
