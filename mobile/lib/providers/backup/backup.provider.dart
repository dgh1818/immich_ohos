import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/extensions/string_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/platform/background_worker_lock_api.g.dart';
import 'package:immich_mobile/platform/native_sync_api_ohos.g.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';
import 'package:immich_mobile/providers/infrastructure/platform.provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/providers/sync_status.provider.dart';
import 'package:immich_mobile/providers/user.provider.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:immich_mobile/utils/upload_speed_calculator.dart';
import 'package:logging/logging.dart';

part 'backup.provider.freezed.dart';

@freezed
abstract class UploadStatus with _$UploadStatus {
  const factory UploadStatus({
    required String taskId,
    required String filename,
    required double progress,
    required int fileSize,
    required String networkSpeedAsString,
    bool? isFailed,
    String? error,
    String? motionStage,
    DateTime? motionDeadline,
  }) = _UploadStatus;
}

enum BackupError { none, syncFailed }

@freezed
abstract class BackupState with _$BackupState {
  const BackupState._();

  const factory BackupState({
    required int totalCount,
    required int backupCount,
    required int remainderCount,
    required int processingCount,
    @Default(0) int weakMatchedCount,
    @Default(0) int weakMatchedProcessingCount,
    required bool isSyncing,
    @Default(BackupError.none) BackupError error,
    required Map<String, UploadStatus> uploadItems,
    @Default({}) Map<String, double> iCloudDownloadProgress,
  }) = _BackupState;

  int get errorCount => uploadItems.values.where((item) => item.isFailed == true).length;
}

final backupProvider = StateNotifierProvider<BackupNotifier, BackupState>((ref) {
  return BackupNotifier(
    ref.watch(foregroundUploadServiceProvider),
    ref.watch(backgroundUploadServiceProvider),
    UploadSpeedManager(),
    ref,
  );
});

class BackupNotifier extends StateNotifier<BackupState> {
  BackupNotifier(this._foregroundUploadService, this._backgroundUploadService, this._uploadSpeedManager, [this._ref])
    : _nativeSyncApi = _ref?.read(nativeSyncApiProvider) ?? NativeSyncApiOhos(),
      super(
        const BackupState(
          totalCount: 0,
          backupCount: 0,
          remainderCount: 0,
          processingCount: 0,
          isSyncing: false,
          uploadItems: {},
          error: BackupError.none,
        ),
      ) {
    _backgroundStatusSubscription = _backgroundUploadService.taskStatusStream.listen(_handleBackgroundTaskStatusUpdate);
    _backgroundProgressSubscription = _backgroundUploadService.taskProgressStream.listen(
      _handleBackgroundTaskProgressUpdate,
    );
  }

  final ForegroundUploadService _foregroundUploadService;
  final BackgroundUploadService _backgroundUploadService;
  final UploadSpeedManager _uploadSpeedManager;
  final Ref? _ref;
  final NativeSyncApiOhos _nativeSyncApi;
  Completer<void>? _cancelToken;
  Completer<void>? _foregroundRunFinished;
  StreamSubscription<TaskStatusUpdate>? _backgroundStatusSubscription;
  StreamSubscription<TaskProgressUpdate>? _backgroundProgressSubscription;
  bool _backgroundEnqueueCompleted = false;
  String? _pendingRescanUserId;
  String? _rescanOnNativeDrainUserId;
  bool _checkingNativeDrain = false;
  bool _rescanSuspended = false;

  final _logger = Logger("BackupNotifier");
  static const String _ohosBackupTitle = '正在上传媒体';
  static final _ohosUploadLock = BackgroundWorkerLockApi(messageChannelSuffix: 'backupUpload');
  final _ohosUploadProgress = <String, double>{};

  Future<List<Task>> _getActiveBackupTasks({bool includeLivePhotos = true}) async => [
    ...await _backgroundUploadService.getActiveTasks(kBackupGroup),
    if (includeLivePhotos) ...await _backgroundUploadService.getActiveTasks(kBackupLivePhotoGroup),
  ];

