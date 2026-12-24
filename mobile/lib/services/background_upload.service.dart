import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/foundation.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/domain/models/asset/asset_metadata.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/asset.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/infrastructure/repositories/backup.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/local_asset.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/storage.repository.dart';
import 'package:immich_mobile/providers/infrastructure/asset.provider.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';
import 'package:immich_mobile/providers/infrastructure/storage.provider.dart';
import 'package:immich_mobile/repositories/asset_media.repository.dart';
import 'package:immich_mobile/repositories/upload.repository.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/services/ohos_live_photo_metadata.dart';
import 'package:immich_mobile/services/ohos_live_photo_sidecar.service.dart';
import 'package:immich_mobile/services/ohos_live_photo_upload.dart';
import 'package:immich_mobile/utils/debug_print.dart';
import 'package:logging/logging.dart';
import 'package:openapi/api.dart' as api;
import 'package:path/path.dart' as p;

part 'background_upload.service.freezed.dart';

final backgroundUploadServiceProvider = Provider((ref) {
  final db = ref.watch(driftProvider);
  final service = BackgroundUploadService(
    ref.watch(uploadRepositoryProvider),
    ref.watch(storageRepositoryProvider),
    db.localAssetRepository,
    db.backupRepository,
    ref.watch(assetMediaRepositoryProvider),
    ref.watch(assetServiceProvider),
  );

  ref.onDispose(service.dispose);
  return service;
});

/// Metadata for upload tasks to track live photo handling
@Freezed(fromJson: false, toJson: false)
abstract class UploadTaskMetadata with _$UploadTaskMetadata {
  const UploadTaskMetadata._();

  const factory UploadTaskMetadata({
    required String localAssetId,
    required bool isLivePhotos,
    required String livePhotoVideoId,
    String? checksum,
  }) = _UploadTaskMetadata;

  Map<String, dynamic> toMap() {
    return <String, dynamic>{
      'localAssetId': localAssetId,
      'isLivePhotos': isLivePhotos,
      'livePhotoVideoId': livePhotoVideoId,
      'checksum': checksum,
    };
  }

  factory UploadTaskMetadata.fromMap(Map<String, dynamic> map) {
    return UploadTaskMetadata(
      localAssetId: map['localAssetId'] as String,
      isLivePhotos: map['isLivePhotos'] as bool,
      livePhotoVideoId: map['livePhotoVideoId'] as String,
      checksum: map['checksum'] as String?,
    );
  }

  factory UploadTaskMetadata.fromJson(String source) =>
      UploadTaskMetadata.fromMap(json.decode(source) as Map<String, dynamic>);

  String toJson({bool stillOnly = false}) => json.encode({...toMap(), if (stillOnly) 'stillOnly': true});
}

/// Service for handling background uploads using iOS URLSession (background_downloader)
///
/// This service handles asynchronous background uploads that can continue
/// even when the app is suspended. Primarily used for iOS background backup.
class BackgroundUploadService {
  BackgroundUploadService(
    this._uploadRepository,
    this._storageRepository,
    this._localAssetRepository,
    this._backupRepository,
    this._assetMediaRepository,
    this._assetService,
  ) {
    _uploadRepository.onUploadStatus = _onUploadCallback;
    _uploadRepository.onTaskProgress = _onTaskProgressCallback;
  }

  final UploadRepository _uploadRepository;
  final StorageRepository _storageRepository;
  final LocalAssetRepository _localAssetRepository;
  final BackupRepository _backupRepository;
  final AssetMediaRepository _assetMediaRepository;
  final AssetService _assetService;
  final Logger _logger = Logger('BackgroundUploadService');

  final StreamController<TaskStatusUpdate> _taskStatusController = StreamController<TaskStatusUpdate>.broadcast();
  final StreamController<TaskProgressUpdate> _taskProgressController = StreamController<TaskProgressUpdate>.broadcast();

