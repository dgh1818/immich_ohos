import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/asset/asset_metadata.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart' hide AssetVisibility;
import 'package:immich_mobile/domain/services/asset.service.dart';
import 'package:immich_mobile/extensions/network_capability_extensions.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/infrastructure/repositories/backup.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/storage.repository.dart';
import 'package:immich_mobile/platform/connectivity_api.g.dart';
import 'package:immich_mobile/providers/infrastructure/asset.provider.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';
import 'package:immich_mobile/providers/infrastructure/platform.provider.dart';
import 'package:immich_mobile/providers/infrastructure/storage.provider.dart';
import 'package:immich_mobile/repositories/asset_media.repository.dart';
import 'package:immich_mobile/repositories/upload.repository.dart';
import 'package:immich_mobile/services/ohos_live_photo_sidecar.service.dart';
import 'package:immich_mobile/services/ohos_live_photo_upload.dart';
import 'package:logging/logging.dart';
import 'package:openapi/api.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart' show AssetEntity, PMProgressHandler;
import 'package:photo_manager/photo_manager.dart' as pm show AssetType;

/// Callbacks for upload progress and status updates
class UploadCallbacks {
  final void Function(String id, String filename, int bytes, int totalBytes)? onProgress;
  final void Function(String localId, String remoteId)? onSuccess;
  final void Function(String id, String errorMessage)? onError;
  final void Function(String id, String message)? onStillUploaded;
  final void Function(String id, double progress)? onICloudProgress;
  final void Function(String id, String stage, DateTime? deadline)? onMotionStage;

  const UploadCallbacks({
    this.onProgress,
    this.onSuccess,
    this.onError,
    this.onStillUploaded,
    this.onICloudProgress,
    this.onMotionStage,
  });
}

final foregroundUploadServiceProvider = Provider((ref) {
  // ignore: dispose-provided-instances
  return ForegroundUploadService(
    ref.watch(uploadRepositoryProvider),
    ref.watch(storageRepositoryProvider),
    ref.watch(driftProvider).backupRepository,
    ref.watch(connectivityApiProvider),
    ref.watch(assetMediaRepositoryProvider),
    ref.watch(assetServiceProvider),
  );
});

/// Service for handling foreground HTTP uploads
///
/// This service handles synchronous uploads using HTTP client with
/// concurrent worker pools. Used for manual backups, auto backups
/// (foreground mode), and share intent uploads.
class ForegroundUploadService {
  ForegroundUploadService(
    this._uploadRepository,
    this._storageRepository,
    this._backupRepository,
    this._connectivityApi,
    this._assetMediaRepository,
    this._assetService,
  );

  final UploadRepository _uploadRepository;
  final StorageRepository _storageRepository;
  final BackupRepository _backupRepository;
  final ConnectivityApi _connectivityApi;
  final AssetMediaRepository _assetMediaRepository;
  final AssetService _assetService;
  final Logger _logger = Logger('ForegroundUploadService');

  bool shouldAbortUpload = false;

  Future<({int total, int remainder, int processing})> getBackupCounts(String userId) {
    return _backupRepository.getAllCounts(userId);
  }

  Future<({int matched, int processing})> getWeakMatchedCounts(String userId) {
    return _backupRepository.getWeakMatchedCounts(userId);
  }

  Future<List<LocalAsset>> getBackupCandidates(String userId, {bool onlyHashed = true}) {
    return _backupRepository.getCandidates(userId, onlyHashed: onlyHashed);
  }

