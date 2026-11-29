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
    when(() => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks'))).thenAnswer((
      invocation,
    ) async {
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
    when(() => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks'))).thenAnswer((
      call,
    ) async {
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
    verifyNever(() => backgroundUploadService.uploadBackupCandidates(any()));
    expect(transferStarts, 1);
    expect(locked, isFalse);
  });

  group('foreground backup counts', () {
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

      notifier.stopForegroundBackup(reason: "test");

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
        () => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')),
      ).thenAnswer((_) async {});

      final backup = notifier.startForegroundBackup('user-1');
      await pumpEventQueue();
      verifyNever(() => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')));

      cancel.complete(0);
      await backup;
      verify(
        () => foregroundUploadService.uploadCandidates(any(), any(), callbacks: any(named: 'callbacks')),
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