  // ignore: unused-code
  Stream<TaskStatusUpdate> get taskStatusStream => _taskStatusController.stream;
  // ignore: unused-code
  Stream<TaskProgressUpdate> get taskProgressStream => _taskProgressController.stream;

  bool shouldAbortQueuingTasks = false;
  int _pendingLivePhotos = 0;
  bool get hasPendingLivePhotos => _pendingLivePhotos != 0;

  void _onTaskProgressCallback(TaskProgressUpdate update) {
    if (!_taskProgressController.isClosed) {
      _taskProgressController.add(update);
    }
  }

  void _onUploadCallback(TaskStatusUpdate update) {
    if (!_taskStatusController.isClosed) {
      _taskStatusController.add(update);
    }
    unawaited(_handleTaskStatusUpdate(update));
  }

  void dispose() {
    unawaited(_taskStatusController.close());
    unawaited(_taskProgressController.close());
  }

  /// Enqueue tasks to the background upload queue
  Future<List<bool>> enqueueTasks(List<UploadTask> tasks) async {
    final queued = await _uploadRepository.enqueueBackgroundAll(tasks);
    for (var index = 0; index < tasks.length; index++) {
      if (index >= queued.length || !queued[index]) {
        final task = tasks[index];
        if (Platform.operatingSystem == 'ohos' && task.group == kBackupLivePhotoGroup) {
          final path = await task.filePath();
          final active = await getActiveTasks(task.group);
          if (path.isNotEmpty &&
              await Future.wait(
                active.where((candidate) => candidate.taskId == task.taskId).map((candidate) => candidate.filePath()),
              ).then((paths) => paths.contains(path))) {
            continue;
          }
        }
        await _deleteUploadCopies(task);
      }
    }
    return queued;
  }

  /// Get a list of tasks that are ENQUEUED or RUNNING
  Future<List<Task>> getActiveTasks(String group) {
    return _uploadRepository.getActiveTasks(group);
  }

  Future<bool> externalVideoMatchingEnabled() => _backupRepository.externalVideoMatchingEnabled();

  Future<bool> externalPhotoMatchingEnabled() => _backupRepository.externalPhotoMatchingEnabled();

  /// Before a new sync completes, no cached list can safely classify queued
  /// videos. Defer them and reconsider after the sync; never touch originals.
  Future<void> cancelQueuedVideoTasks() async {
    final tasks = await getActiveTasks(kBackupGroup);
    final ids = await _backupRepository.mediaOrUnknownIds(tasks.map((task) => task.taskId));
    await _cancelExternalTaskIds(ids);
  }

  Future<void> _cancelExternalTaskIds(Set<String> ids) async {
    if (ids.isNotEmpty && !await _uploadRepository.cancelTasksWithIds(ids)) {
      throw StateError('Could not cancel all external media upload tasks');
    }
  }

  /// Existing video tasks may predate the setting or the latest remote sync.
  /// Cancellation only affects downloader tasks, never the source media file.
  Future<void> cancelWeakMatchedVideoTasks(String userId) async {
    final matches = await _backupRepository.externalVideoMatches(userId);
    if (matches.isEmpty) {
      return;
    }
    final tasks = await getActiveTasks(kBackupGroup);
    final ids = tasks.map((task) => task.taskId).where(matches.contains).toSet();
    await _cancelExternalTaskIds(ids);
  }

  Future<void> cancelQueuedPhotoTasks() async {
    final tasks = await getActiveTasks(kBackupGroup);
    final ids = await _backupRepository.mediaOrUnknownIds(_singlePhotoTaskIds(tasks), photos: true);
    await _cancelExternalTaskIds(ids);
  }

  Future<void> cancelWeakMatchedPhotoTasks(String userId) async {
    final matches = await _backupRepository.externalPhotoBackupExclusions(userId);
    if (matches.isNotEmpty) {
      final tasks = await getActiveTasks(kBackupGroup);
      await _cancelExternalTaskIds(_singlePhotoTaskIds(tasks).where(matches.contains).toSet());
    }
  }

