// ignore_for_file: avoid_slow_async_io

import 'dart:async';
import 'dart:io';

import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/platform/native_sync_api_ohos.g.dart';
import 'package:immich_mobile/services/ohos_live_photo_upload.dart';
import 'package:logging/logging.dart';
import 'package:photo_manager/photo_manager.dart';

class StorageRepository {
  static const motionTimeout = Duration(seconds: 20);
  final log = Logger('StorageRepository');
  final NativeSyncApiOhos _nativeSyncApi;

  StorageRepository({NativeSyncApiOhos? nativeSyncApi}) : _nativeSyncApi = nativeSyncApi ?? NativeSyncApiOhos();

  Future<File?> getFileForAsset(String assetId) async {
    File? file;
    final log = Logger('StorageRepository');

    try {
      if (Platform.isOhos) {
        final path = await _nativeSyncApi.getPathFromUri(assetId);
        if (path.isEmpty) {
          log.warning("Cannot resolve path for OHOS asset $assetId");
          return null;
        }
        file = File(path);
      } else {
        final entity = await AssetEntity.fromId(assetId);
        file = await entity?.originFile;
      }

      if (file == null) {
        log.warning("Cannot get file for asset $assetId");
        return null;
      }

      // On OHOS the path is only accessible from ArkTS (media library virtual
      // path), so Dart's dart:io File cannot check existence. The native side
      // validates the file via fs.statSync() before uploading.
      if (!Platform.isOhos) {
        final exists = await file.exists();
        if (!exists) {
          log.warning("File for asset $assetId does not exist");
          return null;
        }
      }
    } catch (error, stackTrace) {
      log.warning("Error getting file for asset $assetId", error, stackTrace);
    }
    return file;
  }

  Future<File?> getMotionFileForAsset(LocalAsset asset) async {
    File? file;
    final log = Logger('StorageRepository');

    try {
      final entity = await getAssetEntityForAsset(asset);
      if (entity == null) {
        return null;
      }
      file = CurrentPlatform.isOhos ? await loadOhosMotionFile(entity) : await entity.originFileWithSubtype;
      if (file == null) {
        log.warning(
          "Cannot get motion file for asset ${asset.id}, name: ${asset.name}, created on: ${asset.createdAt}",
        );
        return null;
      }

      final exists = await file.exists();
      if (!exists) {
        log.warning("Motion file for asset ${asset.id} does not exist");
        return null;
      }
    } catch (error, stackTrace) {
      log.warning(
        "Error getting motion file for asset ${asset.id}, name: ${asset.name}, created on: ${asset.createdAt}",
        error,
        stackTrace,
      );
    }
    return file;
  }

  Future<AssetEntity?> getAssetEntityForAsset(LocalAsset asset) async {
    final log = Logger('StorageRepository');

    AssetEntity? entity;

    try {
      entity = await AssetEntity.fromId(asset.id);
      if (entity == null) {
        log.warning(
          "Cannot get AssetEntity for asset ${asset.id}, name: ${asset.name}, created on: ${asset.createdAt}",
        );
      }
    } catch (error, stackTrace) {
      log.warning(
        "Error getting AssetEntity for asset ${asset.id}, name: ${asset.name}, created on: ${asset.createdAt}",
        error,
        stackTrace,
      );
    }
    return entity;
  }

  Future<bool> isAssetAvailableLocally(String assetId) async {
    try {
      final entity = await AssetEntity.fromId(assetId);
      if (entity == null) {
        log.warning("Cannot get AssetEntity for asset $assetId");
        return false;
      }

      return await entity.isLocallyAvailable(isOrigin: true);
    } catch (error, stackTrace) {
      log.warning("Error checking if asset is locally available $assetId", error, stackTrace);
      return false;
    }
  }

  Future<File?> loadFileFromCloud(String assetId, {PMProgressHandler? progressHandler}) async {
    try {
      final entity = await AssetEntity.fromId(assetId);
      if (entity == null) {
        log.warning("Cannot get AssetEntity for asset $assetId");
        return null;
      }

      return await entity.loadFile(progressHandler: progressHandler);
    } catch (error, stackTrace) {
      log.warning("Error loading file from cloud for asset $assetId", error, stackTrace);
      return null;
    }
  }

