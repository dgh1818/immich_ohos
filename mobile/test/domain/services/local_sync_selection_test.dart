import 'dart:async';

import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/services/local_album.service.dart';
import 'package:immich_mobile/domain/services/local_sync.service.dart';
import 'package:immich_mobile/infrastructure/repositories/local_album.repository.dart';
import 'package:immich_mobile/platform/native_sync_api_ohos.g.dart';
import 'package:immich_mobile/providers/backup/backup_album.provider.dart';
import 'package:mocktail/mocktail.dart';

import '../../infrastructure/repository.mock.dart';
import '../../medium/repository_context.dart';
import '../../repository.mocks.dart';
import '../../service.mocks.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final platform in [TargetPlatform.android, TargetPlatform.ohos, TargetPlatform.iOS]) {
    for (final (initial, selected) in [
      (BackupSelection.none, BackupSelection.selected),
      (BackupSelection.none, BackupSelection.excluded),
      (BackupSelection.selected, BackupSelection.none),
    ]) {
      test('$platform keeps $selected when a full sync writes an older $initial selection', () async {
        debugDefaultTargetPlatformOverride = platform;
        final db = Drift(drift.DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
        final repository = LocalAlbumRepository(db);
        final native = MockNativeSyncApiOhos();
        final now = DateTime.utc(2026, 12, 1);
        final album = LocalAlbum(id: 'album', name: 'Camera', updatedAt: now, backupSelection: initial);
        final asset = LocalAsset(
          id: 'photo',
          name: 'photo.jpg',
          type: AssetType.image,
          createdAt: now,
          updatedAt: now,
          durationMs: 0,
          playbackStyle: AssetPlaybackStyle.image,
          isEdited: false,
        );
        await repository.upsert(album, toUpsert: [asset]);
        final snapshot = (await repository.getAll()).single;
        final notifier = BackupAlbumNotifier(LocalAlbumService(repository));
        await notifier.getAll();
        addTearDown(() async {
          notifier.dispose();
          debugDefaultTargetPlatformOverride = null;
          await db.close();
        });

        final entered = Completer<void>();
        final response = Completer<List<PlatformAsset>>();
        when(() => native.getAssetsForAlbum('album')).thenAnswer((_) {
          entered.complete();
          return response.future;
        });
        when(() => native.getAlbums()).thenAnswer(
          (_) async => [
            PlatformAlbum(
              id: 'album',
              name: 'Camera',
              isCloud: false,
              assetCount: 1,
              updatedAt: now.millisecondsSinceEpoch ~/ 1000 + 1,
            ),
          ],
        );
        when(() => native.checkpointSync()).thenAnswer((_) async {});
        final service = LocalSyncService(
          localAlbumRepository: repository,
          localAssetRepository: MockLocalAssetRepository(),
          trashedLocalAssetRepository: MockTrashedLocalAssetRepository(),
          assetMediaRepository: MockAssetMediaRepository(),
          permissionRepository: MockPermissionRepository(),
          nativeSyncApi: native,
        );
        final sync = service.fullSync();
        await entered.future;
        switch (selected) {
          case BackupSelection.selected:
            await notifier.selectAlbum(snapshot);
          case BackupSelection.excluded:
            await notifier.excludeAlbum(snapshot);
          case BackupSelection.none:
            await notifier.deselectAlbum(snapshot);
        }
        response.complete([
          PlatformAsset(
            id: 'photo',
            name: 'photo.jpg',
            type: AssetType.image.index,
            createdAt: now.millisecondsSinceEpoch ~/ 1000,
            updatedAt: now.millisecondsSinceEpoch ~/ 1000,
            durationMs: 0,
            orientation: 0,
            isFavorite: false,
            playbackStyle: PlatformAssetPlaybackStyle.image,
          ),
        ]);
        await sync;

        final saved = (await repository.getAll()).single;
        expect(saved.backupSelection, selected);
        expect(saved.updatedAt, now.add(const Duration(seconds: 1)));
        expect((await repository.getAssets('album')).single.id, 'photo');
      });
    }
  }

  test('changing selection does not restore stale album metadata', () async {
    final db = Drift(drift.DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
    addTearDown(db.close);
    final repository = LocalAlbumRepository(db);
    final now = DateTime.utc(2026, 12, 1);
    final album = LocalAlbum(id: 'album', name: 'Camera', updatedAt: now);
    await repository.upsert(album);
    await repository.upsert(album.copyWith(name: 'Updated', updatedAt: now.add(const Duration(seconds: 1))));

    await LocalAlbumService(repository).update(album.copyWith(backupSelection: BackupSelection.selected));

    final saved = (await repository.getAll()).single;
    expect(saved.backupSelection, BackupSelection.selected);
    expect(saved.name, 'Updated');
    expect(saved.updatedAt, now.add(const Duration(seconds: 1)));
  });

  test('sync and selection preserve a linked remote album', () async {
    final ctx = MediumRepositoryContext();
    addTearDown(ctx.dispose);
    final user = await ctx.newUser(id: 'user');
    await ctx.newRemoteAlbum(id: 'remote', ownerId: user.id);
    final repository = LocalAlbumRepository(ctx.db);
    final album = LocalAlbum(id: 'album', name: 'Camera', updatedAt: DateTime.utc(2026, 12, 1));
    await repository.upsert(album);
    await repository.linkRemoteAlbum(album.id, 'remote');

    await repository.upsert(album.copyWith(name: 'Updated'));
    await LocalAlbumService(repository).update(album.copyWith(backupSelection: BackupSelection.selected));

    final saved = (await repository.getAll()).single;
    expect(saved.linkedRemoteAlbumId, 'remote');
    expect(saved.name, 'Updated');
    expect(saved.backupSelection, BackupSelection.selected);
  });

  test('a platform read failure preserves the album index and checksum', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
    final db = Drift(drift.DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
    addTearDown(() async {
      debugDefaultTargetPlatformOverride = null;
      await db.close();
    });
    final repository = LocalAlbumRepository(db);
    final native = MockNativeSyncApiOhos();
    final now = DateTime.utc(2026, 12, 1);
    final album = LocalAlbum(id: 'album', name: 'Camera', updatedAt: now, backupSelection: BackupSelection.selected);
    final asset = LocalAsset(
      id: 'photo',
      name: 'photo.jpg',
      type: AssetType.image,
      createdAt: now,
      updatedAt: now,
      playbackStyle: AssetPlaybackStyle.image,
      isEdited: false,
    );
    await repository.upsert(album, toUpsert: [asset]);
    await db.customStatement("UPDATE local_asset_entity SET checksum = 'existing' WHERE id = 'photo'");
    final snapshot = (await repository.getAll()).single;
    when(() => native.getAssetsForAlbum('album')).thenThrow(PlatformException(code: 'get-assets-for-album-failed'));
    final service = LocalSyncService(
      localAlbumRepository: repository,
      localAssetRepository: MockLocalAssetRepository(),
      trashedLocalAssetRepository: MockTrashedLocalAssetRepository(),
      assetMediaRepository: MockAssetMediaRepository(),
      permissionRepository: MockPermissionRepository(),
      nativeSyncApi: native,
    );
    await service.fullDiff(snapshot, snapshot.copyWith(updatedAt: now.add(const Duration(seconds: 1))));
    expect((await repository.getAll()).single.backupSelection, BackupSelection.selected);
    expect((await repository.getAssets('album')).single.checksum, 'existing');
  });
}