  Iterable<String> _singlePhotoTaskIds(Iterable<Task> tasks) sync* {
    for (final task in tasks) {
      try {
        if (task.metaData.isNotEmpty && !UploadTaskMetadata.fromJson(task.metaData).isLivePhotos) {
          yield task.taskId;
        }
      } catch (_) {
        // An unknown task may already be uploading the video half of a Live Photo.
      }
    }
  }

  /// Start background upload using iOS URLSession
  ///
  /// Finds backup candidates, builds upload tasks, and enqueues them
  /// for background processing.
  Future<void> uploadBackupCandidates(
    String userId, {
    bool remoteSyncComplete = false,
    Completer<void>? cancellation,
  }) async {
    // OHOS shares the plugin cache with foreground uploads. Only delete files owned by each task.
    if (Platform.operatingSystem != 'ohos') {
      await _storageRepository.clearCache();
    }
    shouldAbortQueuingTasks = false;

    final candidates = await _backupRepository.getCandidates(
      userId,
      applyExternalMatching: true,
      remoteSyncComplete: remoteSyncComplete,
    );
    if (candidates.isEmpty) {
      _logger.info("No new backup candidates found, finishing background upload");
      return;
    }

    _logger.info("Found ${candidates.length} backup candidates for background tasks");

    const batchSize = 100;
    var batch = candidates.take(batchSize).toList();
    if (CurrentPlatform.isOhos && candidates.length > 1 && batch.any((asset) => asset.isMotionPhoto)) {
      // Keep repeated extraction failures from monopolizing the scheduler's first 100 slots.
      final pending = (await _backupRepository.getCandidates(userId, pendingMotion: true)).map((a) => a.id).toSet();
      if (pending.isNotEmpty) {
        batch = candidates
            .where((a) => !pending.contains(a.id))
            .followedBy(candidates.where((a) => pending.contains(a.id)))
            .take(batchSize)
            .toList();
      }
    }
    var tasks = <UploadTask>[];
    final preparing = Stopwatch()..start();

    try {
      for (final asset in batch) {
        if (shouldAbortQueuingTasks || cancellation?.isCompleted == true) {
          break;
        }
        final task = await getUploadTask(asset, cancellation: cancellation, userId: userId);
        if (task != null) {
          tasks.add(task);
        }
        // A second slow gallery read must not hold up the files already prepared.
        if (CurrentPlatform.isOhos && tasks.isNotEmpty && preparing.elapsed >= StorageRepository.motionTimeout) {
          final ready = tasks;
          tasks = [];
          await _enqueuePrepared(ready, batch, userId, remoteSyncComplete, cancellation);
          preparing.reset();
        }
      }
    } catch (_) {
      for (final task in tasks) {
        await _deleteUploadCopies(task);
      }
      rethrow;
    }

    if (tasks.isNotEmpty) await _enqueuePrepared(tasks, batch, userId, remoteSyncComplete, cancellation);
  }

  Future<void> _enqueuePrepared(
    List<UploadTask> tasks,
    List<LocalAsset> batch,
    String userId,
    bool remoteSyncComplete,
    Completer<void>? cancellation,
  ) async {
    if (cancellation?.isCompleted == true) {
      for (final task in tasks) {
        await _deleteUploadCopies(task);
      }
      return;
    }

    // A sync or settings change may have happened while file handles were
    // prepared. Recheck before handing these tasks to the native queue.
    final matchVideos = await _backupRepository.externalVideoMatchingEnabled();
    final matchPhotos = await _backupRepository.externalPhotoMatchingEnabled();
    if (matchVideos || matchPhotos) {
      final suppressed = <String>{
        if (matchVideos)
          ...(remoteSyncComplete
              ? await _backupRepository.externalVideoMatches(userId)
              : batch.where((asset) => asset.isVideo).map((asset) => asset.id)),
        if (matchPhotos)
          ...(remoteSyncComplete
              ? await _backupRepository.externalPhotoBackupExclusions(userId)
              : batch.where((asset) => asset.isImage).map((asset) => asset.id)),
      };
      final removed = tasks.where((task) => suppressed.contains(task.taskId)).toList();
      tasks.removeWhere((task) => suppressed.contains(task.taskId));
      for (final task in removed) {
        await _deleteUploadCopies(task);
      }
    }

    if (tasks.isNotEmpty && !shouldAbortQueuingTasks && cancellation?.isCompleted != true) {
      _logger.info("Enqueuing ${tasks.length} background upload tasks");
      await enqueueTasks(tasks);
    } else {
      for (final task in tasks) {
        await _deleteUploadCopies(task);
      }
    }
  }