  Future<File?> loadMotionFileFromCloud(String assetId, {PMProgressHandler? progressHandler}) async {
    try {
      final entity = await AssetEntity.fromId(assetId);
      if (entity == null) {
        log.warning("Cannot get AssetEntity for asset $assetId");
        return null;
      }

      return await entity.loadFile(withSubtype: true, progressHandler: progressHandler);
    } catch (error, stackTrace) {
      log.warning("Error loading motion file from cloud for asset $assetId", error, stackTrace);
      return null;
    }
  }

  Future<File?> loadOhosMotionFile(
    AssetEntity entity, {
    Future<void>? abortTrigger,
    void Function(String)? onStage,
  }) async {
    if (!entity.isLivePhoto) {
      return null;
    }
    final token = PMCancelToken();
    log.info('OHOS motion extraction started [${entity.id}]');
    final result = Completer<File?>();
    void cancel({bool timedOut = false}) {
      if (result.isCompleted) {
        return;
      }
      if (timedOut) {
        result.completeError(TimeoutException('OHOS motion extraction', motionTimeout * 2));
      } else {
        log.info('OHOS motion extraction cancelled [${entity.id}]');
        result.complete(null);
      }
      // Do not let an unresponsive platform channel block the upload worker.
      unawaited(
        token.cancelRequest().catchError((Object error) {
          log.warning('Failed to cancel motion extraction for ${entity.id}', error);
        }),
      );
    }

    String stage = 'requestMovingPhoto';
    final progress = Platform.operatingSystem == 'ohos'
        ? PMProgressHandler(
            onMotionStage: (reason, code) {
              if (result.isCompleted) {
                return;
              }
              if (reason == 'export') {
                stage = 'requestContent ($stage)';
              } else if (reason == 'high' || reason == 'fast') {
                stage = reason == 'high' ? 'HIGH_QUALITY_MODE' : 'FAST_MODE';
              } else {
                final next = reason.startsWith('high_') ? 'HIGH_QUALITY_MODE' : 'FAST_MODE';
                log.severe('OHOS motion $stage -> $next ($reason), code=$code [${entity.id}]');
                stage = next;
              }
              onStage?.call(reason);
            },
          )
        : null;
    final abort = abortTrigger?.asStream().listen((_) => cancel());
    // The native gallery gives each mode 20s. Bound a stalled channel across both attempts.
    final deadline = Timer(motionTimeout * 2, () => cancel(timedOut: true));
    try {
      final request = entity.loadFile(withSubtype: true, cancelToken: token, progressHandler: progress);
      unawaited(
        request.then<void>(
          (file) {
            if (!result.isCompleted) {
              result.complete(file);
            } else if (file != null) {
              unawaited(deleteOhosUploadCache(file));
            }
          },
          onError: (Object error, StackTrace stack) {
            if (!result.isCompleted) {
              result.completeError(error, stack);
            }
          },
        ),
      );
      final file = await result.future;
      if (file != null) {
        log.info('OHOS motion extraction returned a file [${entity.id}]');
      }
      if (file != null && !await file.exists()) {
        throw FileSystemException('Motion video not found', file.path);
      }
      return file;
    } catch (error, stack) {
      log.severe('OHOS motion extraction failed during $stage [${entity.id}]', error, stack);
      rethrow;
    } finally {
      progress?.dispose();
      deadline.cancel();
      unawaited(abort?.cancel());
    }
  }

  Future<void> clearCache() async {
    final log = Logger('StorageRepository');

    try {
      await PhotoManager.clearFileCache();
    } catch (error, stackTrace) {
      log.warning("Error clearing cache", error, stackTrace);
    }

    if (!CurrentPlatform.isIOS) {
      return;
    }

    try {
      if (await Directory.systemTemp.exists()) {
        await Directory.systemTemp.delete(recursive: true);
      }
    } catch (error, stackTrace) {
      log.warning("Error deleting temporary directory", error, stackTrace);
    }
  }
}
