import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/table/local/trashed_asset.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/models/timeline.model.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/backup.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/timeline.repository.dart';
import 'package:immich_mobile/platform/native_sync_api.g.dart';
import 'package:immich_mobile/platform/permission_api.g.dart';
import 'package:immich_mobile/utils/datetime_helpers.dart';
import 'package:immich_mobile/utils/migration.dart';
import 'package:mocktail/mocktail.dart';

import '../../medium/repository_context.dart';
import '../../service.mocks.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MediumRepositoryContext ctx;
  late MockNativeSyncApi nativeSyncApi;
  late MockPermissionApi permissionApi;

  setUpAll(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    ctx = MediumRepositoryContext();
    await StoreService.init(storeRepository: StoreRepository(ctx.db), listenUpdates: false);
  });

  setUp(() async {
    nativeSyncApi = MockNativeSyncApi();
    permissionApi = MockPermissionApi();
    await Store.clear();
    await ctx.db.delete(ctx.db.localAssetEntity).go();
    await ctx.db.delete(ctx.db.trashedLocalAssetEntity).go();
    when(() => permissionApi.hasManageMediaPermission()).thenAnswer((_) async => true);
    when(
      () => nativeSyncApi.getAlbums(),
    ).thenAnswer((_) async => [PlatformAlbum(id: 'album', name: 'album', isCloud: false, assetCount: 1)]);
    when(() => nativeSyncApi.getAssetsForAlbum('album')).thenAnswer((_) async => []);
    when(() => nativeSyncApi.getTrashedAssets()).thenAnswer((_) async => {});
  });

  tearDownAll(() async {
    debugDefaultTargetPlatformOverride = null;
    await Store.clear();
    await ctx.dispose();
  });

  test('heals dates from MediaStore', () async {
    final wrongDate = DateTime.utc(2026);
    final platformDate = DateTime.utc(2019, 3, 15, 10, 30);
    await Store.put(StoreKey.version, 26);
    await ctx.newLocalAsset(id: 'local', createdAt: wrongDate, updatedAt: platformDate);
    await ctx.newTrashedLocalAsset(
      id: 'trashed',
      albumId: 'album',
      createdAt: wrongDate,
      updatedAt: platformDate,
      source: TrashOrigin.localSync,
    );
    when(() => nativeSyncApi.getAssetsForAlbum('album')).thenAnswer((_) async => [_asset('local', platformDate)]);
    // the generated api hands back a cast view over plain lists
    when(() => nativeSyncApi.getTrashedAssets()).thenAnswer(
      (_) async => <Object?, Object?>{
        'album': <Object?>[_asset('trashed', platformDate)],
      }.cast<String, List<PlatformAsset>>(),
    );

    await migrateDatabaseIfNeeded(ctx.db, nativeSyncApi, permissionApi);

    final local = await (ctx.db.select(ctx.db.localAssetEntity)..where((row) => row.id.equals('local'))).getSingle();
    final trashed = await (ctx.db.select(
      ctx.db.trashedLocalAssetEntity,
    )..where((row) => row.id.equals('trashed'))).getSingle();
    expect(local.createdAt, platformDate);
    expect(trashed.createdAt, platformDate);
    expect(Store.tryGet(StoreKey.version), targetVersion);
  });

  test('keeps EXIF date without trash access', () async {
    final modifiedAt = DateTime.utc(2025);
    final takenAt = DateTime.utc(2026);
    await Store.put(StoreKey.version, 26);
    await ctx.newLocalAsset(id: 'exif', createdAt: takenAt, updatedAt: modifiedAt);
    when(
      () => nativeSyncApi.getAssetsForAlbum('album'),
    ).thenAnswer((_) async => [_asset('exif', takenAt, updatedAt: modifiedAt)]);
    when(() => permissionApi.hasManageMediaPermission()).thenAnswer((_) async => false);

    await migrateDatabaseIfNeeded(ctx.db, nativeSyncApi, permissionApi);

    final asset = await (ctx.db.select(ctx.db.localAssetEntity)..where((row) => row.id.equals('exif'))).getSingle();
    expect(asset.createdAt, takenAt);
    expect(Store.tryGet(StoreKey.version), targetVersion);
    verifyNever(() => nativeSyncApi.getTrashedAssets());
  });

  test('completes when MediaStore is empty', () async {
    final wrongDate = DateTime.utc(2026);
    await Store.put(StoreKey.version, 26);
    await ctx.newLocalAsset(id: 'local', createdAt: wrongDate);
    when(() => nativeSyncApi.getAlbums()).thenAnswer((_) async => []);

    await migrateDatabaseIfNeeded(ctx.db, nativeSyncApi, permissionApi);

    final asset = await (ctx.db.select(ctx.db.localAssetEntity)..where((row) => row.id.equals('local'))).getSingle();
    expect(asset.createdAt, wrongDate);
    expect(Store.tryGet(StoreKey.version), targetVersion);
    verify(() => nativeSyncApi.getTrashedAssets()).called(1);
  });

  test('completes when MediaStore read fails', () async {
    final wrongDate = DateTime.utc(2026);
    await Store.put(StoreKey.version, 26);
    await ctx.newLocalAsset(id: 'local', createdAt: wrongDate);
    when(() => nativeSyncApi.getAlbums()).thenThrow(StateError('query failed'));

    await migrateDatabaseIfNeeded(ctx.db, nativeSyncApi, permissionApi);

    final asset = await (ctx.db.select(ctx.db.localAssetEntity)..where((row) => row.id.equals('local'))).getSingle();
    expect(asset.createdAt, wrongDate);
    expect(Store.tryGet(StoreKey.version), targetVersion);
  });

  test('clamps out-of-range date and completes migration', () async {
    final wrongDate = DateTime.utc(2026);
    await Store.put(StoreKey.version, 26);
    await ctx.newLocalAsset(id: 'local', createdAt: wrongDate);
    when(
      () => nativeSyncApi.getAssetsForAlbum('album'),
    ).thenAnswer((_) async => [_asset('local', DateTime.utc(144769, 11, 18, 12, 38, 32))]);

    await migrateDatabaseIfNeeded(ctx.db, nativeSyncApi, permissionApi);

    final asset = await (ctx.db.select(ctx.db.localAssetEntity)..where((row) => row.id.equals('local'))).getSingle();
    expect(asset.createdAt, DateTime.utc(9999, 12, 31));
    expect(Store.tryGet(StoreKey.version), targetVersion);
  });

  test('OHOS repairs missing local timeline dates without re-queuing backed-up media', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
    addTearDown(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
    await Store.put(StoreKey.version, 28);
    final user = await ctx.newUser(id: 'group-date-user');
    final createdAt = DateTime.utc(2026, 12, 4, 12);
    await ctx.newLocalAlbum(id: 'group-date-album', backupSelection: BackupSelection.selected);
    final assets = [
      (id: 'missing-photo', checksum: 'photo-checksum', type: AssetType.image, remoteId: null),
      (id: 'missing-video', checksum: 'new-video-checksum', type: AssetType.video, remoteId: null),
      (id: 'backed-up-photo', checksum: 'backed-photo-checksum', type: AssetType.image, remoteId: 'remote-photo'),
      (id: 'backed-up-video', checksum: 'video-checksum', type: AssetType.video, remoteId: 'remote-video'),
    ];
    for (final asset in assets) {
      await ctx.newLocalAsset(id: asset.id, createdAt: createdAt, type: asset.type, checksum: asset.checksum);
      await ctx.newLocalAlbumAsset(albumId: 'group-date-album', assetId: asset.id);
      if (asset.remoteId != null) {
        await ctx.newRemoteAsset(
          id: asset.remoteId,
          ownerId: user.id,
          checksum: asset.checksum,
          type: asset.type,
          createdAt: createdAt,
        );
      }
    }
    await ctx.newLocalAsset(id: 'valid-date', createdAt: createdAt, checksum: 'unchanged-checksum');
    await ctx.db.customStatement("UPDATE local_asset_entity SET group_date = NULL WHERE id != 'valid-date'");
    await ctx.db.customStatement("UPDATE local_asset_entity SET group_date = '2001-02-03' WHERE id = 'valid-date'");

    final timeline = TimelineRepository(ctx.db).main([user.id], GroupAssetsBy.day);
    expect((await timeline.assetSource(0, 10)).map((asset) => asset.remoteId).toSet(), {
      'remote-photo',
      'remote-video',
    });
    final backup = BackupRepository(ctx.db);
    expect((await backup.getCandidates(user.id)).map((asset) => asset.id).toSet(), {'missing-photo', 'missing-video'});
    final remoteBefore = await ctx.db.select(ctx.db.remoteAssetEntity).get();

    await migrateDatabaseIfNeeded(ctx.db, nativeSyncApi, permissionApi);

    final rows = await ctx.db.select(ctx.db.localAssetEntity).get();
    final byId = {for (final asset in rows) asset.id: asset};
    for (final asset in assets) {
      expect(byId[asset.id]!.groupDate, timelineGroupDate(createdAt.toLocal()));
      expect(byId[asset.id]!.checksum, asset.checksum);
    }
    expect(byId['valid-date']!.groupDate, '2001-02-03');
    expect(byId['valid-date']!.checksum, 'unchanged-checksum');
    expect(await ctx.db.select(ctx.db.remoteAssetEntity).get(), remoteBefore);
    final visible = await timeline.assetSource(0, 10);
    expect(visible.map((asset) => asset.localId).toSet(), {
      'missing-photo',
      'missing-video',
      'backed-up-photo',
      'backed-up-video',
    });
    expect(visible.where((asset) => asset.remoteId == 'remote-photo').single.localId, 'backed-up-photo');
    expect(visible.where((asset) => asset.remoteId == 'remote-video').single.localId, 'backed-up-video');
    expect((await backup.getCandidates(user.id)).map((asset) => asset.id).toSet(), {'missing-photo', 'missing-video'});

    await migrateDatabaseIfNeeded(ctx.db, nativeSyncApi, permissionApi);
    expect(await ctx.db.select(ctx.db.localAssetEntity).get(), rows);
    expect(Store.tryGet(StoreKey.version), 28);
  });

  test('OHOS upgrade from version 27 still backfills existing timeline dates', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
    addTearDown(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
    await Store.put(StoreKey.version, 27);
    final createdAt = DateTime.utc(2026, 12, 4, 12);
    await ctx.newLocalAsset(id: 'old-version-photo', createdAt: createdAt, checksum: 'old-checksum');
    await ctx.db.customStatement("UPDATE local_asset_entity SET group_date = NULL WHERE id = 'old-version-photo'");

    await migrateDatabaseIfNeeded(ctx.db, nativeSyncApi, permissionApi);

    final asset = await ctx.db.managers.localAssetEntity
        .filter((row) => row.id.equals('old-version-photo'))
        .getSingle();
    expect(asset.groupDate, timelineGroupDate(createdAt.toLocal()));
    expect(asset.checksum, 'old-checksum');
    expect(Store.tryGet(StoreKey.version), 28);
  });
}

class MockPermissionApi extends Mock implements PermissionApi {}

PlatformAsset _asset(String id, DateTime createdAt, {DateTime? updatedAt}) => PlatformAsset(
  id: id,
  name: '$id.jpg',
  type: 1,
  createdAt: createdAt.millisecondsSinceEpoch ~/ 1000,
  updatedAt: (updatedAt ?? createdAt).millisecondsSinceEpoch ~/ 1000,
  durationMs: 0,
  orientation: 0,
  isFavorite: false,
  playbackStyle: PlatformAssetPlaybackStyle.image,
);