  /// Cancel all ongoing background uploads and reset the upload queue
  ///
  /// Returns the number of tasks left in the queue
  Future<int> cancel() async {
    shouldAbortQueuingTasks = true;

    if (Platform.operatingSystem != 'ohos') {
      await _storageRepository.clearCache();
    }
    await _uploadRepository.reset(kBackupGroup);
    await _uploadRepository.reset(kBackupLivePhotoGroup);
    await _uploadRepository.deleteDatabaseRecords(kBackupGroup);
    await _uploadRepository.deleteDatabaseRecords(kBackupLivePhotoGroup);

    final activeTasks = await _uploadRepository.getActiveTasks(kBackupGroup);
    final activeLivePhotoTasks = await _uploadRepository.getActiveTasks(kBackupLivePhotoGroup);
    return activeTasks.length + activeLivePhotoTasks.length;
  }

  /// Resume background backup processing
  Future<void> resume() {
    return _uploadRepository.start();
  }

  Future<void> _handleTaskStatusUpdate(TaskStatusUpdate update) async {
    if (update.status.isFinalState) {
      if (Platform.operatingSystem == 'ohos' &&
          (update.status != TaskStatus.complete || update.task.group == kBackupLivePhotoGroup)) {
        unawaited(_deleteUploadCopies(update.task));
      } else {
        unawaited(deleteOhosLivePhotoTaskSidecar(update.task));
        unawaited(_deleteUploadFileIfNeeded(update.task));
      }
    }
    switch (update.status) {
      case TaskStatus.complete:
        unawaited(_handleLivePhoto(update));
        unawaited(_stackEditedAsset(update));

        if (CurrentPlatform.isIOS) {
          try {
            final path = await update.task.filePath();
            await File(path).delete();
          } catch (e) {
            _logger.severe('Error deleting file path for iOS: $e');
          }
        }
        break;
      case TaskStatus.failed:
        if (CurrentPlatform.isIOS) {
          try {
            final path = await update.task.filePath();
            await File(path).delete();
          } catch (e) {
            _logger.severe('Error deleting file path for iOS: $e');
          }
        }
        break;

      default:
        break;
    }
  }

  Future<void> _deleteUploadFileIfNeeded(Task task) async {
    if (Platform.operatingSystem != 'ohos') {
      return;
    }

    try {
      final path = ohosLivePhotoTaskMediaPath(task) ?? await task.filePath();
      if (path.isNotEmpty) {
        await deleteOhosUploadCache(File(path));
      }
    } catch (e) {
      _logger.severe('Error deleting upload file path: $e');
    }
  }

  Future<void> _deleteUploadCopies(Task task) async {
    await deleteOhosLivePhotoTaskSidecar(task);
    if (Platform.operatingSystem == 'ohos') {
      await _deleteUploadFileIfNeeded(task);
      if (task is! MultiUploadTask) {
        await deleteQueuedEmbeddedLivePhoto(await task.filePath());
      }
    }
  }

