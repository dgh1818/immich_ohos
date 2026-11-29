import 'dart:async';

import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/local_sync.service.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/local_album.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/trashed_local_asset.repository.dart';
import 'package:immich_mobile/platform/native_sync_api_ohos.g.dart';
import 'package:immich_mobile/repositories/asset_media.repository.dart';
import 'package:mocktail/mocktail.dart';

import '../../fixtures/asset.stub.dart';
import '../../infrastructure/repository.mock.dart';
import '../../repository.mocks.dart';
import '../../service.mocks.dart';

void main() {
  late LocalSyncService sut;
  late LocalAlbumRepository mockLocalAlbumRepository;
  late TrashedLocalAssetRepository mockTrashedLocalAssetRepository;
  late AssetMediaRepository mockAssetMediaRepository;
  late MockPermissionRepository mockPermissionRepository;
  late MockNativeSyncApiOhos mockNativeSyncApi;
  late Drift db;

  LocalSyncService createService([Completer<void>? cancellation]) => LocalSyncService(
    localAlbumRepository: mockLocalAlbumRepository,
    localAssetRepository: MockLocalAssetRepository(),
    trashedLocalAssetRepository: mockTrashedLocalAssetRepository,
    assetMediaRepository: mockAssetMediaRepository,
    permissionRepository: mockPermissionRepository,
    nativeSyncApi: mockNativeSyncApi,
    cancellation: cancellation,
  );

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    registerFallbackValue(LocalAlbum(id: 'fallback-album', name: 'Fallback', updatedAt: DateTime(2026)));
    registerFallbackValue(<LocalAsset>[]);
    registerFallbackValue(<String>[]);

    db = Drift(drift.DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
    await StoreService.init(storeRepository: StoreRepository(db));
  });

  tearDownAll(() async {
    debugDefaultTargetPlatformOverride = null;
    await Store.clear();
    await db.close();
  });

  setUp(() async {
    mockLocalAlbumRepository = MockLocalAlbumRepository();
    mockTrashedLocalAssetRepository = MockTrashedLocalAssetRepository();
    mockAssetMediaRepository = MockAssetMediaRepository();
    mockPermissionRepository = MockPermissionRepository();
    mockNativeSyncApi = MockNativeSyncApiOhos();

    when(() => mockNativeSyncApi.shouldFullSync()).thenAnswer((_) async => false);
    when(() => mockNativeSyncApi.getMediaChanges()).thenAnswer(
      (_) async => SyncDelta(hasChanges: false, updates: const [], deletes: const [], assetAlbums: const {}),
    );
    when(() => mockNativeSyncApi.getTrashedAssets()).thenAnswer((_) async => {});
    when(() => mockTrashedLocalAssetRepository.processTrashSnapshot(any())).thenAnswer((_) async {});
    when(() => mockTrashedLocalAssetRepository.getToRestore()).thenAnswer((_) async => []);
    when(() => mockTrashedLocalAssetRepository.getToTrash()).thenAnswer((_) async => {});
    when(() => mockTrashedLocalAssetRepository.applyRestoredAssets(any())).thenAnswer((_) async {});
    when(() => mockTrashedLocalAssetRepository.trashLocalAsset(any())).thenAnswer((_) async {});
    when(() => mockAssetMediaRepository.deleteAll(any())).thenAnswer((invocation) async {
      final ids = invocation.positionalArguments.first as List<String>;
      return ids;
    });

    sut = createService();

    await Store.put(StoreKey.manageLocalMediaAndroid, false);
    when(() => mockPermissionRepository.hasManageMediaPermission()).thenAnswer((_) async => false);
  });

  group('LocalSyncService - OHOS cancellation', () {
    late Completer<void> cancellation;

    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
      addTearDown(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
      cancellation = Completer<void>();
      sut = createService(cancellation);

      when(() => mockNativeSyncApi.getAlbums()).thenAnswer((_) async => []);
      when(() => mockLocalAlbumRepository.getAll(sortBy: any(named: 'sortBy'))).thenAnswer((_) async => []);
      when(() => mockNativeSyncApi.checkpointSync()).thenAnswer((_) async {});
      when(() => mockNativeSyncApi.cancelSync()).thenAnswer((_) async {});
    });

    test('does not send cancelSync after sync completes', () async {
      await sut.sync();
      verify(() => mockNativeSyncApi.checkpointSync()).called(1);

      cancellation.complete();
      await Future<void>.delayed(Duration.zero);

      verifyNever(() => mockNativeSyncApi.cancelSync());
    });

    test('awaits the cancelSync reply before finishing an active full sync', () async {
      final albumsRequested = Completer<void>();
      final albums = Completer<List<PlatformAlbum>>();
      final cancelRequested = Completer<void>();
      final cancelReply = Completer<void>();
      when(() => mockNativeSyncApi.getAlbums()).thenAnswer((_) {
        albumsRequested.complete();
        return albums.future;
      });
      when(() => mockNativeSyncApi.cancelSync()).thenAnswer((_) {
        cancelRequested.complete();
        return cancelReply.future;
      });

      var completed = false;
      final sync = sut.sync(full: true).then((_) => completed = true);
      await albumsRequested.future;
      cancellation.complete();
      await cancelRequested.future;
      albums.complete([]);
      await Future<void>.delayed(Duration.zero);

      verify(() => mockNativeSyncApi.checkpointSync()).called(1);
      expect(completed, isFalse);

      cancelReply.complete();
      await sync;
      expect(completed, isTrue);
      verify(() => mockNativeSyncApi.cancelSync()).called(1);
    });

    test('skips platform calls when already cancelled at entry', () async {
      cancellation.complete();

      await sut.sync();
      await Future<void>.delayed(Duration.zero);

      verifyZeroInteractions(mockNativeSyncApi);
    });
  });

  group('LocalSyncService - syncTrashedAssets gating', () {
    test('invokes syncTrashedAssets when Android flag enabled and permission granted', () async {
      await Store.put(StoreKey.manageLocalMediaAndroid, true);
      when(() => mockPermissionRepository.hasManageMediaPermission()).thenAnswer((_) async => true);

      await sut.sync();

      verify(() => mockNativeSyncApi.getTrashedAssets()).called(1);
      verify(() => mockTrashedLocalAssetRepository.processTrashSnapshot(any())).called(1);
    });

    test('skips syncTrashedAssets when store flag disabled', () async {
      await Store.put(StoreKey.manageLocalMediaAndroid, false);
      when(() => mockPermissionRepository.hasManageMediaPermission()).thenAnswer((_) async => true);

      await sut.sync();

      verifyNever(() => mockNativeSyncApi.getTrashedAssets());
    });

    test('skips syncTrashedAssets when MANAGE_MEDIA permission absent', () async {
      await Store.put(StoreKey.manageLocalMediaAndroid, true);
      when(() => mockPermissionRepository.hasManageMediaPermission()).thenAnswer((_) async => false);

      await sut.sync();

      verifyNever(() => mockNativeSyncApi.getTrashedAssets());
    });

    test('skips syncTrashedAssets on non-Android platforms', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);

      await Store.put(StoreKey.manageLocalMediaAndroid, true);
      when(() => mockPermissionRepository.hasManageMediaPermission()).thenAnswer((_) async => true);

      await sut.sync();

      verifyNever(() => mockNativeSyncApi.getTrashedAssets());
    });

    test('uses full sync on OHOS because media change delta sync is unsupported', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
      addTearDown(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);

      when(() => mockNativeSyncApi.getAlbums()).thenAnswer((_) async => []);
      when(() => mockLocalAlbumRepository.getAll(sortBy: any(named: 'sortBy'))).thenAnswer((_) async => []);
      when(() => mockNativeSyncApi.checkpointSync()).thenAnswer((_) async {});

      await sut.sync();

      verifyNever(() => mockNativeSyncApi.getMediaChanges());
      verify(() => mockNativeSyncApi.getAlbums()).called(1);
    });

    test('refreshes unchanged OHOS albums that contain zero-duration videos', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
      addTearDown(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);

      final updatedAt = DateTime.fromMillisecondsSinceEpoch(1700000000000, isUtc: true);
      final dbAlbum = LocalAlbum(id: 'album', name: 'Camera', updatedAt: updatedAt, assetCount: 1);
      final oldAsset = LocalAsset(
        id: 'video',
        name: 'video.mp4',
        type: AssetType.video,
        createdAt: updatedAt,
        updatedAt: updatedAt,
        durationMs: 0,
        playbackStyle: AssetPlaybackStyle.video,
        isEdited: false,
      );
      final platformAsset = PlatformAsset(
        id: oldAsset.id,
        name: oldAsset.name,
        type: AssetType.video.index,
        createdAt: updatedAt.millisecondsSinceEpoch ~/ 1000,
        updatedAt: updatedAt.millisecondsSinceEpoch ~/ 1000,
        durationMs: 123000,
        orientation: 0,
        isFavorite: false,
        playbackStyle: PlatformAssetPlaybackStyle.video,
      );

      when(() => mockNativeSyncApi.getAlbums()).thenAnswer(
        (_) async => [
          PlatformAlbum(
            id: dbAlbum.id,
            name: dbAlbum.name,
            updatedAt: updatedAt.millisecondsSinceEpoch ~/ 1000,
            isCloud: false,
            assetCount: dbAlbum.assetCount,
          ),
        ],
      );
      when(() => mockLocalAlbumRepository.getAll(sortBy: any(named: 'sortBy'))).thenAnswer((_) async => [dbAlbum]);
      when(() => mockLocalAlbumRepository.hasZeroDurationVideos(dbAlbum.id)).thenAnswer((_) async => true);
      when(() => mockNativeSyncApi.getAssetsForAlbum(dbAlbum.id)).thenAnswer((_) async => [platformAsset]);
      when(() => mockLocalAlbumRepository.getAssets(dbAlbum.id)).thenAnswer((_) async => [oldAsset]);
      when(
        () => mockLocalAlbumRepository.upsert(
          any(),
          toUpsert: any(named: 'toUpsert'),
          toDelete: any(named: 'toDelete'),
        ),
      ).thenAnswer((_) async {});
      when(() => mockNativeSyncApi.checkpointSync()).thenAnswer((_) async {});

      await sut.fullSync();

      final captured = verify(
        () => mockLocalAlbumRepository.upsert(
          captureAny(),
          toUpsert: captureAny(named: 'toUpsert'),
          toDelete: any(named: 'toDelete'),
        ),
      ).captured;
      final toUpsert = captured[1] as Iterable<LocalAsset>;
      expect(toUpsert.single.durationMs, 123000);
    });
  });

  group('LocalSyncService - syncTrashedAssets behavior', () {
    test('processes trashed snapshot, restores assets, and trashes local files', () async {
      final platformAsset = PlatformAsset(
        id: 'remote-id',
        name: 'remote.jpg',
        type: AssetType.image.index,
        durationMs: 0,
        orientation: 0,
        isFavorite: false,
        playbackStyle: PlatformAssetPlaybackStyle.image,
      );

      final assetsToRestore = [LocalAssetStub.image1];
      when(() => mockTrashedLocalAssetRepository.getToRestore()).thenAnswer((_) async => assetsToRestore);
      final restoredIds = ['image1'];
      when(() => mockAssetMediaRepository.restoreAssetsFromTrash(any())).thenAnswer((invocation) async {
        final Iterable<LocalAsset> requested = invocation.positionalArguments.first as Iterable<LocalAsset>;
        expect(requested, orderedEquals(assetsToRestore));
        return restoredIds;
      });

      final localAssetToTrash = LocalAssetStub.image2.copyWith(id: 'local-trash', checksum: 'checksum-trash');
      when(() => mockTrashedLocalAssetRepository.getToTrash()).thenAnswer(
        (_) async => {
          'album-a': [localAssetToTrash],
        },
      );

      await sut.processTrashedAssets({
        'album-a': [platformAsset],
      });

      final trashedSnapshot =
          verify(() => mockTrashedLocalAssetRepository.processTrashSnapshot(captureAny())).captured.single
              as Iterable<TrashedAsset>;
      expect(trashedSnapshot.length, 1);
      final trashedEntry = trashedSnapshot.single;
      expect(trashedEntry.albumId, 'album-a');
      expect(trashedEntry.asset.id, platformAsset.id);
      expect(trashedEntry.asset.name, platformAsset.name);
      verify(() => mockTrashedLocalAssetRepository.getToTrash()).called(1);

      verify(() => mockAssetMediaRepository.restoreAssetsFromTrash(any())).called(1);
      verify(() => mockTrashedLocalAssetRepository.applyRestoredAssets(restoredIds)).called(1);

      final moveArgs = verify(() => mockAssetMediaRepository.deleteAll(captureAny())).captured.single as List<String>;
      expect(moveArgs, ['local-trash']);
      final trashArgs =
          verify(() => mockTrashedLocalAssetRepository.trashLocalAsset(captureAny())).captured.single
              as Map<String, List<LocalAsset>>;
      expect(trashArgs.keys, ['album-a']);
      expect(trashArgs['album-a'], [localAssetToTrash]);
    });

    test('records only local assets that were moved to device trash', () async {
      final movedAsset = LocalAssetStub.image1.copyWith(id: 'moved-local', checksum: 'checksum-moved');
      final skippedAsset = LocalAssetStub.image2.copyWith(id: 'skipped-local', checksum: 'checksum-skipped');
      when(() => mockTrashedLocalAssetRepository.getToTrash()).thenAnswer(
        (_) async => {
          'album-a': [movedAsset],
          'album-b': [skippedAsset],
        },
      );
      when(() => mockAssetMediaRepository.deleteAll(any())).thenAnswer((_) async => ['moved-local']);

      await sut.processTrashedAssets({});

      final trashArgs =
          verify(() => mockTrashedLocalAssetRepository.trashLocalAsset(captureAny())).captured.single
              as Map<String, List<LocalAsset>>;
      expect(trashArgs.keys, ['album-a']);
      expect(trashArgs['album-a'], [movedAsset]);
    });

    test('does not attempt restore when repository has no assets to restore', () async {
      when(() => mockTrashedLocalAssetRepository.getToRestore()).thenAnswer((_) async => []);

      await sut.processTrashedAssets({});

      final trashedSnapshot =
          verify(() => mockTrashedLocalAssetRepository.processTrashSnapshot(captureAny())).captured.single
              as Iterable<TrashedAsset>;
      expect(trashedSnapshot, isEmpty);
      verifyNever(() => mockAssetMediaRepository.restoreAssetsFromTrash(any()));
      verifyNever(() => mockTrashedLocalAssetRepository.applyRestoredAssets(any()));
    });

    test('does not move local assets when repository finds nothing to trash', () async {
      when(() => mockTrashedLocalAssetRepository.getToTrash()).thenAnswer((_) async => {});

      await sut.processTrashedAssets({});

      verifyNever(() => mockAssetMediaRepository.deleteAll(any()));
      verifyNever(() => mockTrashedLocalAssetRepository.trashLocalAsset(any()));
    });
  });

  group('LocalSyncService - PlatformAsset conversion', () {
    test('toLocalAsset uses correct updatedAt timestamp', () {
      final platformAsset = PlatformAsset(
        id: 'test-id',
        name: 'test.jpg',
        type: AssetType.image.index,
        durationMs: 0,
        orientation: 0,
        isFavorite: false,
        createdAt: 1700000000,
        updatedAt: 1732000000,
        playbackStyle: PlatformAssetPlaybackStyle.image,
      );

      final localAsset = platformAsset.toLocalAsset();

      expect(localAsset.createdAt.millisecondsSinceEpoch ~/ 1000, 1700000000);
      expect(localAsset.updatedAt.millisecondsSinceEpoch ~/ 1000, 1732000000);
      expect(localAsset.updatedAt, isNot(localAsset.createdAt));
    });
  });
}