  /// Bulk upload of backup candidates from selected albums
  Future<void> uploadCandidates(
    String userId,
    Completer<void> cancelToken, {
    UploadCallbacks callbacks = const UploadCallbacks(),
    String? onlyId,
    bool useSequentialUpload = false,
    bool remoteSyncComplete = false,
  }) async {
    final candidates = await _backupRepository.getCandidates(
      userId,
      onlyId: onlyId,
      applyExternalMatching: true,
      remoteSyncComplete: remoteSyncComplete,
    );
    if (candidates.isEmpty) {
      return;
    }

    final networkCapabilities = await _connectivityApi.getCapabilities();
    final hasWifi = networkCapabilities.isUnmetered;
    _logger.info('Network capabilities: $networkCapabilities, hasWifi/isUnmetered: $hasWifi');

    if (onlyId != null && !hasWifi && _shouldRequireWiFi(candidates.first)) {
      callbacks.onError?.call(onlyId, StaticTranslations.instance.ohos_backup_retry_wifi);
      return;
    }
    final videoGuard = _ExternalMediaBackupGuard(_backupRepository, userId, remoteSyncComplete);
    final photoGuard = _ExternalMediaBackupGuard(_backupRepository, userId, remoteSyncComplete, photo: true);
    Future<void> uploadIfStillEligible(LocalAsset asset) async {
      if (!await videoGuard.shouldSkip(asset) && !await photoGuard.shouldSkip(asset)) {
        await uploadSingleAsset(asset, cancelToken, callbacks: callbacks, userId: userId);
      }
    }

    try {
      if (useSequentialUpload) {
        await _uploadSequentially(
          items: candidates,
          cancelToken: cancelToken,
          hasWifi: hasWifi,
          upload: uploadIfStillEligible,
        );
      } else {
        await _executeWithWorkerPool<LocalAsset>(
          items: candidates,
          cancelToken: cancelToken,
          shouldSkip: (asset) {
            final requireWifi = _shouldRequireWiFi(asset);
            return requireWifi && !hasWifi;
          },
          processItem: uploadIfStillEligible,
        );
      }
    } finally {
      await videoGuard.dispose();
      await photoGuard.dispose();
    }
  }

  /// Sequential upload - used for background isolate where concurrent HTTP clients may cause issues
  Future<void> _uploadSequentially({
    required List<LocalAsset> items,
    required Completer<void> cancelToken,
    required bool hasWifi,
    required Future<void> Function(LocalAsset) upload,
  }) async {
    // OHOS background tasks may still own extracted videos in the shared plugin cache.
    if (!CurrentPlatform.isOhos) {
      await _storageRepository.clearCache();
    }
    shouldAbortUpload = false;

    for (final asset in items) {
      if (shouldAbortUpload || cancelToken.isCompleted) {
        break;
      }

      final requireWifi = _shouldRequireWiFi(asset);
      if (requireWifi && !hasWifi) {
        _logger.warning('Skipping upload for ${asset.id} because it requires WiFi');
        continue;
      }

      await upload(asset);
    }
  }

  /// Manually upload picked local assets
  Future<void> uploadManual(
    List<LocalAsset> localAssets, {
    Completer<void>? cancelToken,
    UploadCallbacks callbacks = const UploadCallbacks(),
  }) async {
    if (localAssets.isEmpty) {
      return;
    }

    await _executeWithWorkerPool<LocalAsset>(
      items: localAssets,
      cancelToken: cancelToken,
      processItem: (asset) => uploadSingleAsset(asset, cancelToken, callbacks: callbacks),
    );
  }

  /// Upload files from shared intent
  Future<void> uploadShareIntent(
    List<File> files, {
    Completer<void>? cancelToken,
    void Function(String fileId, int bytes, int totalBytes)? onProgress,
    void Function(String fileId, String remoteAssetId)? onSuccess,
    void Function(String fileId, String errorMessage)? onError,
  }) async {
    if (files.isEmpty) {
      return;
    }

    final effectiveCancelToken = cancelToken ?? Completer<void>();

    await _executeWithWorkerPool<File>(
      items: files,
      cancelToken: effectiveCancelToken,
      processItem: (file) async {
        final originalPath = file.path;
        final fileId = p.hash(originalPath).toString();
        if (CurrentPlatform.isOhos && originalPath.startsWith('file://media/')) {
          AssetEntity? entity;
          try {
            entity = await AssetEntity.fromId(originalPath);
          } catch (error) {
            onError?.call(fileId, error.toString());
            return;
          }
          if (entity == null) {
            onError?.call(fileId, 'Cannot resolve gallery asset');
            return;
          }
          final video = entity.type == pm.AssetType.video;
          await uploadSingleAsset(
            LocalAsset(
              id: entity.id,
              name: entity.title ?? _fileNameFromUriOrPath(originalPath),
              type: video ? AssetType.video : AssetType.image,
              createdAt: entity.createDateTime,
              updatedAt: entity.modifiedDateTime,
              durationMs: entity.duration * 1000,
              isFavorite: entity.isFavorite,
              playbackStyle: entity.isLivePhoto
                  ? AssetPlaybackStyle.livePhoto
                  : video
                  ? AssetPlaybackStyle.video
                  : AssetPlaybackStyle.image,
              isEdited: false,
            ),
            effectiveCancelToken,
            callbacks: UploadCallbacks(
              onProgress: (_, _, bytes, total) => onProgress?.call(fileId, bytes, total),
              onSuccess: (_, id) => onSuccess?.call(fileId, id),
              onError: (_, error) => onError?.call(fileId, error),
            ),
          );
          return;
        }
        final resolvedFile = await _resolveShareIntentFile(file);
        if (resolvedFile == null) {
          onError?.call(fileId, "Unable to resolve shared file from URI");
          return;
        }

        final originalName = _fileNameFromUriOrPath(originalPath);
        try {
          final result = await _uploadSingleFile(
            resolvedFile,
            fileId: fileId,
            cancelToken: effectiveCancelToken,
            originalFileNameOverride: originalName,
            onProgress: (bytes, totalBytes) => onProgress?.call(fileId, bytes, totalBytes),
          );

          if (result.isSuccess) {
            onSuccess?.call(fileId, result.remoteAssetId!);
          } else if (!result.isCancelled && result.errorMessage != null) {
            _logger.warning("Error(${result.statusCode}) uploading $fileId", result.error ?? result.errorMessage);
            onError?.call(fileId, result.errorMessage!);
          }
        } finally {
          await _cleanupShareIntentTempFile(originalPath, resolvedFile);
        }
      },
    );
  }