  Future<void> _handleLivePhoto(TaskStatusUpdate update) async {
    _pendingLivePhotos++;
    File? embeddedPhoto;
    var handedOff = false;
    try {
      if (update.task.metaData.isEmpty) {
        return;
      }

      final metadata = UploadTaskMetadata.fromJson(update.task.metaData);
      if (!metadata.isLivePhotos) {
        return;
      }

      if (Platform.operatingSystem == 'ohos') {
        // Only tasks queued before direct uploads can own an embedded photo.
        if (update.task is! MultiUploadTask) {
          embeddedPhoto = await queuedEmbeddedLivePhoto(await update.task.filePath());
        }
        if (shouldAbortQueuingTasks) {
          return;
        }
      }
      if (update.responseBody == null || update.responseBody!.isEmpty) {
        return;
      }
      final response = jsonDecode(update.responseBody!);

      final localAsset = await _localAssetRepository.getById(metadata.localAssetId);
      if (localAsset == null) {
        return;
      }

      final uploadTask = await getLivePhotoUploadTask(
        localAsset,
        response['id'] as String,
        contentIdentifier: ohosLivePhotoTaskContentIdentifier(update.task),
        embeddedPhoto: embeddedPhoto,
      );

      if (uploadTask == null) {
        return;
      }

      if (Platform.operatingSystem == 'ohos' && shouldAbortQueuingTasks) {
        await _deleteUploadCopies(uploadTask);
        return;
      }
      // The task now owns the files. If the bridge throws after submitting the task, retain its files.
      handedOff = true;
      await enqueueTasks([uploadTask]);
    } catch (error, stackTrace) {
      dPrint(() => "Error handling live photo upload task: $error $stackTrace");
    } finally {
      if (embeddedPhoto != null && !handedOff) {
        await deleteQueuedEmbeddedLivePhoto(embeddedPhoto.path);
      }
      _pendingLivePhotos--;
    }
  }

  Future<void> _stackEditedAsset(TaskStatusUpdate update) async {
    var confirmingLink = false;
    try {
      if (update.task.metaData.isEmpty || update.responseBody == null || update.responseBody!.isEmpty) {
        return;
      }

      final data = jsonDecode(update.task.metaData) as Map<String, dynamic>;
      if (data['stillOnly'] == true) return;
      final metadata = UploadTaskMetadata.fromMap(data);
      // The video half of a live photo carries isLivePhotos; the still that follows is the final asset
      if (metadata.isLivePhotos) {
        return;
      }

      final response = jsonDecode(update.responseBody!) as Map<String, dynamic>;
      final remoteId = response['id'] as String;
      if (Platform.operatingSystem == 'ohos' &&
          metadata.livePhotoVideoId.isNotEmpty &&
          response['status'] == 'duplicate') {
        if (shouldAbortQueuingTasks) {
          return;
        }
        _pendingLivePhotos++;
        confirmingLink = true;
        await _uploadRepository.confirmOhosDuplicateLivePhoto(remoteId, metadata.livePhotoVideoId);
      }

      await _assetService.stackEditedUpload(metadata.localAssetId, remoteId, metadata.checksum);
    } catch (error, stackTrace) {
      if (confirmingLink) {
        _logger.warning('Could not confirm the duplicate Live Photo link', error, stackTrace);
      } else {
        dPrint(() => "Error stacking edited asset upload: $error $stackTrace");
      }
    } finally {
      if (confirmingLink) {
        _pendingLivePhotos--;
      }
    }
  }

