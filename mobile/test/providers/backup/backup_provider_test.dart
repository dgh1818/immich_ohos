import 'dart:async';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/providers/backup/backup.provider.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:immich_mobile/utils/upload_speed_calculator.dart';
import 'package:mocktail/mocktail.dart';

class MockForegroundUploadService extends Mock implements ForegroundUploadService {}

class MockBackgroundUploadService extends Mock implements BackgroundUploadService {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MockForegroundUploadService foregroundUploadService;
  late MockBackgroundUploadService backgroundUploadService;
  late BackupNotifier notifier;

  setUpAll(() {
    registerFallbackValue(Completer<void>());
    registerFallbackValue(const UploadCallbacks());
  });

  setUp(() {
    foregroundUploadService = MockForegroundUploadService();
    backgroundUploadService = MockBackgroundUploadService();
    when(() => backgroundUploadService.taskStatusStream).thenAnswer((_) => const Stream.empty());
    when(() => backgroundUploadService.taskProgressStream).thenAnswer((_) => const Stream.empty());
    when(() => backgroundUploadService.externalVideoMatchingEnabled()).thenAnswer((_) async => false);
    when(() => backgroundUploadService.externalPhotoMatchingEnabled()).thenAnswer((_) async => false);
    when(
      () => foregroundUploadService.getWeakMatchedCounts(any()),
    ).thenAnswer((_) async => (matched: 0, processing: 0));
    notifier = BackupNotifier(foregroundUploadService, backgroundUploadService, UploadSpeedManager());
    addTearDown(() {
      if (notifier.mounted) {
        notifier.dispose();
      }
    });
  });

  void mockCounts({required int total, required int remainder, int processing = 0}) {
    when(
      () => foregroundUploadService.getBackupCounts('user-1'),
    ).thenAnswer((_) async => (total: total, remainder: remainder, processing: processing));
  }