  void cancel() {
    shouldAbortUpload = true;
  }

  /// Generic worker pool for concurrent uploads
  ///
  /// [items] - List of items to process
  /// [cancelToken] - Token to cancel the operation
  /// [processItem] - Function to process each item with an HTTP client
  /// [shouldSkip] - Optional function to skip items (e.g., WiFi requirement check)
  /// [concurrentWorkers] - Number of concurrent workers (default: 3)
  Future<void> _executeWithWorkerPool<T>({
    required List<T> items,
    required Completer<void>? cancelToken,
    required Future<void> Function(T item) processItem,
    bool Function(T item)? shouldSkip,
    int concurrentWorkers = 3,
  }) async {
    // OHOS background tasks may still own extracted videos in the shared plugin cache.
    if (!CurrentPlatform.isOhos) {
      await _storageRepository.clearCache();
    }
    shouldAbortUpload = false;

    int currentIndex = 0;

    Future<void> worker() async {
      while (true) {
        if (shouldAbortUpload || (cancelToken != null && cancelToken.isCompleted)) {
          break;
        }

        final index = currentIndex;
        if (index >= items.length) {
          break;
        }
        currentIndex++;

        final item = items[index];

        if (shouldSkip?.call(item) ?? false) {
          continue;
        }

        await processItem(item);
      }
    }

    final workerFutures = <Future<void>>[];
    for (int i = 0; i < concurrentWorkers; i++) {
      workerFutures.add(worker());
    }

    await Future.wait(workerFutures);
  }