  @visibleForTesting
  Future<UploadTask?> getUploadTask(
    LocalAsset asset, {
    String group = kBackupGroup,
    int? priority,
    String? userId,
    Completer<void>? cancellation,
  }) async {
    final entity = await _storageRepository.getAssetEntityForAsset(asset);
    if (entity == null) {
      _logger.warning("Asset entity not found for ${asset.id} - ${asset.name}");
      return null;
    }

    File? file;

    /// iOS LivePhoto has two files: a photo and a video.
    /// They are uploaded separately, with video file being upload first, then returned with the assetId
    /// The assetId is then used as a metadata for the photo file upload task.
    ///
    /// We implement two separate upload groups for this, the normal one for the video file
    /// and the higher priority group for the photo file because the video file is already uploaded.

    var uploadVideo = entity.isLivePhoto;
    if (uploadVideo) {
      if (CurrentPlatform.isOhos) {
        if (cancellation?.isCompleted == true) {
          return null;
        }
        try {
          file = await _storageRepository.loadOhosMotionFile(entity, abortTrigger: cancellation?.future);
          if (file == null && cancellation?.isCompleted != true) {
            throw StateError('No motion video returned by the gallery');
          }
          if (cancellation?.isCompleted == true) {
            if (file != null) {
              await deleteOhosUploadCache(file);
            }
            return null;
          }
        } catch (error, stack) {
          if (cancellation?.isCompleted == true || shouldAbortQueuingTasks) return null;
          _logger.severe('Motion extraction failed for ${asset.id}', error, stack);
          if (userId != null && await _backupRepository.hasUploadedStill(userId, asset.checksum)) return null;
          if (cancellation?.isCompleted == true || shouldAbortQueuingTasks) return null;
          uploadVideo = false;
          file = await _storageRepository.getFileForAsset(asset.id);
        }
      } else {
        file = await _storageRepository.getMotionFileForAsset(asset);
      }
    } else {
      file = await _storageRepository.getFileForAsset(asset.id);
    }

    if (file == null) {
      _logger.warning("Failed to get file for asset ${asset.id} - ${asset.name}");
      return null;
    }

    final fileName = await _assetMediaRepository.getOriginalFilename(asset.id) ?? asset.name;
    // Some apps (e.g. DJI/Fusion) return names without an extension; fall back to the asset name for those.
    final extension = p.extension(file.path).isNotEmpty ? p.extension(file.path) : p.extension(asset.name);
    final originalFileName = p.setExtension(fileName, extension);
    if (await _backupRepository.markIfUnsupported(asset.id, extension)) {
      _logger.info("Skipping ${asset.id}, the server does not accept $originalFileName");
      return null;
    }

    final String metadata = UploadTaskMetadata(
      localAssetId: asset.id,
      isLivePhotos: uploadVideo,
      livePhotoVideoId: '',
      checksum: asset.checksum,
    ).toJson(stillOnly: entity.isLivePhoto && !uploadVideo);

    final requiresWiFi = _shouldRequireWiFi(asset);

    return buildUploadTask(
      file,
      livePhotoContentIdentifier: CurrentPlatform.isOhos && uploadVideo
          ? ohosLivePhotoContentIdentifier(asset.id)
          : null,
      createdAt: asset.createdAt,
      modifiedAt: asset.updatedAt,
      originalFileName: originalFileName,
      taskId: asset.id,
      metadata: metadata,
      group: group,
      priority: priority,
      isFavorite: asset.isFavorite,
      requiresWiFi: requiresWiFi,
      // Visibility hidden on upload to prevent the server from running regular jobs on the live photo asset
      fields: uploadVideo ? {'visibility': api.AssetVisibility.hidden.toString()} : null,
      cloudId: uploadVideo ? null : asset.cloudId,
      adjustmentTime: uploadVideo ? null : asset.adjustmentTime?.toIso8601String(),
      latitude: uploadVideo ? null : asset.latitude?.toString(),
      longitude: uploadVideo ? null : asset.longitude?.toString(),
    );
  }