  Future<void> _withOhosUploadLock(Future<void> Function() upload, [Completer<void>? cancelToken]) async {
    if (!CurrentPlatform.isOhos) {
      return upload();
    }
    while (mounted && cancelToken?.isCompleted != true) {
      try {
        await _ohosUploadLock.lock();
      } on PlatformException catch (error) {
        if (error.code != 'backup-busy') {
          rethrow;
        }
        // The scheduler can skip this run. The foreground waits for the active uploader.
        if (cancelToken == null) {
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
        continue;
      }
      try {
        if (mounted && cancelToken?.isCompleted != true) {
          await upload();
        }
      } finally {
        await _ohosUploadLock.unlock();
      }
      return;
    }
  }

  Future<void> _startOhosBackgroundTransfer() async {
    if (!CurrentPlatform.isOhos) {
      return;
    }
    _logger.info('Requesting OHOS DATA_TRANSFER long-running task');
    try {
      final notificationId = await _nativeSyncApi.startBackgroundTransfer();
      if (notificationId >= 0) {
        _logger.info('OHOS DATA_TRANSFER long-running task started: notificationId=$notificationId');
      } else {
        _logger.warning(
          'OHOS DATA_TRANSFER request returned no active notification (id=$notificationId); continuing upload without a long-running task',
        );
      }
    } catch (error, stack) {
      // Keep the upload path alive if the OHOS long-running task cannot start.
      _logger.warning(
        'OHOS DATA_TRANSFER long-running task request failed; continuing upload without it',
        error,
        stack,
      );
    }
  }

  Future<void> _stopOhosBackgroundTransfer() async {
    if (!CurrentPlatform.isOhos || !mounted || _cancelToken != null) {
      return;
    }
    // HashService owns the continuous task while hashing is active.
    if (_ref?.read(syncStatusProvider).isHashing == true) {
      return;
    }
    try {
      if ((await _getActiveBackupTasks()).isNotEmpty) {
        return;
      }
      if (!mounted || _cancelToken != null || _ref?.read(syncStatusProvider).isHashing == true) {
        return;
      }
      await _nativeSyncApi.stopBackgroundTransfer();
      _logger.info('OHOS DATA_TRANSFER long-running task stopped');
    } catch (error, stack) {
      // Ignore cleanup failures on OHOS.
      _logger.warning('Stopping OHOS DATA_TRANSFER long-running task failed', error, stack);
    }
  }

  void _updateOhosBackgroundTransferProgress(String taskId, String filename, [double? progress]) {
    if (!CurrentPlatform.isOhos) {
      return;
    }
    if (progress == null || progress < 0) {
      _ohosUploadProgress.remove(taskId);
    } else {
      _ohosUploadProgress[taskId] = progress.clamp(0.0, 1.0);
    }
    final total = state.totalCount > 0
        ? state.totalCount - state.weakMatchedCount
        : state.backupCount + state.remainderCount - state.weakMatchedCount;
    if (total > 0) {
      final assets = _ohosUploadProgress.values.fold(state.backupCount.toDouble(), (sum, value) => sum + value);
      final percent = (assets * 100 / total).clamp(0.0, state.remainderCount > state.weakMatchedCount ? 99.0 : 100.0);
      unawaited(
        _nativeSyncApi
            .updateBackgroundTransferProgress(percent, _ohosBackupTitle, filename)
            .catchError((Object error) => _logger.fine('Updating OHOS backup progress failed', error)),
      );
    }
  }

  void _handleBackgroundTaskStatusUpdate(TaskStatusUpdate update) {
    if (!mounted) {
      _logger.warning("Skip _handleBackgroundTaskStatusUpdate: notifier disposed");
      return;
    }
    final taskId = update.task.taskId;
    final isOhos = CurrentPlatform.isOhos;
    final isBackup = update.task.group == kBackupGroup || update.task.group == kBackupLivePhotoGroup;
    var isLivePhotoVideo = false;
    var stillOnly = false;
    if (isOhos && isBackup && update.status == TaskStatus.complete && update.task.metaData.isNotEmpty) {
      try {
        final data = jsonDecode(update.task.metaData) as Map<String, dynamic>;
        isLivePhotoVideo = UploadTaskMetadata.fromMap(data).isLivePhotos;
        stillOnly = data['stillOnly'] == true;
      } catch (_) {
        // Older upload tasks may not have valid metadata.
      }
    }
    switch (update.status) {
      case TaskStatus.complete:
        if (stillOnly) {
          _handleForegroundBackupError(taskId, StaticTranslations.instance.ohos_backup_still_only, stillUploaded: true);
          break;
        }
        final isBackedUp = isOhos
            ? isBackup && !isLivePhotoVideo && state.remainderCount > 0
            : update.task.group == kBackupGroup;
        if (isBackedUp && update.responseStatusCode == 201) {
          state = state.copyWith(backupCount: state.backupCount + 1, remainderCount: state.remainderCount - 1);
        }
        final completedItem = state.uploadItems[taskId];
        if (completedItem != null) {
          Future.delayed(const Duration(milliseconds: 1000), () {
            if (mounted && identical(state.uploadItems[taskId], completedItem)) {
              _removeUploadItem(taskId);
            }
          });
        }
        break;
      case TaskStatus.failed:
        if (update.exception?.description == 'Delayed or retried enqueue failed') {
          _removeUploadItem(taskId);
          break;
        }
        final currentItem = state.uploadItems[taskId];
        if (currentItem == null) {
          break;
        }
        String? error;
        final exception = update.exception;
        if (exception is TaskHttpException) {
          final message = tryJsonDecode(exception.description)?['message'] as String?;
          if (message != null) {
            error = "${exception.exceptionType}, response code ${exception.httpResponseCode}: $message";
          }
        }
        error ??= update.exception?.toString();
        state = state.copyWith(
          uploadItems: {
            ...state.uploadItems,
            taskId: currentItem.copyWith(isFailed: true, error: error),
          },
        );
        _logger.fine("Upload failed for taskId: $taskId, exception: ${update.exception}");
        break;
      case TaskStatus.canceled:
        _removeUploadItem(taskId);
        break;
      default:
        break;
    }

    if (isOhos && isBackup && update.status.isFinalState) {
      final name = update.task.displayName.isNotEmpty ? update.task.displayName : update.task.filename;
      _updateOhosBackgroundTransferProgress(taskId, name);
      if (_backgroundEnqueueCompleted && !isLivePhotoVideo) {
        unawaited(Future<void>.delayed(const Duration(milliseconds: 300), _stopOhosBackgroundTransfer));
      }
    }
    if (isBackup && update.status.isFinalState && _rescanOnNativeDrainUserId != null) {
      unawaited(_rescanAfterNativeQueueDrain());
    }
  }

  Future<void> _rescanAfterNativeQueueDrain() async {
    if (_checkingNativeDrain) {
      return;
    }
    _checkingNativeDrain = true;
    try {
      // Native status callbacks can arrive before the task disappears from
      // the downloader's active-task list.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final userId = _rescanOnNativeDrainUserId;
      if (userId == null || !_canRescan(userId)) {
        return;
      }
      if ((await _getActiveBackupTasks()).isNotEmpty || _backgroundUploadService.hasPendingLivePhotos) {
        return;
      }
      _rescanOnNativeDrainUserId = null;
      await requestRescanAfterSync(userId);
    } catch (error, stack) {
      _logger.warning('Could not recheck backup after native queue drained', error, stack);
    } finally {
      _checkingNativeDrain = false;
    }
  }

  void _handleBackgroundTaskProgressUpdate(TaskProgressUpdate update) {
    if (!mounted) {
      _logger.warning("Skip _handleBackgroundTaskProgressUpdate: notifier disposed");
      return;
    }
    final taskId = update.task.taskId;
    final filename = update.task.displayName;
    final currentItem = state.uploadItems[taskId];
    if (currentItem != null) {
      if (currentItem.isFailed == true && update.progress >= 1) return;
      if (update.progress == progressCanceled) {
        _removeUploadItem(taskId);
        return;
      }
      state = state.copyWith(
        uploadItems: {
          ...state.uploadItems,
          taskId: update.hasExpectedFileSize
              ? currentItem.copyWith(
                  isFailed: false,
                  error: null,
                  progress: update.progress,
                  fileSize: update.expectedFileSize,
                  networkSpeedAsString: update.networkSpeedAsString,
                )
              : currentItem.copyWith(progress: update.progress, isFailed: false, error: null),
        },
      );
    } else {
      state = state.copyWith(
        uploadItems: {
          ...state.uploadItems,
          taskId: UploadStatus(
            taskId: taskId,
            filename: filename,
            progress: update.progress,
            fileSize: update.expectedFileSize,
            networkSpeedAsString: update.networkSpeedAsString,
          ),
        },
      );
    }

    if (update.task.group == kBackupGroup || update.task.group == kBackupLivePhotoGroup) {
      _updateOhosBackgroundTransferProgress(
        taskId,
        filename.isEmpty ? update.task.filename : filename,
        update.progress,
      );
    }
  }

  /// Remove upload item from state
  void _removeUploadItem(String taskId) {
    if (!mounted) {
      _logger.warning("Skip _removeUploadItem: notifier disposed");
      return;
    }
    if (state.uploadItems.containsKey(taskId)) {
      final updatedItems = Map<String, UploadStatus>.from(state.uploadItems);
      updatedItems.remove(taskId);
      state = state.copyWith(uploadItems: updatedItems);
    }
  }

  Future<void> getBackupStatus(String userId) async {
    if (!mounted) {
      _logger.warning("Skip getBackupStatus (pre-call): notifier disposed");
      return;
    }
    final counts = await _foregroundUploadService.getBackupCounts(userId);
    final weakCounts = await _foregroundUploadService.getWeakMatchedCounts(userId);
    if (!mounted) {
      _logger.warning("Skip getBackupStatus (post-call): notifier disposed");
      return;
    }

    state = state.copyWith(
      totalCount: counts.total,
      backupCount: counts.total - counts.remainder,
      remainderCount: counts.remainder,
      processingCount: counts.processing,
      weakMatchedCount: weakCounts.matched,
      weakMatchedProcessingCount: weakCounts.processing,
    );
  }

  void updateError(BackupError error) {
    if (!mounted) {
      _logger.warning("Skip updateError: notifier disposed");
      return;
    }
    state = state.copyWith(error: error);
  }

  void updateSyncing(bool isSyncing) {
    state = state.copyWith(isSyncing: isSyncing);
  }

  Future<void> startForegroundBackup(String userId, {bool remoteSyncComplete = false}) =>
      _startForegroundBackup(userId, remoteSyncComplete: remoteSyncComplete);

  Future<void> retryOhosUpload(String taskId) async {
    final userId = _ref?.read(currentUserProvider)?.id;
    if (!CurrentPlatform.isOhos || userId == null || _rescanSuspended) return;
    await _foregroundRunFinished?.future;
    if (!mounted || _rescanSuspended || _ref?.read(currentUserProvider)?.id != userId) return;
    final synced = _ref?.read(syncStatusProvider).remoteSyncStatus == SyncStatus.success;
    await _startForegroundBackup(userId, remoteSyncComplete: synced, retryId: taskId);
  }

  Future<void> _startForegroundBackup(
    String userId, {
    String? retryId,
    required bool remoteSyncComplete,
    bool recheckAfterNativeTasks = false,
  }) async {
    if (_foregroundRunFinished != null) {
      _logger.info("Skip startForegroundBackup: backup is already starting or running");
      return;
    }

    _backgroundEnqueueCompleted = false;
    state = state.copyWith(error: BackupError.none);

    // A pause during the recount below nulls _cancelToken, so the run keeps its own reference.
    final cancelToken = Completer<void>();
    final runFinished = Completer<void>();
    _cancelToken = cancelToken;
    _foregroundRunFinished = runFinished;

    try {
      await _withOhosUploadLock(
        () => _uploadForeground(userId, cancelToken, remoteSyncComplete, recheckAfterNativeTasks, retryId),
        cancelToken,
      );
    } finally {
      final ownsSlot = identical(_cancelToken, cancelToken);
      if (ownsSlot) {
        _cancelToken = null;
      }
      await _stopOhosBackgroundTransfer();
      if (identical(_foregroundRunFinished, runFinished)) {
        _foregroundRunFinished = null;
        final pendingUserId = _pendingRescanUserId;
        _pendingRescanUserId = null;
        if (pendingUserId != null && _canRescan(pendingUserId)) {
          unawaited(_startForegroundBackup(pendingUserId, remoteSyncComplete: true, recheckAfterNativeTasks: true));
        }
      }
      runFinished.complete();
    }
  }

  bool _canRescan(String userId) {
    if (!mounted || _rescanSuspended) {
      return false;
    }
    final ref = _ref;
    if (ref == null) {
      return true;
    }
    if (ref.read(currentUserProvider)?.id != userId || !ref.read(appConfigProvider).backup.enabled) {
      return false;
    }
    final lifecycle = SchedulerBinding.instance.lifecycleState;
    return CurrentPlatform.isOhos ||
        lifecycle == null ||
        lifecycle == AppLifecycleState.resumed ||
        lifecycle == AppLifecycleState.inactive;
  }

  void suspendRescansForSettingsChange() {
    _rescanSuspended = true;
    _pendingRescanUserId = null;
    _rescanOnNativeDrainUserId = null;
  }

  void resumeRescansAfterSettingsChange() => _rescanSuspended = false;

  /// Called after a complete remote sync or a matching-setting change.
  /// If a backup is already running, re-evaluate once it finishes.
  Future<void> requestRescanAfterSync(String userId) async {
    if (!_canRescan(userId)) {
      return;
    }
    if (_foregroundRunFinished != null) {
      _pendingRescanUserId = userId;
      return;
    }
    await _startForegroundBackup(userId, remoteSyncComplete: true, recheckAfterNativeTasks: true);
  }

  Future<void> _uploadForeground(
    String userId,
    Completer<void> cancelToken,
    bool remoteSyncComplete,
    bool recheckAfterNativeTasks,
    String? retryId,
  ) async {
    // TODO: Once the tmp cleanup is fixed, revert this and handle it differently.
    // Since we clean up tmp files whenever a foreground upload starts, we need to cancel ongoing background uploads.
    if (CurrentPlatform.isIOS) {
      await _backgroundUploadService.cancel();
    }

    // Re-baseline the counters against the same DB read that feeds this run's candidate list,
    // otherwise a resume counts duplicate successes against the old baseline (#26215).
    await getBackupStatus(userId);
    if (cancelToken.isCompleted || !mounted) {
      return;
    }
    if (CurrentPlatform.isOhos || Platform.isIOS) {
      final matchVideos = await _backgroundUploadService.externalVideoMatchingEnabled();
      final matchPhotos = await _backgroundUploadService.externalPhotoMatchingEnabled();
      final externalMatching = matchVideos || matchPhotos;
      if (externalMatching && retryId != null && !remoteSyncComplete) {
        _handleForegroundBackupError(retryId, StaticTranslations.instance.backup_error_sync_failed);
        return;
      }
      if (externalMatching && retryId == null) {
        if (!remoteSyncComplete) {
          if (matchVideos) {
            await _backgroundUploadService.cancelQueuedVideoTasks();
          }
          if (matchPhotos) {
            await _backgroundUploadService.cancelQueuedPhotoTasks();
          }
          _logger.warning('Remote sync is incomplete; deferring external media matching');
          return;
        }
        if (matchVideos) {
          await _backgroundUploadService.cancelWeakMatchedVideoTasks(userId);
        }
        if (matchPhotos) {
          await _backgroundUploadService.cancelWeakMatchedPhotoTasks(userId);
        }
      }
      await _startOhosBackgroundTransfer();
      final tasks = await _getActiveBackupTasks();
      if (cancelToken.isCompleted || !mounted) {
        return;
      }
      if (tasks.isNotEmpty && (retryId == null || tasks.any((task) => task.taskId == retryId))) {
        if (retryId == null && (externalMatching || recheckAfterNativeTasks)) {
          _rescanOnNativeDrainUserId = userId;
          // Also handle a queue that empties between the read and resume.
          unawaited(_rescanAfterNativeQueueDrain());
        }
        _backgroundEnqueueCompleted = true;
        _logger.info("Skip startForegroundBackup: resumed existing background upload tasks");
        return _backgroundUploadService.resume();
      }
    }

    return _foregroundUploadService.uploadCandidates(
      userId,
      cancelToken,
      onlyId: retryId,
      remoteSyncComplete: remoteSyncComplete,
      callbacks: UploadCallbacks(
        onMotionStage: (id, label, deadline) {
          if (!mounted || cancelToken.isCompleted) {
            return;
          }
          state = state.copyWith(
            uploadItems: {
              ...state.uploadItems,
              id: UploadStatus(
                taskId: id,
                filename: Uri.tryParse(id)?.pathSegments.lastOrNull ?? id,
                progress: 0,
                fileSize: 0,
                networkSpeedAsString: '',
                motionStage: label,
                motionDeadline: deadline,
              ),
            },
          );
        },
        onProgress: _handleForegroundBackupProgress,
        onSuccess: _handleForegroundBackupSuccess,
        onError: _handleForegroundBackupError,
        onStillUploaded: (id, message) => _handleForegroundBackupError(id, message, stillUploaded: true),
        onICloudProgress: _handleICloudProgress,
      ),
    );
  }

  Future<void> stopForegroundBackup({String reason = "backup stopped"}) async {
    _pendingRescanUserId = null;
    _rescanOnNativeDrainUserId = null;
    if (_cancelToken != null) {
      _logger.info("Foreground backup cancelled: $reason");
    }
    if (_cancelToken != null && !_cancelToken!.isCompleted) {
      _cancelToken!.complete();
    }
    _cancelToken = null;
    _ohosUploadProgress.clear();
    _uploadSpeedManager.clear();
    state = state.copyWith(uploadItems: {}, iCloudDownloadProgress: {});
    unawaited(_stopOhosBackgroundTransfer());
  }

  /// Wait for the cancelled upload loop to release its slot before restarting.
  Future<void> waitForForegroundBackupToStop() async => _foregroundRunFinished?.future;

  void _handleICloudProgress(String localAssetId, double progress) {
    state = state.copyWith(iCloudDownloadProgress: {...state.iCloudDownloadProgress, localAssetId: progress});

    if (progress >= 1.0) {
      Future.delayed(const Duration(milliseconds: 250), () {
        final updatedProgress = Map<String, double>.from(state.iCloudDownloadProgress);
        updatedProgress.remove(localAssetId);
        state = state.copyWith(iCloudDownloadProgress: updatedProgress);
      });
    }
  }

  void _handleForegroundBackupProgress(String localAssetId, String filename, int bytes, int totalBytes) {
    if (_cancelToken == null) {
      return;
    }

    final progress = totalBytes > 0 ? bytes / totalBytes : 0.0;
    final networkSpeedAsString = _uploadSpeedManager.updateProgress(localAssetId, bytes, totalBytes);
    final currentItem = state.uploadItems[localAssetId];
    if (currentItem != null) {
      state = state.copyWith(
        uploadItems: {
          ...state.uploadItems,
          localAssetId: currentItem.copyWith(
            isFailed: false,
            error: null,
            motionStage: null,
            motionDeadline: null,
            filename: filename,
            progress: progress,
            fileSize: totalBytes,
            networkSpeedAsString: networkSpeedAsString,
          ),
        },
      );
    } else {
      state = state.copyWith(
        uploadItems: {
          ...state.uploadItems,
          localAssetId: UploadStatus(
            taskId: localAssetId,
            filename: filename,
            progress: progress,
            fileSize: totalBytes,
            networkSpeedAsString: networkSpeedAsString,
          ),
        },
      );
    }

    if (totalBytes > 0) {
      _updateOhosBackgroundTransferProgress(localAssetId, filename.isEmpty ? localAssetId : filename, progress);
    }
  }

  void _handleForegroundBackupSuccess(String localAssetId, String remoteAssetId) {
    if (!mounted) {
      _logger.warning("Skip _handleForegroundBackupSuccess: notifier disposed");
      return;
    }
    final item = state.uploadItems[localAssetId];
    if (CurrentPlatform.isOhos && item != null && (item.isFailed == true || item.progress < 1)) {
      state = state.copyWith(
        uploadItems: {...state.uploadItems, localAssetId: item.copyWith(progress: 1, isFailed: false, error: null)},
      );
    }
    final completed = state.uploadItems[localAssetId];
    state = state.copyWith(backupCount: state.backupCount + 1, remainderCount: state.remainderCount - 1);
    _updateOhosBackgroundTransferProgress(localAssetId, state.uploadItems[localAssetId]?.filename ?? localAssetId);
    _uploadSpeedManager.removeTask(localAssetId);

    Future.delayed(const Duration(milliseconds: 1000), () {
      if (mounted && identical(state.uploadItems[localAssetId], completed)) _removeUploadItem(localAssetId);
    });
  }

  void _handleForegroundBackupError(String localAssetId, String errorMessage, {bool stillUploaded = false}) {
    final currentItem = state.uploadItems[localAssetId];
    _updateOhosBackgroundTransferProgress(localAssetId, currentItem?.filename ?? localAssetId);
    if (currentItem != null) {
      state = state.copyWith(
        uploadItems: {
          ...state.uploadItems,
          localAssetId: currentItem.copyWith(
            isFailed: true,
            error: errorMessage,
            progress: stillUploaded ? 1.0 : currentItem.progress,
          ),
        },
      );
    } else {
      state = state.copyWith(
        uploadItems: {
          ...state.uploadItems,
          localAssetId: UploadStatus(
            taskId: localAssetId,
            filename: CurrentPlatform.isOhos
                ? Uri.tryParse(localAssetId)?.pathSegments.lastOrNull ?? localAssetId
                : 'Unknown',
            progress: stillUploaded ? 1.0 : 0,
            fileSize: 0,
            networkSpeedAsString: '',
            isFailed: true,
            error: errorMessage,
          ),
        },
      );
    }

    _uploadSpeedManager.removeTask(localAssetId);
  }

  Future<void> startBackupWithURLSession(String userId, Future<bool> remoteSync, [Completer<void>? cancellation]) =>
      _withOhosUploadLock(() async {
        await _resumeOrEnqueueBackup(userId, remoteSync, cancellation);
        if (CurrentPlatform.isOhos && cancellation != null) {
          // The transfer runs in this process. A Live Photo completion can enqueue its still image.
          while (mounted && !cancellation.isCompleted) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
            if (!mounted ||
                cancellation.isCompleted ||
                ((await _getActiveBackupTasks()).isEmpty && !_backgroundUploadService.hasPendingLivePhotos)) {
              break;
            }
          }
        }
      });