  @visibleForTesting
  Future<void> uploadSingleAsset(
    LocalAsset asset,
    Completer<void>? cancelToken, {
    required UploadCallbacks callbacks,
    String? userId,
  }) async {
    final t = StaticTranslations.instance;
    final assetNotFoundOnDevice = CurrentPlatform.isOhos
        ? t.ohos_backup_asset_failed
        : CurrentPlatform.isAndroid
        ? t.asset_not_found_on_device_android
        : t.asset_not_found_on_device_ios;
    File? file;
    File? livePhotoFile;
    String? motionError;
    File? cloudDownload;

    Timer? stall;
    String? stage;
    int sent = 0;
    int total = 0;
    const interval = Duration(seconds: 30);
    late DateTime lastProgress;
    void reportStall() {
      if (cancelToken?.isCompleted == true) return;
      final remaining = interval - DateTime.now().difference(lastProgress);
      if (remaining > Duration.zero) {
        stall = Timer(remaining, reportStall);
      } else {
        stall = null;
        _logger.severe('OHOS motion stalled for 30s: $stage, progress=$sent/$total');
      }
    }

    void beginStage(String label, {DateTime? deadline}) {
      stall?.cancel();
      stage = label;
      sent = total = 0;
      lastProgress = DateTime.now();
      // Extraction already has its own deadline and error log.
      if (deadline == null) {
        stall = Timer(interval, reportStall);
      }
      callbacks.onMotionStage?.call(asset.id, label, deadline);
    }

    void trackProgress(int bytes, int size) {
      if (bytes == sent) return;
      sent = bytes;
      total = size;
      lastProgress = DateTime.now();
      stall ??= Timer(interval, reportStall);
    }

    try {
      if (CurrentPlatform.isOhos && asset.isMotionPhoto) beginStage(t.ohos_backup_read_photo);
      final remoteId = (await _assetService.getLocalAsset(asset.id))?.remoteId;
      if (remoteId != null) {
        final remoteChecksum = CurrentPlatform.isOhos
            ? await _backupRepository.readRemoteUploadChecksum(remoteId)
            : null;
        await _handleUploadSuccess(asset, remoteId, callbacks, uploadChecksum: remoteChecksum);
        return;
      }

      final entity = await _storageRepository.getAssetEntityForAsset(asset);
      if (entity == null) {
        if (stage != null) _logger.severe('OHOS motion gallery lookup failed');
        callbacks.onError?.call(asset.localId!, assetNotFoundOnDevice);
        return;
      }

      final motion = CurrentPlatform.isOhos && entity.isLivePhoto;
      if (motion && stage == null) beginStage(t.ohos_backup_read_photo);
      final isAvailableLocally = await _storageRepository.isAssetAvailableLocally(asset.id);

      if (!isAvailableLocally && (CurrentPlatform.isIOS || CurrentPlatform.isOhos)) {
        if (motion) beginStage(t.downloading_media);
        _logger.info("Loading cloud asset ${asset.id} - ${asset.name}");

        // Create progress handler for iCloud download
        PMProgressHandler? progressHandler;
        StreamSubscription? progressSubscription;

        progressHandler = PMProgressHandler();
        progressSubscription = progressHandler.stream.listen((event) {
          if (motion) trackProgress((event.progress * 100).round(), 100);
          callbacks.onICloudProgress?.call(asset.localId!, event.progress);
        });

        try {
          file = await _storageRepository.loadFileFromCloud(asset.id, progressHandler: progressHandler);
          cloudDownload = file;
          if (entity.isLivePhoto && !CurrentPlatform.isOhos) {
            livePhotoFile = await _storageRepository.loadMotionFileFromCloud(
              asset.id,
              progressHandler: progressHandler,
            );
          }
        } finally {
          await progressSubscription.cancel();
        }
      } else {
        // Get files locally
        file = await _storageRepository.getFileForAsset(asset.id);
        if (file == null) {
          if (motion) _logger.severe('OHOS motion original file unavailable');
          _logger.warning("Failed to get file ${asset.id} - ${asset.name}");
          callbacks.onError?.call(
            asset.localId!,
            CurrentPlatform.isOhos ? t.ohos_backup_file_failed : assetNotFoundOnDevice,
          );
          return;
        }

        // For live photos, get the motion video file
        if (entity.isLivePhoto && !CurrentPlatform.isOhos) {
          livePhotoFile = await _storageRepository.getMotionFileForAsset(asset);
          if (livePhotoFile == null) {
            _logger.warning("Failed to obtain motion part of the livePhoto - ${asset.name}");
            callbacks.onError?.call(asset.localId!, assetNotFoundOnDevice);
          }
        }
      }

      if (motion && file != null) {
        var deadline = DateTime.now().add(StorageRepository.motionTimeout);
        beginStage(t.ohos_backup_extract_video, deadline: deadline);
        String? extractionFailure;
        try {
          livePhotoFile = await _storageRepository.loadOhosMotionFile(
            entity,
            abortTrigger: cancelToken?.future,
            onStage: (reason) {
              if (reason == 'high' || reason == 'fast') {
                final label = reason == 'high' ? t.ohos_backup_extract_high : t.ohos_backup_extract_fast;
                callbacks.onMotionStage?.call(asset.id, label, deadline);
                return;
              }
              if (reason != 'export') {
                deadline = DateTime.now().add(StorageRepository.motionTimeout);
              }
              extractionFailure = reason == 'export' ? t.ohos_backup_export_failed : t.ohos_backup_fast_failed;
              callbacks.onMotionStage?.call(asset.id, switch (reason) {
                'export' => t.ohos_backup_export_video,
                'high_timeout' => t.ohos_backup_high_timeout,
                'high_empty' => t.ohos_backup_high_empty,
                'high_error' => t.ohos_backup_high_error,
                'timeout' => t.ohos_backup_fast_timeout,
                'empty' => t.ohos_backup_fast_empty,
                _ => t.ohos_backup_fast_error,
              }, deadline);
            },
          );
          if (livePhotoFile == null && cancelToken?.isCompleted != true) {
            throw StateError('No motion video returned by the gallery');
          }
        } catch (error) {
          if (cancelToken?.isCompleted == true) return;
          motionError =
              extractionFailure ?? (error is TimeoutException ? t.ohos_backup_extract_timeout : error.toString());
          if (userId != null && await _backupRepository.hasUploadedStill(userId, asset.checksum)) {
            callbacks.onError?.call(asset.localId!, '${t.ohos_backup_still_exists}\n$motionError');
            return;
          }
        }
      }
      if (CurrentPlatform.isOhos && cancelToken?.isCompleted == true) {
        return;
      }

      if (file == null) {
        if (motion) _logger.severe('OHOS motion cloud download failed');
        _logger.warning("Failed to obtain file from cloud for asset ${asset.id} - ${asset.name}");
        callbacks.onError?.call(
          asset.localId!,
          CurrentPlatform.isOhos ? t.ohos_backup_download_failed : t.asset_not_found_on_icloud,
        );
        return;
      }

      final fileName = await _assetMediaRepository.getOriginalFilename(asset.id) ?? asset.name;
      if (CurrentPlatform.isOhos && cancelToken?.isCompleted == true) {
        return;
      }
      // Some apps (e.g. DJI/Fusion) return names without an extension; fall back to the asset name for those.
      final extension = p.extension(file.path).isNotEmpty ? p.extension(file.path) : p.extension(asset.name);
      final originalFileName = p.setExtension(fileName, extension);
      if (await _backupRepository.markIfUnsupported(asset.id, extension)) {
        _logger.info("Skipping ${asset.id}, the server does not accept $originalFileName");
        callbacks.onError?.call(asset.localId!, t.unsupported_file_type(file: originalFileName, type: extension));
        return;
      }

      final fields = {
        'fileCreatedAt': asset.createdAt.toUtc().toIso8601String(),
        'fileModifiedAt': asset.updatedAt.toUtc().toIso8601String(),
        'isFavorite': asset.isFavorite.toString(),
        'duration': (asset.durationMs ?? 0).toString(),
      };

      // Upload live photo video first if available
      String? livePhotoVideoId;
      String? contentIdentifier;
      if (entity.isLivePhoto && livePhotoFile != null) {
        if (CurrentPlatform.isOhos) {
          contentIdentifier = ohosLivePhotoContentIdentifier(asset.id);
          beginStage(t.ohos_backup_upload_video);
        }
        final livePhotoTitle = p.setExtension(originalFileName, p.extension(livePhotoFile.path));

        final onProgress = callbacks.onProgress;
        final livePhotoResult = await _uploadRepository.uploadFile(
          file: livePhotoFile,
          livePhotoContentIdentifier: contentIdentifier,
          originalFileName: livePhotoTitle,
          // Visibility hidden on upload to prevent the server from running regular jobs on the live photo asset
          fields: {...fields, 'visibility': AssetVisibility.hidden.toString()},
          cancelToken: cancelToken,
          onProgress: onProgress != null || motion
              ? (bytes, totalBytes) {
                  if (motion) trackProgress(bytes, totalBytes);
                  onProgress?.call(asset.localId!, livePhotoTitle, bytes, totalBytes);
                }
              : null,
          logContext: 'livePhotoVideo[${asset.localId}]',
        );

        if (livePhotoResult.isSuccess && livePhotoResult.remoteAssetId != null) {
          livePhotoVideoId = livePhotoResult.remoteAssetId;
        }
        if (CurrentPlatform.isOhos && livePhotoVideoId == null) {
          if (livePhotoResult.isCancelled) {
            shouldAbortUpload = true;
          } else {
            _logger.severe('OHOS motion video upload failed: ${livePhotoResult.errorMessage}');
            callbacks.onError?.call(asset.localId!, t.ohos_backup_video_failed);
          }
          return;
        }
      }

      if (livePhotoVideoId != null) {
        fields['livePhotoVideoId'] = livePhotoVideoId;
      }

      // Add cloudId metadata only to the still image, not the motion video, becasue when the sync id happens, the motion video can get associated with the wrong still image.
      if ((CurrentPlatform.isIOS || CurrentPlatform.isOhos) && asset.cloudId != null) {
        fields['metadata'] = jsonEncode([
          RemoteAssetMetadataItem(
            key: RemoteAssetMetadataKey.mobileApp,
            value: RemoteAssetMobileAppMetadata(
              cloudId: asset.cloudId,
              createdAt: asset.createdAt.toIso8601String(),
              adjustmentTime: asset.adjustmentTime?.toIso8601String(),
              latitude: asset.latitude?.toString(),
              longitude: asset.longitude?.toString(),
            ),
          ),
        ]);
      }

      final onProgress = callbacks.onProgress;
      if (motion) beginStage(t.ohos_backup_upload_photo);
      final result = await _uploadRepository.uploadFile(
        file: file,
        livePhotoContentIdentifier: livePhotoVideoId == null ? null : contentIdentifier,
        originalFileName: originalFileName,
        fields: fields,
        cancelToken: cancelToken,
        onProgress: onProgress != null || motion
            ? (bytes, totalBytes) {
                if (motion) trackProgress(bytes, totalBytes);
                onProgress?.call(asset.localId!, originalFileName, bytes, totalBytes);
              }
            : null,
        logContext: 'asset[${asset.localId}]',
      );

      if (result.isSuccess && result.remoteAssetId != null) {
        if (motionError != null) {
          (callbacks.onStillUploaded ?? callbacks.onError)?.call(
            asset.localId!,
            '${t.ohos_backup_still_only}\n$motionError',
          );
          return;
        }
        if (motion) beginStage(t.ohos_backup_save_result);
        await _handleUploadSuccess(asset, result.remoteAssetId!, callbacks);
      } else if (result.isCancelled) {
        shouldAbortUpload = true;
      } else if (result.errorMessage != null) {
        _logger.severe(
          () =>
              "Error(${result.statusCode}) uploading ${asset.localId} | $originalFileName | Created on ${asset.createdAt}",
          result.error ?? result.errorMessage,
        );

        callbacks.onError?.call(asset.localId!, result.errorMessage!);

        if (result.errorMessage == "Quota has been exceeded!") {
          shouldAbortUpload = true;
        }
      }
    } catch (error, stackTrace) {
      _logger.severe(() => "Error backup asset${stage == null ? '' : ' ($stage)'}: $error", error, stackTrace);
      callbacks.onError?.call(asset.localId!, error.toString());
    } finally {
      stall?.cancel();
      if (Platform.isIOS) {
        try {
          await file?.delete();
          await livePhotoFile?.delete();
        } catch (error, stackTrace) {
          _logger.severe(() => "ERROR deleting file: $error", stackTrace);
        }
      }
      if (Platform.operatingSystem == 'ohos') {
        if (livePhotoFile != null) {
          await deleteOhosUploadCache(livePhotoFile);
        }
        if (cloudDownload != null) {
          await deleteOhosUploadCache(cloudDownload);
        }
      }
    }
  }