  @visibleForTesting
  Future<UploadTask?> getLivePhotoUploadTask(
    LocalAsset asset,
    String livePhotoVideoId, {
    String? contentIdentifier,
    File? embeddedPhoto,
  }) async {
    final entity = await _storageRepository.getAssetEntityForAsset(asset);
    if (entity == null) {
      return null;
    }

    final file = embeddedPhoto ?? await _storageRepository.getFileForAsset(asset.id);
    if (file == null) {
      return null;
    }

    final fields = {'livePhotoVideoId': livePhotoVideoId};

    final requiresWiFi = _shouldRequireWiFi(asset);
    var originalFileName = await _assetMediaRepository.getOriginalFilename(asset.id) ?? asset.name;
    if ((contentIdentifier != null || embeddedPhoto != null) && p.extension(originalFileName).isEmpty) {
      final extension = p.extension(file.path);
      originalFileName = p.setExtension(originalFileName, extension.isNotEmpty ? extension : p.extension(asset.name));
    }

    final uploadChecksum = embeddedPhoto == null ? null : await livePhotoFileChecksum(embeddedPhoto);
    return buildUploadTask(
      file,
      uploadChecksum: uploadChecksum,
      livePhotoContentIdentifier: contentIdentifier,
      createdAt: asset.createdAt,
      modifiedAt: asset.updatedAt,
      originalFileName: originalFileName,
      taskId: asset.id,
      metadata: UploadTaskMetadata(
        localAssetId: asset.id,
        isLivePhotos: false,
        livePhotoVideoId: livePhotoVideoId,
        checksum: uploadChecksum ?? asset.checksum,
      ).toJson(),
      fields: fields,
      group: kBackupLivePhotoGroup,
      priority: 0, // Highest priority to get upload immediately
      isFavorite: asset.isFavorite,
      requiresWiFi: requiresWiFi,
      cloudId: asset.cloudId,
      adjustmentTime: asset.adjustmentTime?.toIso8601String(),
      latitude: asset.latitude?.toString(),
      longitude: asset.longitude?.toString(),
    );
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

  Future<UploadTask> buildUploadTask(
    File file, {
    required String group,
    required DateTime createdAt,
    required DateTime modifiedAt,
    Map<String, String>? fields,
    String? originalFileName,
    String? taskId,
    String? metadata,
    int? priority,
    bool? isFavorite,
    bool requiresWiFi = true,
    String? cloudId,
    String? adjustmentTime,
    String? latitude,
    String? longitude,
    String? livePhotoContentIdentifier,
    String? uploadChecksum,
  }) async {
    final serverEndpoint = Store.get(StoreKey.serverEndpoint);
    final url = Uri.parse('$serverEndpoint/assets').toString();
    final headers = _buildUploadHeaders(url);
    if (uploadChecksum != null) {
      headers['x-immich-checksum'] = uploadChecksum;
    }
    final (baseDirectory, directory, filename) = uploadChecksum == null
        ? await Task.split(filePath: file.path)
        : (BaseDirectory.root, p.dirname(file.path), p.basename(file.path));
    final fieldsMap = {
      'filename': originalFileName ?? filename,
      'fileCreatedAt': createdAt.toUtc().toIso8601String(),
      'fileModifiedAt': modifiedAt.toUtc().toIso8601String(),
      'isFavorite': isFavorite?.toString() ?? 'false',
      'duration': '0',
      ...?fields,
      if ((CurrentPlatform.isIOS || Platform.operatingSystem == 'ohos') && cloudId != null)
        'metadata': jsonEncode([
          RemoteAssetMetadataItem(
            key: RemoteAssetMetadataKey.mobileApp,
            value: RemoteAssetMobileAppMetadata(
              cloudId: cloudId,
              createdAt: createdAt.toIso8601String(),
              adjustmentTime: adjustmentTime,
              latitude: latitude,
              longitude: longitude,
            ),
          ),
        ]),
    };

    final task = UploadTask(
      taskId: taskId,
      displayName: originalFileName ?? filename,
      httpRequestMethod: 'POST',
      url: url,
      headers: headers,
      filename: filename,
      fields: fieldsMap,
      baseDirectory: baseDirectory,
      directory: directory,
      fileField: 'assetData',
      metaData: metadata ?? '',
      group: group,
      requiresWiFi: requiresWiFi,
      priority: priority ?? 5,
      updates: Updates.statusAndProgress,
      retries: 3,
    );
    return withOhosLivePhotoSidecar(task, file.path, livePhotoContentIdentifier);
  }

  Map<String, String> _buildUploadHeaders(String url) {
    if (Platform.operatingSystem == 'ohos') {
      return ApiService.getAuthenticatedRequestHeaders(url);
    }

    return ApiService.getRequestHeaders();
  }
}