  // Drives a backup run so we can grab the onSuccess callback the notifier wires up.
  Future<void Function(String, String)> startAndCaptureOnSuccess() async {
    void Function(String, String)? onSuccess;
    when(
      () => foregroundUploadService.uploadCandidates(
        any(),
        any(),
        callbacks: any(named: 'callbacks'),
        remoteSyncComplete: any(named: 'remoteSyncComplete'),
      ),
    ).thenAnswer((invocation) async {
      onSuccess = (invocation.namedArguments[#callbacks] as UploadCallbacks).onSuccess;
    });
    await notifier.startForegroundBackup('user-1');
    return onSuccess!;
  }

  test('OHOS hands off between foreground and scheduled backup without sending the same batch twice', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final worker = BackupNotifier(foregroundUploadService, backgroundUploadService, UploadSpeedManager());
    addTearDown(worker.dispose);
    var locked = false;
    var transferStarts = 0;
    final percentages = <double>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    void mockNative(String method, List<Object?> Function(Object?) reply) {
      final channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.immich_mobile.$method',
        const StandardMessageCodec(),
      );
      messenger.setMockDecodedMessageHandler(channel, (args) async => reply(args));
      addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
    }

    mockNative('BackgroundWorkerLockApi.lock.backupUpload', (_) {
      if (locked) {
        return ['backup-busy', null, null];
      }
      locked = true;
      return [null];
    });
    mockNative('BackgroundWorkerLockApi.unlock.backupUpload', (_) {
      locked = false;
      return [null];
    });
    mockNative('NativeSyncApiOhos.startBackgroundTransfer', (_) => [++transferStarts]);
    mockNative('NativeSyncApiOhos.stopBackgroundTransfer', (_) => [null]);
    mockNative('NativeSyncApiOhos.updateBackgroundTransferProgress', (args) {
      percentages.add((args! as List<Object?>).first! as double);
      return [null];
    });

    mockCounts(total: 2, remainder: 2);
    when(() => backgroundUploadService.getActiveTasks(any())).thenAnswer((_) async => []);
    when(
      () => foregroundUploadService.uploadCandidates(
        any(),
        any(),
        callbacks: any(named: 'callbacks'),
        remoteSyncComplete: any(named: 'remoteSyncComplete'),
      ),
    ).thenAnswer((call) async {
      await worker.startBackupWithURLSession('user-1', Future.value(true));
      final callbacks = call.namedArguments[#callbacks] as UploadCallbacks;
      callbacks.onProgress!('a', 'a.jpg', 80, 100);
      callbacks.onProgress!('b', 'b.jpg', 10, 100);
      callbacks.onSuccess!('a', 'remote-a');
    });
    await notifier.startForegroundBackup('user-1');
    expect(percentages, [40.0, 45.0, closeTo(55.0, 1e-9)]);
    expect(locked, isFalse);

    when(() => backgroundUploadService.getActiveTasks(kBackupLivePhotoGroup)).thenAnswer(
      (_) async => [UploadTask(url: 'https://example.invalid', filename: 'still.jpg', group: kBackupLivePhotoGroup)],
    );
    when(() => backgroundUploadService.resume()).thenAnswer((_) async {});
    await worker.startBackupWithURLSession('user-1', Future.value(true));
    verify(() => backgroundUploadService.resume()).called(1);
    verifyNever(
      () => backgroundUploadService.uploadBackupCandidates(any(), remoteSyncComplete: any(named: 'remoteSyncComplete')),
    );
    expect(transferStarts, 1);
    expect(locked, isFalse);
  });

  test('pending sync defers every queued video before considering refreshed matches', () async {
    final remoteSync = Completer<bool>();
    final cancel = Completer<void>();
    when(() => backgroundUploadService.externalVideoMatchingEnabled()).thenAnswer((_) async => true);
    when(() => backgroundUploadService.cancelQueuedVideoTasks()).thenAnswer((_) => cancel.future);
    when(() => backgroundUploadService.cancelWeakMatchedVideoTasks('user-1')).thenAnswer((_) async {});
    when(() => backgroundUploadService.getActiveTasks(kBackupGroup)).thenAnswer((_) async => []);
    when(
      () => backgroundUploadService.uploadBackupCandidates('user-1', remoteSyncComplete: true),
    ).thenAnswer((_) async {});

    final backup = notifier.startBackupWithURLSession('user-1', remoteSync.future);
    await pumpEventQueue();
    verify(() => backgroundUploadService.cancelQueuedVideoTasks()).called(1);
    verifyNever(() => backgroundUploadService.cancelWeakMatchedVideoTasks(any()));
    verifyNever(() => backgroundUploadService.resume());

    // Even if synchronization finishes first, uploads cannot resume until the
    // cancellation request itself has finished.
    remoteSync.complete(true);
    await pumpEventQueue();
    verifyNever(() => backgroundUploadService.uploadBackupCandidates(any(), remoteSyncComplete: true));
    cancel.complete();
    await backup;
    verify(() => backgroundUploadService.cancelWeakMatchedVideoTasks('user-1')).called(1);
    verify(() => backgroundUploadService.uploadBackupCandidates('user-1', remoteSyncComplete: true)).called(1);
  });

  test('failed sync keeps canceled videos eligible for a later backup', () async {
    final remoteSync = Completer<bool>();
    when(() => backgroundUploadService.externalVideoMatchingEnabled()).thenAnswer((_) async => true);
    when(() => backgroundUploadService.cancelQueuedVideoTasks()).thenAnswer((_) async {});

    final backup = notifier.startBackupWithURLSession('user-1', remoteSync.future);
    await pumpEventQueue();
    verify(() => backgroundUploadService.cancelQueuedVideoTasks()).called(1);
    remoteSync.complete(false);
    await backup;
    verifyNever(() => backgroundUploadService.cancelWeakMatchedVideoTasks(any()));
    verifyNever(() => backgroundUploadService.resume());
    verifyNever(() => backgroundUploadService.uploadBackupCandidates(any(), remoteSyncComplete: true));

    when(() => backgroundUploadService.cancelWeakMatchedVideoTasks('user-1')).thenAnswer((_) async {});
    when(() => backgroundUploadService.getActiveTasks(kBackupGroup)).thenAnswer((_) async => []);
    when(
      () => backgroundUploadService.uploadBackupCandidates('user-1', remoteSyncComplete: true),
    ).thenAnswer((_) async {});
    await notifier.startBackupWithURLSession('user-1', Future.value(true));
    verify(() => backgroundUploadService.uploadBackupCandidates('user-1', remoteSyncComplete: true)).called(1);
  });

  test('photo matching waits for sync and handles queued photos independently of videos', () async {
    final remoteSync = Completer<bool>();
    when(() => backgroundUploadService.externalPhotoMatchingEnabled()).thenAnswer((_) async => true);
    when(() => backgroundUploadService.cancelQueuedPhotoTasks()).thenAnswer((_) async {});
    when(() => backgroundUploadService.cancelWeakMatchedPhotoTasks('user-1')).thenAnswer((_) async {});
    when(() => backgroundUploadService.getActiveTasks(kBackupGroup)).thenAnswer((_) async => []);
    when(
      () => backgroundUploadService.uploadBackupCandidates('user-1', remoteSyncComplete: true),
    ).thenAnswer((_) async {});

    final backup = notifier.startBackupWithURLSession('user-1', remoteSync.future);
    await pumpEventQueue();
    verify(() => backgroundUploadService.cancelQueuedPhotoTasks()).called(1);
    verifyNever(() => backgroundUploadService.cancelQueuedVideoTasks());
    verifyNever(() => backgroundUploadService.cancelWeakMatchedPhotoTasks(any()));
    remoteSync.complete(true);
    await backup;
    verify(() => backgroundUploadService.cancelWeakMatchedPhotoTasks('user-1')).called(1);
    verify(() => backgroundUploadService.uploadBackupCandidates('user-1', remoteSyncComplete: true)).called(1);
  });

  test('worker timeout during video cancellation never starts a new batch', () async {
    final remoteSync = Completer<bool>();
    final cancellation = Completer<void>();
    final cancelVideos = Completer<void>();
    when(() => backgroundUploadService.externalVideoMatchingEnabled()).thenAnswer((_) async => true);
    when(() => backgroundUploadService.cancelQueuedVideoTasks()).thenAnswer((_) => cancelVideos.future);

    final backup = notifier.startBackupWithURLSession('user-1', remoteSync.future, cancellation);
    await pumpEventQueue();
    verify(() => backgroundUploadService.cancelQueuedVideoTasks()).called(1);
    remoteSync.complete(true);
    cancellation.complete();
    cancelVideos.complete();
    await backup;
    verifyNever(() => backgroundUploadService.cancelWeakMatchedVideoTasks(any()));
    verifyNever(() => backgroundUploadService.getActiveTasks(any()));
    verifyNever(() => backgroundUploadService.resume());
    verifyNever(() => backgroundUploadService.uploadBackupCandidates(any(), remoteSyncComplete: true));
  });

  test('already completed sync preserves unmatched long-running video tasks', () async {
    final video = UploadTask(
      taskId: 'video-1',
      url: 'https://example.invalid',
      filename: 'video.mp4',
      group: kBackupGroup,
    );
    when(() => backgroundUploadService.externalVideoMatchingEnabled()).thenAnswer((_) async => true);
    when(() => backgroundUploadService.cancelWeakMatchedVideoTasks('user-1')).thenAnswer((_) async {});
    when(() => backgroundUploadService.getActiveTasks(kBackupGroup)).thenAnswer((_) async => [video]);
    when(() => backgroundUploadService.resume()).thenAnswer((_) async {});

    await notifier.startBackupWithURLSession('user-1', Future.value(true));
    verifyNever(() => backgroundUploadService.cancelQueuedVideoTasks());
    verify(() => backgroundUploadService.cancelWeakMatchedVideoTasks('user-1')).called(1);
    verify(() => backgroundUploadService.resume()).called(1);
  });

  test('a rescan waits for the cancelled foreground run to finish', () async {
    mockCounts(total: 1, remainder: 1);
    final firstRunReleased = Completer<void>();
    var runs = 0;
    when(
      () => foregroundUploadService.uploadCandidates(
        any(),
        any(),
        callbacks: any(named: 'callbacks'),
        remoteSyncComplete: any(named: 'remoteSyncComplete'),
      ),
    ).thenAnswer((_) async {
      runs++;
      if (runs == 1) {
        await firstRunReleased.future;
      }
    });

    final firstRun = notifier.startForegroundBackup('user-1', remoteSyncComplete: true);
    await pumpEventQueue();
    await notifier.stopForegroundBackup();
    var stopped = false;
    final waitForStop = notifier.waitForForegroundBackupToStop().then((_) => stopped = true);
    await notifier.requestRescanAfterSync('user-1');
    expect(runs, 1);
    expect(stopped, isFalse);
    firstRunReleased.complete();
    await firstRun;
    await waitForStop;
    await pumpEventQueue();
    expect(runs, 2);
  });

  test('settings changes suspend automatic rescans until reconfiguration finishes', () async {
    mockCounts(total: 1, remainder: 1);
    final release = Completer<void>();
    var runs = 0;
    when(
      () => foregroundUploadService.uploadCandidates(
        any(),
        any(),
        callbacks: any(named: 'callbacks'),
        remoteSyncComplete: any(named: 'remoteSyncComplete'),
      ),
    ).thenAnswer((_) async {
      runs++;
      if (runs == 1) {
        await release.future;
      }
    });
    final initial = notifier.startForegroundBackup('user-1', remoteSyncComplete: true);
    await pumpEventQueue();
    notifier.suspendRescansForSettingsChange();
    await notifier.stopForegroundBackup();
    await notifier.requestRescanAfterSync('user-1');
    release.complete();
    await initial;
    expect(runs, 1);
    notifier.resumeRescansAfterSettingsChange();
    await notifier.requestRescanAfterSync('user-1');
    expect(runs, 2);
  });

  test('a rescan after disabling matching waits for an existing native queue to drain', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    void mockNative(String method, List<Object?> Function(Object?) reply) {
      final channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.immich_mobile.$method',
        const StandardMessageCodec(),
      );
      messenger.setMockDecodedMessageHandler(channel, (args) async => reply(args));
      addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
    }

    mockNative('BackgroundWorkerLockApi.lock.backupUpload', (_) => [null]);
    mockNative('BackgroundWorkerLockApi.unlock.backupUpload', (_) => [null]);
    mockNative('NativeSyncApiOhos.startBackgroundTransfer', (_) => [1]);
    mockNative('NativeSyncApiOhos.stopBackgroundTransfer', (_) => [null]);
    mockCounts(total: 2, remainder: 2);
    var active = true;
    final task = UploadTask(
      taskId: 'photo',
      url: 'https://example.invalid',
      filename: 'photo.jpg',
      group: kBackupGroup,
    );
    when(() => backgroundUploadService.getActiveTasks(kBackupGroup)).thenAnswer((_) async => active ? [task] : []);
    when(() => backgroundUploadService.getActiveTasks(kBackupLivePhotoGroup)).thenAnswer((_) async => []);
    when(() => backgroundUploadService.hasPendingLivePhotos).thenReturn(false);
    when(() => backgroundUploadService.resume()).thenAnswer((_) async {
      active = false;
    });
    final retried = Completer<void>();
    when(
      () => foregroundUploadService.uploadCandidates(
        any(),
        any(),
        callbacks: any(named: 'callbacks'),
        remoteSyncComplete: any(named: 'remoteSyncComplete'),
      ),
    ).thenAnswer((_) async => retried.complete());

    await notifier.requestRescanAfterSync('user-1');
    await retried.future.timeout(const Duration(seconds: 3));
    verify(
      () => foregroundUploadService.uploadCandidates(
        'user-1',
        any(),
        callbacks: any(named: 'callbacks'),
        remoteSyncComplete: true,
      ),
    ).called(1);
  });

  test('OHOS background still completion stays retryable even without a progress event', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final updates = StreamController<TaskStatusUpdate>.broadcast(sync: true);
    addTearDown(updates.close);
    when(() => backgroundUploadService.taskStatusStream).thenAnswer((_) => updates.stream);
    notifier.dispose();
    notifier = BackupNotifier(foregroundUploadService, backgroundUploadService, UploadSpeedManager());
    mockCounts(total: 1, remainder: 1);
    await notifier.getBackupStatus('user-1');
    final task = UploadTask(
      taskId: 'live',
      url: 'https://example.invalid',
      filename: 'still.jpg',
      group: kBackupGroup,
      metaData: const UploadTaskMetadata(
        localAssetId: 'live',
        isLivePhotos: false,
        livePhotoVideoId: '',
      ).toJson(stillOnly: true),
    );
    updates.add(TaskStatusUpdate(task, TaskStatus.complete, null, '{"id":"photo"}', null, 201));
    expect(notifier.state.uploadItems['live']!.isFailed, isTrue);
    expect(notifier.state.uploadItems['live']!.progress, 1);
    expect(notifier.state.backupCount, 0);
    expect(notifier.state.remainderCount, 1);
  });

  group('foreground backup counts', () {
    test('still transfer finishes at 100% without completing the motion backup', () async {
      mockCounts(total: 1, remainder: 1);
      when(
        () => foregroundUploadService.uploadCandidates(
          any(),
          any(),
          callbacks: any(named: 'callbacks'),
          remoteSyncComplete: any(named: 'remoteSyncComplete'),
        ),
      ).thenAnswer((invocation) async {
        final callbacks = invocation.namedArguments[#callbacks] as UploadCallbacks;
        callbacks.onProgress!('photo', 'still.jpg', 25, 100);
        expect(notifier.state.uploadItems['photo']!.progress, 0.25);
        callbacks.onStillUploaded!('photo', 'Motion extraction failed');
      });
      await notifier.startForegroundBackup('user-1');
      final item = notifier.state.uploadItems['photo']!;
      expect(item.progress, 1.0);
      expect(item.error, 'Motion extraction failed');
      expect(item.isFailed, isTrue);
      expect(item.fileSize, 100);
      expect(notifier.state.backupCount, 0);
      expect(notifier.state.remainderCount, 1);
    });

    test('successes move one asset from remainder to backup', () async {
      mockCounts(total: 25, remainder: 25);
      final onSuccess = await startAndCaptureOnSuccess();

      for (var i = 0; i < 10; i++) {
        onSuccess('asset-$i', 'remote-$i');
      }

      expect(notifier.state.remainderCount, 15);
      expect(notifier.state.backupCount, 10);
      expect(notifier.state.backupCount + notifier.state.remainderCount, notifier.state.totalCount);
    });

    test('a duplicate success after pause and resume cannot go below zero', () async {
      // #26215: app pauses mid-backup, sync has not recorded the upload yet, so the
      // resumed run re-uploads the same asset and the server answers 200 duplicate.
      // The start of each run re-baselines the counters from the DB, so the duplicate
      // success is counted against a baseline that includes the asset again.
      mockCounts(total: 1, remainder: 1);

      final firstRun = await startAndCaptureOnSuccess();
      expect(notifier.state.remainderCount, 1);
      firstRun('asset-1', 'remote-1');
      expect(notifier.state.remainderCount, 0);

      await notifier.stopForegroundBackup(reason: "test");

      final resumedRun = await startAndCaptureOnSuccess();
      expect(notifier.state.remainderCount, 1);
      verify(() => foregroundUploadService.getBackupCounts('user-1')).called(2);

      resumedRun('asset-1', 'remote-1');
      expect(notifier.state.remainderCount, 0);
      expect(notifier.state.backupCount, 1);
    });

    test('a drifted counter state heals at run start', () async {
      mockCounts(total: 91, remainder: 7);
      notifier.state = notifier.state.copyWith(totalCount: 91, backupCount: 103, remainderCount: -12);

      await startAndCaptureOnSuccess();

      expect(notifier.state.totalCount, 91);
      expect(notifier.state.remainderCount, 7);
      expect(notifier.state.backupCount, 84);
    });

    test('on iOS uploads start only after the background queue is cancelled', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      mockCounts(total: 1, remainder: 1);
      final cancel = Completer<int>();
      when(() => backgroundUploadService.cancel()).thenAnswer((_) => cancel.future);
      when(
        () => foregroundUploadService.uploadCandidates(
          any(),
          any(),
          callbacks: any(named: 'callbacks'),
          remoteSyncComplete: any(named: 'remoteSyncComplete'),
        ),
      ).thenAnswer((_) async {});

      final backup = notifier.startForegroundBackup('user-1');
      await pumpEventQueue();
      verifyNever(
        () => foregroundUploadService.uploadCandidates(
          any(),
          any(),
          callbacks: any(named: 'callbacks'),
          remoteSyncComplete: any(named: 'remoteSyncComplete'),
        ),
      );

      cancel.complete(0);
      await backup;
      verify(
        () => foregroundUploadService.uploadCandidates(
          any(),
          any(),
          callbacks: any(named: 'callbacks'),
          remoteSyncComplete: any(named: 'remoteSyncComplete'),
        ),
      ).called(1);
    });

    test('a late success after dispose does not throw', () async {
      mockCounts(total: 2, remainder: 2);
      final onSuccess = await startAndCaptureOnSuccess();
      notifier.dispose();

      onSuccess('asset-1', 'remote-1');
    });
  });
}