  Future<void> _handleUploadSuccess(
    LocalAsset asset,
    String remoteId,
    UploadCallbacks callbacks, {
    String? uploadChecksum,
  }) async {
    callbacks.onSuccess?.call(asset.localId!, remoteId);
    try {
      await _assetService.stackEditedUpload(asset.localId!, remoteId, uploadChecksum ?? asset.checksum);
    } catch (error) {
      _logger.warning("Failed to stack the upload of ${asset.localId}: $error");
    }
  }

  Future<UploadResult> _uploadSingleFile(
    File file, {
    required String fileId,
    required Completer<void>? cancelToken,
    String? originalFileNameOverride,
    void Function(int bytes, int totalBytes)? onProgress,
  }) async {
    try {
      // ignore: avoid_slow_async_io
      final stats = await file.stat();
      final fileCreatedAt = stats.changed;
      final fileModifiedAt = stats.modified;
      final filename = (originalFileNameOverride?.isNotEmpty ?? false)
          ? originalFileNameOverride!
          : p.basename(file.path);

      final fields = {
        'fileCreatedAt': fileCreatedAt.toUtc().toIso8601String(),
        'fileModifiedAt': fileModifiedAt.toUtc().toIso8601String(),
        'isFavorite': 'false',
        'duration': '0',
      };

      return await _uploadRepository.uploadFile(
        file: file,
        originalFileName: filename,
        fields: fields,
        cancelToken: cancelToken,
        onProgress: onProgress,
        logContext: 'shareIntent[$fileId]',
      );
    } catch (e) {
      return UploadResult.error(errorMessage: e.toString());
    }
  }