  Future<void> _resumeOrEnqueueBackup(String userId, Future<bool> remoteSync, Completer<void>? cancellation) async {
    bool shouldStop() => !mounted || cancellation?.isCompleted == true;
    if (shouldStop()) {
      _logger.warning("Skip handleBackupResume (pre-call): notifier disposed");
      return;
    }
    _logger.info("Start background backup sequence");
    state = state.copyWith(error: BackupError.none);
    var syncCompleted = false;
    final matchVideos = await _backgroundUploadService.externalVideoMatchingEnabled();
    final matchPhotos = await _backgroundUploadService.externalPhotoMatchingEnabled();
    if (matchVideos || matchPhotos) {
      // The cached match set may be stale until this sync finishes. Defer all
      // queued videos while it is pending; the post-sync candidate query can
      // restore those that do not match. Do not interrupt an ongoing upload
      // when the sync has already completed successfully.
      bool? syncResult;
      final observedSync = remoteSync.then(
        (result) => syncResult = result,
        onError: (Object error, StackTrace stack) {
          _logger.warning('Remote sync failed before external media matching', error, stack);
          syncResult = false;
          return false;
        },
      );
      // Allow an already-completed sync future to publish its result before
      // deciding whether queued videos need to be deferred.
      await Future<void>.value();
      if (shouldStop()) {
        return;
      }
      if (syncResult != true) {
        if (matchVideos) {
          await _backgroundUploadService.cancelQueuedVideoTasks();
        }
        if (matchPhotos) {
          await _backgroundUploadService.cancelQueuedPhotoTasks();
        }
      }
      if (shouldStop()) {
        return;
      }
      syncCompleted = await observedSync;
      if (!syncCompleted || shouldStop()) {
        _logger.warning('Remote sync did not complete; deferring external media matching');
        return;
      }
      if (matchVideos) {
        await _backgroundUploadService.cancelWeakMatchedVideoTasks(userId);
      }
      if (matchPhotos) {
        await _backgroundUploadService.cancelWeakMatchedPhotoTasks(userId);
      }
    }
    if (shouldStop()) {
      return;
    }
    final tasks = await _getActiveBackupTasks(includeLivePhotos: CurrentPlatform.isOhos);
    if (shouldStop()) {
      _logger.warning("Skip handleBackupResume (post-call): notifier disposed");
      return;
    }
    _logger.info("Found ${tasks.length} pending tasks");

    if (tasks.isEmpty) {
      if ((!syncCompleted && !await remoteSync) || shouldStop()) {
        _logger.warning("Remote sync did not complete successfully, skipping new upload");
        return;
      }
      _logger.info("No pending tasks, starting new upload");
      return _backgroundUploadService.uploadBackupCandidates(
        userId,
        remoteSyncComplete: true,
        cancellation: CurrentPlatform.isOhos ? cancellation : null,
      );
    }

    _logger.info("Resuming upload ${tasks.length} assets");
    return _backgroundUploadService.resume();
  }

  @override
  void dispose() {
    _backgroundStatusSubscription?.cancel();
    _backgroundProgressSubscription?.cancel();
    super.dispose();
  }
}

final backupCandidateProvider = FutureProvider.autoDispose<List<LocalAsset>>((ref) {
  final user = ref.watch(currentUserProvider);
  if (user == null) {
    return [];
  }

  return ref.read(foregroundUploadServiceProvider).getBackupCandidates(user.id, onlyHashed: false);
});

final candidateBackupAlbumInfoProvider = FutureProvider.autoDispose.family<List<LocalAlbum>, String>((ref, assetId) {
  return ref
      .read(driftProvider)
      .localAssetRepository
      .getSourceAlbums(assetId, backupSelection: BackupSelection.selected);
});
