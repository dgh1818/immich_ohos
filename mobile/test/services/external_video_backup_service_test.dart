import 'dart:async';

import 'package:background_downloader/background_downloader.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/platform/connectivity_api.g.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:mocktail/mocktail.dart';

import '../api.mocks.dart';
import '../fixtures/asset.stub.dart';
import '../infrastructure/repository.mock.dart';
import '../repository.mocks.dart';
import '../service.mocks.dart';

class RecordingForegroundUploadService extends ForegroundUploadService {
  RecordingForegroundUploadService(
    super.upload,
    super.storage,
    super.backup,
    super.connectivity,
    super.media,
    super.asset,
  );

  final uploaded = <String>[];

  @override
  Future<void> uploadSingleAsset(
    LocalAsset asset,
    Completer<void>? cancelToken, {
    required UploadCallbacks callbacks,
  }) async {
    uploaded.add(asset.id);
  }
}

class RecordingBackgroundUploadService extends BackgroundUploadService {
  RecordingBackgroundUploadService(super.upload, super.storage, super.local, super.backup, super.media, super.asset);

  final queued = <String>[];

  @override
  Future<UploadTask?> getUploadTask(LocalAsset asset, {String group = kBackupGroup, int? priority}) async =>
      UploadTask(taskId: asset.id, url: 'https://example.invalid', filename: asset.name, group: group);

  @override
  Future<List<bool>> enqueueTasks(List<UploadTask> tasks) async {
    queued.addAll(tasks.map((task) => task.taskId));
    return List.filled(tasks.length, true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Drift db;
  late MockUploadRepository upload;
  late MockStorageRepository storage;
  late MockLocalAssetRepository local;
  late MockBackupRepository backup;
  late MockConnectivityApi connectivity;
  late MockAssetMediaRepository media;
  late MockAssetService assetService;
  late RecordingForegroundUploadService foreground;
  late RecordingBackgroundUploadService background;

  final video = LocalAssetStub.image1.copyWith(
    id: 'video-1',
    name: 'VID_20260101_120000.mp4',
    type: AssetType.video,
    playbackStyle: AssetPlaybackStyle.video,
    durationMs: 12000,
  );
  final photo = LocalAssetStub.image2;

  setUpAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => 'test',
    );
    db = Drift(DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
    await StoreService.init(storeRepository: StoreRepository(db));
    await SettingsRepository.ensureInitialized(db);
    await Store.put(StoreKey.serverEndpoint, 'http://example.invalid');
  });

  setUp(() {
    upload = MockUploadRepository();
    storage = MockStorageRepository();
    local = MockLocalAssetRepository();
    backup = MockBackupRepository();
    connectivity = MockConnectivityApi();
    media = MockAssetMediaRepository();
    assetService = MockAssetService();
    foreground = RecordingForegroundUploadService(upload, storage, backup, connectivity, media, assetService);
    background = RecordingBackgroundUploadService(upload, storage, local, backup, media, assetService);
    when(() => storage.clearCache()).thenAnswer((_) async {});
    when(() => connectivity.getCapabilities()).thenAnswer((_) async => [NetworkCapability.unmetered]);
  });

  tearDown(() => background.dispose());
  tearDownAll(() => db.close());

  test('foreground rechecks a new match, and resumes upload when the setting is off', () async {
    var enabled = true;
    when(
      () => backup.getCandidates('user', applyExternalVideoMatching: true, remoteSyncComplete: true),
    ).thenAnswer((_) async => [video]);
    when(() => backup.externalVideoMatchingEnabled()).thenAnswer((_) async => enabled);
    when(() => backup.watchExternalVideoMatches('user')).thenAnswer((_) => Stream.value({video.id}));
    var successes = 0;
    await foreground.uploadCandidates(
      'user',
      Completer<void>(),
      remoteSyncComplete: true,
      useSequentialUpload: true,
      callbacks: UploadCallbacks(onSuccess: (_, _) => successes++),
    );
    expect(foreground.uploaded, isEmpty);
    expect(successes, 0);

    enabled = false;
    await foreground.uploadCandidates('user', Completer<void>(), remoteSyncComplete: true, useSequentialUpload: true);
    expect(foreground.uploaded, [video.id]);
  });

  test('foreground defers a video when the latest sync did not complete', () async {
    when(
      () => backup.getCandidates('user', applyExternalVideoMatching: true, remoteSyncComplete: false),
    ).thenAnswer((_) async => [video]);
    when(() => backup.externalVideoMatchingEnabled()).thenAnswer((_) async => true);
    await foreground.uploadCandidates('user', Completer<void>(), useSequentialUpload: true);
    expect(foreground.uploaded, isEmpty);
    verifyNever(() => backup.watchExternalVideoMatches(any()));
  });

  test('native queue rechecks matches just before enqueue and restores videos when disabled', () async {
    var enabled = true;
    when(
      () => backup.getCandidates('user', applyExternalVideoMatching: true, remoteSyncComplete: true),
    ).thenAnswer((_) async => [video, photo]);
    when(() => backup.externalVideoMatchingEnabled()).thenAnswer((_) async => enabled);
    when(() => backup.externalVideoMatches('user')).thenAnswer((_) async => {video.id});
    await background.uploadBackupCandidates('user', remoteSyncComplete: true);
    expect(background.queued, [photo.id]);

    enabled = false;
    background.queued.clear();
    await background.uploadBackupCandidates('user', remoteSyncComplete: true);
    expect(background.queued, [video.id, photo.id]);
  });

  test('deferring queued videos includes unknown tasks, but not known photos or local media', () async {
    final queued = [
      UploadTask(taskId: video.id, url: 'https://example.invalid', filename: video.name, group: kBackupGroup),
      UploadTask(taskId: photo.id, url: 'https://example.invalid', filename: photo.name, group: kBackupGroup),
      UploadTask(taskId: 'not-yet-indexed', url: 'https://example.invalid', filename: 'unknown', group: kBackupGroup),
    ];
    when(() => upload.getActiveTasks(kBackupGroup)).thenAnswer((_) async => queued);
    when(() => backup.videoOrUnknownIds(any())).thenAnswer((_) async => {video.id, 'not-yet-indexed'});
    when(() => upload.cancelTasksWithIds({video.id, 'not-yet-indexed'})).thenAnswer((_) async => true);
    await background.cancelQueuedVideoTasks();
    verify(() => upload.cancelTasksWithIds({video.id, 'not-yet-indexed'})).called(1);
    verifyNever(() => upload.reset(any()));
    verifyNever(() => upload.deleteDatabaseRecords(any()));
    verifyNever(() => storage.clearCache());
  });
}