  bool _shouldRequireWiFi(LocalAsset asset) {
    final backup = SettingsRepository.instance.appConfig.backup;
    if (asset.isVideo && backup.useCellularForVideos) {
      return false;
    }
    if (!asset.isVideo && backup.useCellularForPhotos) {
      return false;
    }
    return true;
  }

  Future<File?> _resolveShareIntentFile(File file) async {
    try {
      if (await file.exists()) {
        return file;
      }
    } catch (_) {}

    final rawPath = file.path;
    final uri = Uri.tryParse(rawPath);
    if (uri == null) {
      return null;
    }

    if (uri.scheme == 'content' || uri.scheme == 'file') {
      final entity = await AssetEntity.fromId(rawPath);
      final resolved = await entity?.originFile;
      if (resolved != null) {
        return resolved;
      }
    }

    if (uri.scheme == 'file') {
      final realPath = uri.toFilePath(windows: false);
      final realFile = File(realPath);
      if (await realFile.exists()) {
        return realFile;
      }
    }

    return null;
  }

  String _fileNameFromUriOrPath(String rawPath) {
    final uri = Uri.tryParse(rawPath);
    if (uri != null && uri.pathSegments.isNotEmpty) {
      return uri.pathSegments.last;
    }
    return p.basename(rawPath);
  }

