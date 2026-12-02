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
import { wantAgent, WantAgent } from '@kit.AbilityKit';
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
  try {
    const ctx = sendableContextManager.convertToContext(sendableCtx);
    const phAccessHelper = photoAccessHelper.getPhotoAccessHelper(ctx);
    const ownerAlbumIdKey = 'owner_album_id';

    const assetForAlbumfetchColumns: string[] = [
      photoAccessHelper.PhotoKeys.URI,
      photoAccessHelper.PhotoKeys.POSITION,
    ];
    if (deviceInfo.sdkApiVersion >= 22) {
      assetForAlbumfetchColumns.push(ownerAlbumIdKey);
    }
    const specialAlbumLpaths = new Set<string>([
      '/DCIM/Camera',
      '/Pictures/Screenshots',
      '/Pictures/Screenrecords',
    ]);
    let ownerAlbumId: number | null = null;
    if (deviceInfo.sdkApiVersion == 22 && specialAlbumLpaths.has(albumPath)) {
      try {
        ownerAlbumId = await phAccessHelper.getAlbumIdByLpath(albumPath);
      } catch (e) {
        console.error(`getAlbumIdByLpath failed for ${albumPath}`, e);
      }
    }

    let photoFetchResult: photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset> | undefined = undefined;

    if (deviceInfo.sdkApiVersion == 22 && ownerAlbumId !== null) {
      const photoPredicates = new dataSharePredicates.DataSharePredicates();
      photoPredicates.equalTo(ownerAlbumIdKey, ownerAlbumId);
      const photoFetchOptions: photoAccessHelper.FetchOptions = {
        fetchColumns: assetForAlbumfetchColumns,
        predicates: photoPredicates
      };
      photoFetchResult = await phAccessHelper.getAssets(photoFetchOptions);
    } else {
      const fetchColumns: string[] = [
        photoAccessHelper.AlbumKeys.URI,
      ];

      const predicates = new dataSharePredicates.DataSharePredicates();
      const albumId: photoAccessHelper.AlbumKeys = photoAccessHelper.AlbumKeys.URI;
      predicates.equalTo(albumId, albumPath);

      const fetchOptions: photoAccessHelper.FetchOptions = {
        fetchColumns: fetchColumns,
        predicates: predicates
      };

      let fetchResultAlbum: photoAccessHelper.FetchResult<photoAccessHelper.Album> =
        await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.USER, photoAccessHelper.AlbumSubtype.ANY, fetchOptions);
      let album: photoAccessHelper.Album | undefined;
      if (fetchResultAlbum.getCount() != 0) {
        album = await fetchResultAlbum.getFirstObject();
      } else {
        fetchResultAlbum =
          await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SYSTEM, photoAccessHelper.AlbumSubtype.ANY, fetchOptions)
        if(fetchResultAlbum.getCount() != 0) {
          album = await fetchResultAlbum.getFirstObject();
        } else if(deviceInfo.sdkApiVersion >= 23){
          fetchResultAlbum =
            await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SOURCE, photoAccessHelper.AlbumSubtype.ANY, fetchOptions);
          album = await fetchResultAlbum.getFirstObject();
        }

      }

      if (!album) {
        return assetsUri;
      }

      const photoPredicates = new dataSharePredicates.DataSharePredicates();
      const photoFetchOptions: photoAccessHelper.FetchOptions = {
        fetchColumns: assetForAlbumfetchColumns,
        predicates: photoPredicates
      };
      photoFetchResult = await album.getAssets(photoFetchOptions);
    }

    if (!photoFetchResult) {
      return assetsUri;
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
  try {
    const ctx = sendableContextManager.convertToContext(sendableCtx);
    const phAccessHelper = photoAccessHelper.getPhotoAccessHelper(ctx);
    const ownerAlbumIdKey = 'owner_album_id';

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
    ];
    if (deviceInfo.sdkApiVersion >= 22) {
      assetForAlbumfetchColumns.push(ownerAlbumIdKey);
    }
    const specialAlbumLpaths = new Set<string>([
      '/DCIM/Camera',
      '/Pictures/Screenshots',
      '/Pictures/Screenrecords',
    ]);
    let ownerAlbumId: number | null = null;
    if (deviceInfo.sdkApiVersion == 22 && specialAlbumLpaths.has(albumId)) {
      try {
        ownerAlbumId = await phAccessHelper.getAlbumIdByLpath(albumId);
      } catch (e) {
        console.error(`getAlbumIdByLpath failed for ${albumId}`, e);
      }
    }
    let photoFetchResult: photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset> | undefined = undefined;

    const predicatesPhoto: dataSharePredicates.DataSharePredicates = new dataSharePredicates.DataSharePredicates();
    if (updatedTimeCond != undefined) {
      predicatesPhoto.greaterThanOrEqualTo(photoAccessHelper.PhotoKeys.CHANGE_TIME, updatedTimeCond * 1000);
    }
    if (deviceInfo.sdkApiVersion == 22 && ownerAlbumId !== null) {
      predicatesPhoto.equalTo(ownerAlbumIdKey, ownerAlbumId);
      const photoFetchOptions: photoAccessHelper.FetchOptions = {
        fetchColumns: assetForAlbumfetchColumns,
        predicates: predicatesPhoto
      };
      photoFetchResult = await phAccessHelper.getAssets(photoFetchOptions);
    } else {
      const predicatesAlbum: dataSharePredicates.DataSharePredicates = new dataSharePredicates.DataSharePredicates();
      const albumName: photoAccessHelper.AlbumKeys = photoAccessHelper.AlbumKeys.URI;
      const albumUri = albumId;
      predicatesAlbum.equalTo(albumName, albumUri);

      const albumFetchOptions: photoAccessHelper.FetchOptions = {
        fetchColumns: [],
        predicates: predicatesAlbum
      };

      let albumFetchResult: photoAccessHelper.FetchResult<photoAccessHelper.Album> =
        await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.USER, photoAccessHelper.AlbumSubtype.ANY,
          albumFetchOptions);
      if (albumFetchResult.getCount() == 0 || albumFetchResult == undefined) {
        albumFetchResult =
          await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SYSTEM, photoAccessHelper.AlbumSubtype.ANY,
            albumFetchOptions);
      }

      if(deviceInfo.sdkApiVersion >= 23) {
        if(albumFetchResult.getCount()==0 || albumFetchResult == undefined) {
          albumFetchResult =
            await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SOURCE, photoAccessHelper.AlbumSubtype.ANY, albumFetchOptions);
        }
      }



      const album = await albumFetchResult.getFirstObject();
      if (!album) {
        return results;
      }

      const photoFetchOptions: photoAccessHelper.FetchOptions = {
        fetchColumns: assetForAlbumfetchColumns,
        predicates: predicatesPhoto
      };
      photoFetchResult = await album.getAssets(photoFetchOptions);
    }

    if (!photoFetchResult) {
      return results;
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
    if (deviceInfo.sdkApiVersion >= 22) {
      fetchOption.fetchColumns?.push('owner_album_id');
    }

    try {
      const fetchResult = await phAccessHelper.getAssets(fetchOption);
      return await fetchResult.getFirstObject();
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
  private readonly TAG = "NativeSyncApiBase";
  private liveNotificationId: number = -1;
  private lastLiveNotificationUpdatedAt: number = 0;
  private continuousTaskId: number = 0;

  constructor(context: common.Context) {
    super();
    this.ctx = context;
  }

  protected async getCursor(
    volume: string,
    albumId?: string,
    fetchColumns: string[] = [
      photoAccessHelper.PhotoKeys.URI,
      photoAccessHelper.PhotoKeys.DISPLAY_NAME,
      photoAccessHelper.PhotoKeys.DATE_TAKEN,
      photoAccessHelper.PhotoKeys.DATE_ADDED,
      photoAccessHelper.PhotoKeys.DATE_MODIFIED,
      photoAccessHelper.PhotoKeys.PHOTO_TYPE,
      //photoAccessHelper.PhotoKeys.,
      photoAccessHelper.PhotoKeys.WIDTH,
      photoAccessHelper.PhotoKeys.HEIGHT,
      photoAccessHelper.PhotoKeys.DURATION,
      photoAccessHelper.PhotoKeys.ORIENTATION,
      photoAccessHelper.PhotoKeys.FAVORITE
    ],
    extraPredicates?: dataSharePredicates.DataSharePredicates
  ): Promise<photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset> | null> {
    console.error("MessagesImplBase 2 ")
    const phAccessHelper = photoAccessHelper.getPhotoAccessHelper(this.ctx);
    const preds = extraPredicates ?? new dataSharePredicates.DataSharePredicates();
    const resolvedFetchColumns = [...fetchColumns];
    if (deviceInfo.sdkApiVersion >= 22) {
      resolvedFetchColumns.push('owner_album_id');
    }

    const fetchOptions: photoAccessHelper.FetchOptions = {
      fetchColumns: resolvedFetchColumns,
      predicates: preds
      // 视 SDK 可加分页/排序参数
    };

    try {
      const fetchResult = await phAccessHelper.getAssets(fetchOptions);
      return fetchResult;
    } catch (err) {
      console.error(this.TAG + ' getCursor failed:', err);
      return null;
    }
  }

  public override async getAlbums(result: Result<Array<PlatformAlbum>>) {
    console.error("MessagesImplBase 4 ")
    if (this.isUiContext(this.ctx)) {
      let atManager = abilityAccessCtrl.createAtManager();
      atManager.requestPermissionsFromUser(this.ctx, ["ohos.permission.MEDIA_LOCATION","ohos.permission.READ_IMAGEVIDEO","ohos.permission.WRITE_IMAGEVIDEO"]).then((data) => {
        //console.info("data permissions:" + data.permissions);

      }).catch((err: BusinessError) => {
        console.error(`code: ${err.code}, message: ${err.message}`);
      })
    } else {
      console.info("No UI context, skip permission request");
    }
    let albums: PlatformAlbum[] = [];
    //let albumsCount: Map<string, number>;

    let fetchColumns: string[] = [
      photoAccessHelper.AlbumKeys.URI,
      photoAccessHelper.AlbumKeys.ALBUM_NAME,
    ];

    let predicates: dataSharePredicates.DataSharePredicates = new dataSharePredicates.DataSharePredicates();
    //predicates.orderByAsc(photoAccessHelper.AlbumKeys.URI);
    let fetchOptions: photoAccessHelper.FetchOptions = {
      fetchColumns: [photoAccessHelper.AlbumKeys.CHANGE_TIME],
      predicates: predicates
    };
    let phAccessHelper: photoAccessHelper.PhotoAccessHelper;

    //let fetchResult: photoAccessHelper.FetchResult<photoAccessHelper.Album>;

    let assets_user: Array<photoAccessHelper.Album> = [];
    let assets_system: Array<photoAccessHelper.Album> = [];
    let assets_application: Array<photoAccessHelper.Album> = [];
    let assets_count_map: Map<number, number> = new Map();
    let assets_update_map: Map<number, number|undefined> = new Map();

    try {
      phAccessHelper = photoAccessHelper.getPhotoAccessHelper(this.ctx);
      let fetchResult: photoAccessHelper.FetchResult<photoAccessHelper.Album> =
        await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.USER, photoAccessHelper.AlbumSubtype.ANY, fetchOptions);
      let fetchResult_sysytem: photoAccessHelper.FetchResult<photoAccessHelper.Album> =
        await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SYSTEM, photoAccessHelper.AlbumSubtype.ANY, fetchOptions);

      let fetchResult_application: photoAccessHelper.FetchResult<photoAccessHelper.Album>|undefined = undefined;

      if(deviceInfo.sdkApiVersion >= 23) {
        fetchResult_application =
          await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SOURCE, photoAccessHelper.AlbumSubtype.ANY, fetchOptions);
      }


      //let album: photoAccessHelper.Album = await fetchResult.getFirstObject();
      let iter: number = 0;
      // await fetchResult.getFirstObject();
      // await fetchResult_sysytem.getFirstObject();

      while (!fetchResult.isAfterLast()) {
        let asset = await fetchResult.getNextObject()
        assets_user.push(asset);
        //assets_count_map.set(iter, asset.count)

        //assets_update_map.set(iter,asset.changeTime)
        console.info('getAlbums' + asset.albumName);
        iter++;
      }

      if(fetchResult_application) {
        while (!fetchResult_application.isAfterLast()) {
          let asset = await fetchResult_application.getNextObject()
          assets_application.push(asset);
          //assets_count_map.set(iter, asset.count)
          //assets_update_map.set(iter,asset.changeTime)
          console.info('getAlbums' + asset.albumName);
          iter++;
        }
      }



      while (!fetchResult_sysytem.isAfterLast()) {
        let asset = await fetchResult_sysytem.getNextObject()
        assets_system.push(asset);
        //assets_count_map.set(iter, asset.count)
        //assets_update_map.set(iter,asset.changeTime)
        console.info('getAlbums' + asset.albumName);
        iter++;
      }
    } catch (e) {
      console.error('getAlbums', e);
      result.error(new FlutterError('get-albums-failed', 'PhotoAccessHelper', String(e)));
      return;
    }
    let iter: number = 0;
    //let sortedMap = this.sortMapByValue(assets_count_map);
    for (let entry of assets_system) {
      //for (let entry of sortedMap) {
      //let currrent_asset = assets[entry[0]];



      const path = entry.albumUri ?? '';
      let name = entry.albumName ?? '';

      const hasName = name.trim().length > 0;
      if (!hasName) {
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
      const isCloud: boolean = false;
      const assetCount = entry.count ?? 0;

      let album = new PlatformAlbum(path, name, isCloud, assetCount, updatedAt)
      albums.push(album);
    }

    for (let entry of assets_user) {
      //for (let entry of sortedMap) {
      //let currrent_asset = assets[entry[0]];



      //let uri_input: string[] = [currrent_asset.albumUri];




      const path = entry.albumUri ?? '';
      let name = entry.albumName ?? '';
      const updatedAt = entry.changeTime === undefined ? -1 : Math.floor(entry.changeTime / 1000);
      const isCloud: boolean = false;
      const assetCount = entry.count ?? 0;

      let album = new PlatformAlbum(path, name, isCloud, assetCount, updatedAt)
      albums.push(album);
    }

    for (let entry of assets_application) {
      //for (let entry of sortedMap) {
      //let currrent_asset = assets[entry[0]];



      //let uri_input: string[] = [currrent_asset.albumUri];




      const path = entry.albumUri ?? '';
      let name = entry.albumName ?? '';
      const updatedAt = entry.changeTime === undefined ? -1 : Math.floor(entry.changeTime / 1000);
      const isCloud: boolean = false;
      const assetCount = entry.count ?? 0;

      let album = new PlatformAlbum(path, name, isCloud, assetCount, updatedAt)
      albums.push(album);
    }

    if (deviceInfo.sdkApiVersion == 22) {
      const specialAlbumLpaths = [
        '/DCIM/Camera',
        '/Pictures/Screenshots',
        '/Pictures/Screenrecords',
      ];
      for (const lpath of specialAlbumLpaths) {
        let ownerAlbumId: number | null = null;
        try {
          ownerAlbumId = await phAccessHelper.getAlbumIdByLpath(lpath);
        } catch (e) {
          console.error(`getAlbumIdByLpath failed for ${lpath}`, e);
        }
        if (ownerAlbumId === null) {
          continue;
        }
        let assetCount = 0;
        try {
          const predicates = new dataSharePredicates.DataSharePredicates();
          predicates.equalTo('owner_album_id', ownerAlbumId);
          const fetchOptions: photoAccessHelper.FetchOptions = {
            fetchColumns: [
              photoAccessHelper.PhotoKeys.URI,
              'owner_album_id',
            ],
            predicates: predicates
          };
          const fetchResult = await phAccessHelper.getAssets(fetchOptions);
          assetCount = fetchResult.getCount();
        } catch (e) {
          console.error(`getAlbums owner_album_id count failed for ${lpath}`, e);
        }
        const lastSlash = lpath.lastIndexOf('/');
        const name = lastSlash >= 0 && lastSlash + 1 < lpath.length ? lpath.substring(lastSlash + 1) : lpath;
        const extraAlbum = new PlatformAlbum(lpath, name, false, assetCount, -1);
        albums.push(extraAlbum);
      }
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
      result.success([]);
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
      result.success(assetsUri ?? []);
    } catch (e) {
      console.error(`getAssetIdsForAlbum taskpool error for ${albumPath}`, e);
      result.success([]);
    }
  }

  public override async getAssetsCountSince(albumPath: string, timestamp: number, result: Result<number>) {
    console.error("MessagesImplBase 7 ")
    if (!this.ctx) {
      result.success(0);
      return;
    }
    if (this.isUiContext(this.ctx)) {
      await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(this.ctx,
        ["ohos.permission.MEDIA_LOCATION","ohos.permission.READ_IMAGEVIDEO","ohos.permission.WRITE_IMAGEVIDEO"])
        .catch((err: BusinessError) => console.error(`code: ${err.code}, message: ${err.message}`));
    }
    const phAccessHelper = photoAccessHelper.getPhotoAccessHelper(this.ctx);

    let assetsCountfetchColumns: string[] = [
      photoAccessHelper.PhotoKeys.URI,
      photoAccessHelper.PhotoKeys.DATE_ADDED,
      photoAccessHelper.PhotoKeys.POSITION,
      photoAccessHelper.PhotoKeys.DATE_MODIFIED,
    ];
    if (deviceInfo.sdkApiVersion >= 22) {
      assetsCountfetchColumns.push('owner_album_id');
    }
    if (deviceInfo.sdkApiVersion >= 23) {
      assetsCountfetchColumns.push(photoAccessHelper.PhotoKeys.CHANGE_TIME);
    }

    let count: number = 0;
    let fetchResult: photoAccessHelper.FetchResult<photoAccessHelper.PhotoAsset>;
    try {
      let ownerAlbumId: number | null = null;
      const specialAlbumLpaths = new Set<string>([
        '/DCIM/Camera',
        '/Pictures/Screenshots',
        '/Pictures/Screenrecords',
      ]);
      if (deviceInfo.sdkApiVersion == 22 && specialAlbumLpaths.has(albumPath)) {
        try {
          ownerAlbumId = await phAccessHelper.getAlbumIdByLpath(albumPath);
        } catch (e) {
          console.error(`getAlbumIdByLpath failed for ${albumPath}`, e);
        }
      }
      if (deviceInfo.sdkApiVersion == 22 && ownerAlbumId !== null) {
        let predicates: dataSharePredicates.DataSharePredicates = new dataSharePredicates.DataSharePredicates();
        predicates.equalTo('owner_album_id', ownerAlbumId);

        let getAssetsCountetchOptions: photoAccessHelper.FetchOptions = {
          fetchColumns: assetsCountfetchColumns,
          predicates: predicates
        };
        fetchResult = await phAccessHelper.getAssets(getAssetsCountetchOptions);
      } else {
        let albumId: photoAccessHelper.AlbumKeys = photoAccessHelper.AlbumKeys.URI;
        let predicates_album = new dataSharePredicates.DataSharePredicates();
        predicates_album.equalTo(albumId, albumPath);

        let fetchOptions: photoAccessHelper.FetchOptions = {
          fetchColumns: [],
          predicates: predicates_album
        };

        let albumFetchResult: photoAccessHelper.FetchResult<photoAccessHelper.Album> =
          await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.USER, photoAccessHelper.AlbumSubtype.USER_GENERIC,
            fetchOptions);

        if (albumFetchResult.getCount() == 0 || albumFetchResult == undefined) {
          albumFetchResult =
            await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SYSTEM, photoAccessHelper.AlbumSubtype.ANY,
              fetchOptions);
        }

        if(deviceInfo.sdkApiVersion >= 23) {
          if (albumFetchResult.getCount() == 0 || albumFetchResult == undefined) {
            albumFetchResult =
              await phAccessHelper.getAlbums(photoAccessHelper.AlbumType.SOURCE, photoAccessHelper.AlbumSubtype.ANY,
                fetchOptions);
          }
        }

        if (albumFetchResult == undefined || albumFetchResult.getCount() == 0) {
          result.success(0);
          return;
        }

        let album_result = await albumFetchResult.getFirstObject();
        if (album_result == undefined) {
          result.success(0);
          return;
        }
        //console.error('7:albumFetchResult.getFirstObject() success')

        let predicates: dataSharePredicates.DataSharePredicates = new dataSharePredicates.DataSharePredicates();
        if(deviceInfo.sdkApiVersion >= 23) {
          predicates.greaterThanOrEqualTo(photoAccessHelper.PhotoKeys.CHANGE_TIME, timestamp * 1000)
        }

        let getAssetsCountetchOptions: photoAccessHelper.FetchOptions = {
          fetchColumns: assetsCountfetchColumns,
          predicates: predicates
        };

        fetchResult = await album_result.getAssets(getAssetsCountetchOptions);
      }
    } catch (err) {
      console.error(err);
      console.error('getAssetsCountSince undefined')
      result.success(0);
      return;
    }

    if (fetchResult.getCount() == 0) {
      console.error('getAssetsCountSince count:0')
      return result.success(0);
    }

    //await fetchResult!.getFirstObject();
    while (!fetchResult.isAfterLast()) {

      let current_asset = await fetchResult.getNextObject();
      let position = current_asset.get(photoAccessHelper.PhotoKeys.POSITION) as photoAccessHelper.PositionType;
      if(position==photoAccessHelper.PositionType.CLOUD) {
        continue;
      }

      if(deviceInfo.sdkApiVersion < 23) {

        let time_modified = current_asset.get(photoAccessHelper.PhotoKeys.DATE_MODIFIED).valueOf() as number;

        if (time_modified <= timestamp) {
          continue;
        }
      }


      let id = current_asset.get(photoAccessHelper.PhotoKeys.URI).valueOf() as string;
      let res: boolean = false;
      // try {
      //   res = fs.accessSync(id);
      //
      // } catch (err) {
      //   console.error("accessSync failed with error message: " + err.message + ", error code: " + err.code);
      // }

      // if (!res) {
      //   continue;
      // }
      count++;
    }

    return result.success(count);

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
    if (this.liveNotificationId >= 0) {
      BackgroundWorkerLog.info(`Reusing active background transfer notificationId=${this.liveNotificationId}`);
      result.success(this.liveNotificationId);
      return;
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

    try {
      BackgroundWorkerLog.info('Requesting WantAgent for background transfer notification');
      wantAgent.getWantAgent(wantAgentInfo).then((wantAgentObj: WantAgent) => {
        BackgroundWorkerLog.info(`WantAgent created; requesting DATA_TRANSFER long-running task with sdkApiVersion=${deviceInfo.sdkApiVersion}`);
        let list: Array<string> = ["dataTransfer"];
        const failStart = (stage: string, error: Object): void => {
          const businessError = error as BusinessError;
          const message = `${stage}: code=${businessError.code}, message=${businessError.message}, error=${String(error)}`;
          BackgroundWorkerLog.error(message);
          this.liveNotificationId = -1;
          result.error(new FlutterError('BACKGROUND_TRANSFER_FAILED', 'BackgroundTaskError', message));
        };
        if (deviceInfo.sdkApiVersion >= 21) {
          try {
            backgroundTaskManager.startBackgroundRunning(
              this.ctx!,
              list,
              wantAgentObj,
            ).then((res: backgroundTaskManager.ContinuousTaskNotification) => {
              BackgroundWorkerLog.info(`startBackgroundRunning resolved, notificationId=${res.notificationId}`);
              this.liveNotificationId = res.notificationId;
              if (this.liveNotificationId < 0) {
                BackgroundWorkerLog.error(`startBackgroundRunning returned invalid notificationId=${this.liveNotificationId}`);
                this.liveNotificationId = -1;
                result.error(new FlutterError('BACKGROUND_TRANSFER_INVALID_NOTIFICATION', 'BackgroundTaskError', 'Long-running task returned an invalid notification ID'));
                return;
              }
              this.lastLiveNotificationUpdatedAt = 0;
              result.success(this.liveNotificationId);
            }).catch((error: BusinessError) => {
              failStart('startBackgroundRunning Promise rejected', error);
            });
          } catch (error) {
            failStart('startBackgroundRunning threw synchronously', error as Object);
          }
        } else {
          BackgroundWorkerLog.info('Using callback-style startBackgroundRunning API');
          try {
            backgroundTaskManager.startBackgroundRunning(
              this.ctx!,
              backgroundTaskManager.BackgroundMode.DATA_TRANSFER,
              wantAgentObj,
              (err: BusinessError | undefined) => {
                if (err) {
                  failStart('startBackgroundRunning callback failed', err);
                  return;
                }
                this.liveNotificationId = 100;
                this.lastLiveNotificationUpdatedAt = 0;
                BackgroundWorkerLog.info('startBackgroundRunning callback succeeded, notificationId=100');
                result.success(this.liveNotificationId);
              }
            );
          } catch (error) {
            failStart('startBackgroundRunning threw synchronously', error as Object);
          }
        }
      }).catch((err: BusinessError) => {
        const message = `wantAgent.getWantAgent rejected: code=${err.code}, message=${err.message}`;
        BackgroundWorkerLog.error(message);
        this.liveNotificationId = -1;
        result.error(new FlutterError('BACKGROUND_TRANSFER_WANT_AGENT_FAILED', 'BackgroundTaskError', message));
      });
    } catch (e) {
      const err = e as BusinessError;
      const message = `startBackgroundTransfer threw synchronously: code=${err.code}, message=${err.message}`;
      BackgroundWorkerLog.error(message);
      this.liveNotificationId = -1;
      result.error(new FlutterError('BACKGROUND_TRANSFER_FAILED', 'BackgroundTaskError', message));
    }
  }

  /**
   * 更新长时任务进度
   */
  public override async updateBackgroundTransferProgress(progress: number , title: string , fileName: string , result: Result<void>) {
    const targetId = this.liveNotificationId;
    if (targetId < 0) {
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

    try {
      await notificationManager.publish(request);
      BackgroundWorkerLog.info(`Background transfer progress notification published: progress=${integerProgress}, notificationId=${targetId}`);
      result.success();
    } catch (e) {
      const err = e as BusinessError;
      BackgroundWorkerLog.error(`Publishing background transfer progress failed: code=${err.code}, message=${err.message}`);
      console.error(`publish live view fail code=${err.code} msg=${err.message}`);
      result.success();
    }
  }

  /**
   * 停止长时任务
   */
  public override async stopBackgroundTransfer(result: Result<void>) {
    if (!this.ctx) {
      BackgroundWorkerLog.warn('stopBackgroundTransfer: native context is null; clearing local task state');
      this.liveNotificationId = -1;
      this.lastLiveNotificationUpdatedAt = 0;
      this.continuousTaskId = 0;
      result.success();
      return;
    }
    if (!this.isUiContext(this.ctx)) {
      BackgroundWorkerLog.info('stopBackgroundTransfer skipped: current context is not a UIAbility');
      this.liveNotificationId = -1;
      this.lastLiveNotificationUpdatedAt = 0;
      this.continuousTaskId = 0;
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
    BackgroundWorkerLog.info(`stopBackgroundTransfer requested, notificationId=${this.liveNotificationId}`);

    try {
      if (this.liveNotificationId >= 0) {
        await notificationManager.cancel(this.liveNotificationId);
      }
    } catch (cancelErr) {
      const err = cancelErr as BusinessError;
      BackgroundWorkerLog.warn(`Cancelling transfer notification failed: code=${err.code}, message=${err.message}`);
      console.error(`cancel notification fail code=${err.code} msg=${err.message}`);
    }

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
      this.liveNotificationId = -1;
      this.lastLiveNotificationUpdatedAt = 0;
      this.continuousTaskId = 0;
    }
    result.success();
  }

  public override async getAssetsForAlbum(albumId: string, updatedTimeCond: number, result: Result<Array<PlatformAsset>>) {
    console.error("MessagesImplBase 8 ")
    if (!this.ctx) {
      result.success([]);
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
      for (const info of assetInfos ?? []) {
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
      result.success([]);
      return;
    }
    result.success(assetResult);
    return;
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
