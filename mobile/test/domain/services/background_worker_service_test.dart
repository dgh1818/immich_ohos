import 'dart:async';

import 'package:background_downloader/background_downloader.dart';
import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/data/data_controller.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/settings_key.dart';
import 'package:immich_mobile/domain/services/background_worker.service.dart';
import 'package:immich_mobile/domain/services/hash.service.dart';
import 'package:immich_mobile/domain/services/local_sync.service.dart';
import 'package:immich_mobile/domain/services/sync_linked_album.service.dart';
import 'package:immich_mobile/domain/services/sync_stream.service.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/providers/infrastructure/sync.provider.dart';
import 'package:immich_mobile/providers/user.provider.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:mocktail/mocktail.dart';

import '../../fixtures/user.stub.dart';
import '../../service.mocks.dart';

class MockDataController extends Mock implements DataController {}

class MockLocalSyncService extends Mock implements LocalSyncService {}

class MockSyncStreamService extends Mock implements SyncStreamService {}

class MockHashService extends Mock implements HashService {}

class MockSyncLinkedAlbumService extends Mock implements SyncLinkedAlbumService {}

void main() {
  late BackgroundWorkerBgService sut;
  late MockLocalSyncService mockLocalSyncService;
  late MockHashService mockHashService;
  late MockSyncStreamService mockRemoteSyncService;
  late MockBackgroundUploadService mockBackgroundUploadService;
  late MockForegroundUploadService mockForegroundUploadService;
  late MockSyncLinkedAlbumService mockSyncLinkedAlbumService;
  late int albumSteps;
  late Drift db;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    registerFallbackValue(Completer<void>());
    registerFallbackValue(const UploadCallbacks());

    db = Drift(drift.DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
    await SettingsRepository.ensureInitialized(db);
    await SettingsRepository.instance.write(SettingsKey.backupEnabled, true);
    await SettingsRepository.instance.write(SettingsKey.backupSyncAlbums, true);
  });

  tearDownAll(() async {
    debugDefaultTargetPlatformOverride = null;
    await db.close();
  });

  setUp(() {
    mockLocalSyncService = MockLocalSyncService();
    mockHashService = MockHashService();
    final mockUserService = MockUserService();
    mockRemoteSyncService = MockSyncStreamService();
    mockBackgroundUploadService = MockBackgroundUploadService();
    mockForegroundUploadService = MockForegroundUploadService();
    mockSyncLinkedAlbumService = MockSyncLinkedAlbumService();

    when(() => mockLocalSyncService.sync()).thenAnswer((_) async {});
    when(() => mockHashService.hashAssets()).thenAnswer((_) async {});
    when(() => mockUserService.tryGetMyUser()).thenReturn(UserStub.admin);
    when(() => mockUserService.watchMyUser()).thenAnswer((_) => const Stream.empty());
    when(() => mockBackgroundUploadService.taskStatusStream).thenAnswer((_) => const Stream.empty());
    when(() => mockBackgroundUploadService.taskProgressStream).thenAnswer((_) => const Stream.empty());
    when(() => mockBackgroundUploadService.getActiveTasks(kBackupGroup)).thenAnswer((_) async => []);
    when(() => mockBackgroundUploadService.externalVideoMatchingEnabled()).thenAnswer((_) async => false);
    when(() => mockBackgroundUploadService.externalPhotoMatchingEnabled()).thenAnswer((_) async => false);
    when(
      () => mockBackgroundUploadService.uploadBackupCandidates(
        any(),
        remoteSyncComplete: any(named: 'remoteSyncComplete'),
        cancellation: any(named: 'cancellation'),
      ),
    ).thenAnswer((_) async {});
    when(() => mockBackgroundUploadService.resume()).thenAnswer((_) async {});
    albumSteps = 0;
    when(
      () => mockSyncLinkedAlbumService.syncLinkedAlbums(any(), cancellation: any(named: 'cancellation')),
    ).thenAnswer((_) async => albumSteps += 1);

    sut = BackgroundWorkerBgService(
      dataController: MockDataController(),
      apiService: MockApiService(),
      overrides: [
        localSyncServiceProvider.overrideWithValue(mockLocalSyncService),
        syncStreamServiceProvider.overrideWithValue(mockRemoteSyncService),
        hashServiceProvider.overrideWithValue(mockHashService),
        currentUserProvider.overrideWith((ref) => CurrentUserProvider(mockUserService)),
        foregroundUploadServiceProvider.overrideWithValue(mockForegroundUploadService),
        backgroundUploadServiceProvider.overrideWithValue(mockBackgroundUploadService),
        syncLinkedAlbumServiceProvider.overrideWithValue(mockSyncLinkedAlbumService),
      ],
    );
  });

  group('onAndroidUpload', () {
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) async => true);
    });

    tearDown(() => debugDefaultTargetPlatformOverride = TargetPlatform.iOS);

    void stubUploads(Future<void> Function(UploadCallbacks callbacks) uploads) {
      when(
        () => mockForegroundUploadService.uploadCandidates(
          any(),
          any(),
          callbacks: any(named: 'callbacks'),
          useSequentialUpload: true,
          remoteSyncComplete: true,
        ),
      ).thenAnswer((invocation) => uploads(invocation.namedArguments[#callbacks] as UploadCallbacks));
    }

    test('syncs again and adds the uploads to their albums when the run ends', () async {
      stubUploads((callbacks) async => callbacks.onSuccess?.call('local-1', 'remote-1'));

      await sut.onAndroidUpload(20);

      verify(() => mockRemoteSyncService.sync()).called(2);
      expect(albumSteps, 1);
    });

    test('adds earlier uploads to their albums when nothing was uploaded', () async {
      stubUploads((_) async {});

      await sut.onAndroidUpload(20);

      expect(albumSteps, 1);
    });

    test('adds the uploads to their albums every 10 uploads', () {
      fakeAsync((async) {
        stubUploads((callbacks) async {
          for (var i = 0; i < 10; i++) {
            callbacks.onSuccess?.call('local-$i', 'remote-$i');
          }
          await Future<void>.delayed(const Duration(minutes: 5));
        });

        unawaited(sut.onAndroidUpload(20));
        async.elapse(const Duration(seconds: 10));

        expect(albumSteps, 1);
      });
    });

    test('runs one album step at a time', () {
      fakeAsync((async) {
        final albumStep = Completer<void>();
        when(
          () => mockSyncLinkedAlbumService.syncLinkedAlbums(any(), cancellation: any(named: 'cancellation')),
        ).thenAnswer((_) {
          albumSteps += 1;
          return albumStep.future;
        });
        stubUploads((callbacks) async {
          for (var i = 0; i < 100; i++) {
            callbacks.onSuccess?.call('local-$i', 'remote-$i');
          }
        });

        unawaited(sut.onAndroidUpload(20));
        async.flushMicrotasks();
        expect(albumSteps, 1);

        albumStep.complete();
        async.flushMicrotasks();
        expect(albumSteps, 2);
      });
    });

    test('leaves the albums alone when the run times out', () {
      fakeAsync((async) {
        stubUploads((callbacks) async {
          callbacks.onSuccess?.call('local-1', 'remote-1');
          await Future<void>.delayed(const Duration(minutes: 20));
        });

        unawaited(sut.onAndroidUpload(20));
        async.elapse(const Duration(minutes: 21));

        expect(albumSteps, 0);
      });
    });
  });

  group('onIosUpload', () {
    test('OHOS indexes and hashes new photos in the same wake and waits for the final upload', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
      addTearDown(() => debugDefaultTargetPlatformOverride = TargetPlatform.iOS);
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final method in ['lock', 'unlock']) {
        final channel = BasicMessageChannel<Object?>(
          'dev.flutter.pigeon.immich_mobile.BackgroundWorkerLockApi.$method.backupUpload',
          const StandardMessageCodec(),
        );
        messenger.setMockDecodedMessageHandler(channel, (_) async => [null]);
        addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
      }
      final local = Completer<void>();
      final hash = Completer<void>();
      final tasks = <Task>[];
      var pendingLivePhoto = true;
      var finished = false;
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) async => true);
      when(() => mockLocalSyncService.sync()).thenAnswer((_) => local.future);
      when(() => mockHashService.hashAssets()).thenAnswer((_) => hash.future);
      when(() => mockBackgroundUploadService.getActiveTasks(kBackupLivePhotoGroup)).thenAnswer((_) async => tasks);
      when(() => mockBackgroundUploadService.hasPendingLivePhotos).thenAnswer((_) => pendingLivePhoto);
      final upload = sut.onIosUpload(true, 20).whenComplete(() => finished = true);
      await pumpEventQueue();
      verifyNever(() => mockHashService.hashAssets());
      local.complete();
      await pumpEventQueue();
      verify(() => mockHashService.hashAssets()).called(1);
      verifyNever(
        () => mockBackgroundUploadService.uploadBackupCandidates(
          any(),
          remoteSyncComplete: any(named: 'remoteSyncComplete'),
        ),
      );
      hash.complete();
      await pumpEventQueue();
      verify(
        () => mockBackgroundUploadService.uploadBackupCandidates(
          UserStub.admin.id,
          remoteSyncComplete: true,
          cancellation: any(named: 'cancellation', that: isNotNull),
        ),
      ).called(1);
      await untilCalled(() => mockBackgroundUploadService.hasPendingLivePhotos);
      expect(finished, isFalse);
      tasks.add(UploadTask(url: 'https://example.invalid', filename: 'still.jpg', group: kBackupLivePhotoGroup));
      pendingLivePhoto = false;
      clearInteractions(mockBackgroundUploadService);
      await untilCalled(() => mockBackgroundUploadService.getActiveTasks(kBackupLivePhotoGroup));
      await pumpEventQueue();
      expect(finished, isFalse);
      tasks.clear();
      await upload;
    });

    test('lists a new batch only after the remote sync finished', () async {
      final remoteSync = Completer<bool>();
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) => remoteSync.future);

      final upload = sut.onIosUpload(true, 20);
      await pumpEventQueue();
      verifyNever(
        () => mockBackgroundUploadService.uploadBackupCandidates(
          any(),
          remoteSyncComplete: any(named: 'remoteSyncComplete'),
        ),
      );

      remoteSync.complete(true);
      await upload;
      verify(
        () => mockBackgroundUploadService.uploadBackupCandidates(UserStub.admin.id, remoteSyncComplete: true),
      ).called(1);
    });

    test('does not list a new batch when the remote sync fails', () async {
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) async => false);

      await sut.onIosUpload(true, 20);

      verifyNever(
        () => mockBackgroundUploadService.uploadBackupCandidates(
          any(),
          remoteSyncComplete: any(named: 'remoteSyncComplete'),
        ),
      );
    });

    test('does not list a new batch when the run times out before the remote sync finished', () {
      fakeAsync((async) {
        final remoteSync = Completer<bool>();
        when(() => mockRemoteSyncService.sync()).thenAnswer((_) => remoteSync.future);

        unawaited(sut.onIosUpload(true, 20));
        async.elapse(const Duration(seconds: 20));
        // a cancelled sync can still return true
        remoteSync.complete(true);
        async.flushMicrotasks();

        verifyNever(
          () => mockBackgroundUploadService.uploadBackupCandidates(
            any(),
            remoteSyncComplete: any(named: 'remoteSyncComplete'),
          ),
        );
      });
    });

    test('resumes pending uploads without waiting for the remote sync', () async {
      final remoteSync = Completer<bool>();
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) => remoteSync.future);
      when(
        () => mockBackgroundUploadService.getActiveTasks(kBackupGroup),
      ).thenAnswer((_) async => [UploadTask(url: 'https://example.com', filename: 'photo.jpg')]);

      final upload = sut.onIosUpload(true, 20);
      await pumpEventQueue();
      verify(() => mockBackgroundUploadService.resume()).called(1);

      remoteSync.complete(true);
      await upload;
    });

    test('adds earlier uploads to their albums after the remote sync', () async {
      final remoteSync = Completer<bool>();
      when(() => mockRemoteSyncService.sync()).thenAnswer((_) => remoteSync.future);
      when(
        () => mockBackgroundUploadService.getActiveTasks(kBackupGroup),
      ).thenAnswer((_) async => [UploadTask(url: 'https://example.com', filename: 'photo.jpg')]);

      final upload = sut.onIosUpload(true, 20);
      await pumpEventQueue();
      verify(() => mockRemoteSyncService.sync()).called(1);
      expect(albumSteps, 0);

      remoteSync.complete(true);
      await upload;
      expect(albumSteps, 1);
    });
  });
}