  Future<void> _cleanupShareIntentTempFile(String originalPath, File resolvedFile) async {
    try {
      if (resolvedFile.path == originalPath) {
        return;
      }

      final uri = Uri.tryParse(originalPath);
      if (uri == null || (uri.scheme != 'content' && uri.scheme != 'file')) {
        return;
      }

      final normalizedPath = resolvedFile.path.replaceAll('\\', '/');
      if (!normalizedPath.contains('/photo_manager/')) {
        return;
      }

      if (await resolvedFile.exists()) {
        await resolvedFile.delete();
      }

      final parent = resolvedFile.parent;
      if (await parent.exists() && await parent.list().isEmpty) {
        await parent.delete();
      }
    } catch (_) {}
  }
}

class _ExternalMediaBackupGuard {
  _ExternalMediaBackupGuard(this.repository, this.userId, this.remoteSyncComplete, {this.photo = false});

  final BackupRepository repository;
  final String userId;
  final bool remoteSyncComplete;
  final bool photo;
  StreamSubscription<Set<String>>? _subscription;
  Future<void>? _initialization;
  Set<String> _matches = {};
  Object? _error;
  StackTrace? _errorStack;

  Future<void> _listen() {
    return _initialization ??= () async {
      final ready = Completer<void>();
      _subscription =
          (photo ? repository.watchExternalPhotoMatches(userId) : repository.watchExternalVideoMatches(userId)).listen(
            (matches) {
              _matches = matches;
              if (!ready.isCompleted) {
                ready.complete();
              }
            },
            onError: (Object error, StackTrace stack) {
              _error = error;
              _errorStack = stack;
              if (!ready.isCompleted) {
                ready.completeError(error, stack);
              }
            },
          );
      await ready.future;
    }();
  }

  Future<bool> shouldSkip(LocalAsset asset) async {
    if ((photo ? !asset.isImage : !asset.isVideo) || !await _enabled()) {
      return false;
    }
    if (!remoteSyncComplete) {
      return true;
    }
    await _listen();
    if (_error case final error?) {
      Error.throwWithStackTrace(error, _errorStack ?? StackTrace.current);
    }
    return await _enabled() && _matches.contains(asset.id);
  }

  Future<bool> _enabled() =>
      photo ? repository.externalPhotoMatchingEnabled() : repository.externalVideoMatchingEnabled();

  Future<void> dispose() async => _subscription?.cancel();
}
