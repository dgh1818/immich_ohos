import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/table/local/asset.drift.dart';
import 'package:immich_mobile/data/db/main/table/remote/asset.drift.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/infrastructure/repositories/backup.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/ohos_live_photo_checksum.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';

import '../repository_context.dart';

void main() {
  test('OHOS engines share one pairing seed before login and preserve existing IDs', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final ctx = MediumRepositoryContext();
    addTearDown(ctx.dispose);
    final repo = StoreRepository(ctx.db);
    Future<String> readSeed() async {
      final store = await StoreService.create(storeRepository: repo, listenUpdates: false);
      addTearDown(store.dispose);
      return store.get(StoreKey.deviceId);
    }

    final ids = await Future.wait([readSeed(), readSeed()]);
    expect(ids.first, isNotEmpty);
    expect(ids.last, ids.first);
    expect(await readSeed(), ids.first);
    await repo.upsert(StoreKey.deviceId, 'legacy');
    expect(await repo.ensureOhosDeviceId(), 'legacy');
    expect(await readSeed(), 'legacy');
    await repo.upsert(StoreKey.deviceId, '');
    expect(await readSeed(), isNotEmpty);
  });

  test('legacy matches use the current original, owner and video before and after ANALYZE', () async {
    final ctx = MediumRepositoryContext();
    addTearDown(ctx.dispose);
    final user = (await ctx.newUser()).id;
    final other = (await ctx.newUser()).id;
    await ctx.db.customStatement('''CREATE TABLE IF NOT EXISTS ohos_live_photo_checksum (
      asset_id TEXT, original_checksum TEXT, upload_checksum TEXT, PRIMARY KEY (asset_id, original_checksum))''');
    await ctx.newLocalAsset(id: 'phone', checksum: 'original');
    await ctx.newLocalAsset(id: 'different', checksum: 'original');
    await ctx.newRemoteAsset(id: 'video', ownerId: user, type: .video);
    await ctx.newRemoteAsset(id: 'photo', ownerId: user, checksum: 'embedded', livePhotoVideoId: 'video');
    await saveOhosLivePhotoChecksum(ctx.db, 'phone', 'original', 'embedded');
    await ctx.db.customStatement('UPDATE local_asset_entity SET playback_style = 4');
    final album = await ctx.newLocalAlbum(backupSelection: BackupSelection.selected);
    for (final id in ['phone', 'different']) {
      await ctx.newLocalAlbumAsset(albumId: album.id, assetId: id);
    }
    final backup = BackupRepository(ctx.db);
    expect(await backup.getAllCounts(user, isOhos: true), (total: 2, remainder: 1, processing: 0));
    await ctx.db.customStatement('UPDATE local_asset_entity SET unsupported = 1');
    expect(await backup.getAllCounts(user, isOhos: true), (total: 1, remainder: 0, processing: 0));
    expect(await backup.getAllCounts(other, isOhos: true), (total: 0, remainder: 0, processing: 0));
    final match = ohosLivePhotoChecksumMatch('l', 'r', isOhos: true);
    final sql =
        'SELECT l.id FROM local_asset_entity l WHERE EXISTS '
        '(SELECT 1 FROM remote_asset_entity r WHERE $match AND likely(r.owner_id = ?1))';
    Future<List<String>> matched(String owner) =>
        ctx.db.customSelect(sql, variables: [Variable.withString(owner)]).map((row) => row.read<String>('id')).get();
    // Keep the planner fixture large enough that a full scan is not cheaper.
    await ctx.db.customStatement('''WITH RECURSIVE n(i) AS
      (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 1000)
      INSERT INTO remote_asset_entity (id, owner_id, name, checksum, type, created_at, updated_at,
        local_date_time, group_date, is_favorite, is_edited, visibility)
      SELECT 'r'||i, owner_id, name, 'c'||i, type, created_at, updated_at,
        local_date_time, group_date, is_favorite, is_edited, visibility
      FROM remote_asset_entity, n WHERE id = 'photo' ''');
    for (final analyze in [false, true]) {
      if (analyze) {
        await ctx.db.customStatement('ANALYZE');
      }
      expect(await matched(user), ['phone']);
      expect(await matched(other), isEmpty);
      final plan = await ctx.db
          .customSelect('EXPLAIN QUERY PLAN $sql', variables: [Variable.withString(user)])
          .map((row) => row.read<String>('detail'))
          .get();
      expect(plan, contains(contains('idx_remote_asset_checksum')));
      expect(plan, isNot(contains(contains('SCAN r'))));
    }
    await ctx.db.customStatement("UPDATE remote_asset_entity SET live_photo_video_id = NULL WHERE id = 'photo'");
    expect(await matched(user), isEmpty);
    await ctx.db.customStatement("UPDATE remote_asset_entity SET live_photo_video_id = 'video' WHERE id = 'photo'");
    await ctx.db.customStatement("UPDATE local_asset_entity SET checksum = 'changed' WHERE id = 'phone'");
    expect(await matched(user), isEmpty);
    await ctx.db.customStatement('UPDATE local_asset_entity SET checksum = NULL');
    expect(await matched(user), isEmpty);
  });

  test('a matching checksum is not a completed live backup when the server has no video', () async {
    final ctx = MediumRepositoryContext();
    addTearDown(ctx.dispose);
    final user = (await ctx.newUser()).id;
    await ctx.db.customStatement('''CREATE TABLE IF NOT EXISTS ohos_live_photo_checksum (
      asset_id TEXT, original_checksum TEXT, upload_checksum TEXT)''');
    await ctx.newLocalAsset(id: 'phone', checksum: 'same');
    await ctx.newRemoteAsset(id: 'server', ownerId: user, checksum: 'same');
    final album = await ctx.newLocalAlbum(backupSelection: BackupSelection.selected);
    await ctx.newLocalAlbumAsset(albumId: album.id, assetId: 'phone');
    final backup = BackupRepository(ctx.db);
    expect(await backup.hasUploadedStill(user, 'same'), isTrue);
    expect(await backup.hasUploadedStill('other', 'same'), isFalse);
    expect(await backup.hasUploadedStill(user, null), isFalse);
    final local = ctx.db.update(ctx.db.localAssetEntity)..where((a) => a.id.equals('phone'));
    final remote = ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server'));
    Future<int> matchingRows() async =>
        (await ctx.db
                .customSelect(
                  'SELECT count(*) AS count FROM local_asset_entity l JOIN remote_asset_entity r '
                  'ON ${ohosLivePhotoChecksumMatch('l', 'r', isOhos: true)}',
                )
                .getSingle())
            .read<int>('count');

    await local.write(const LocalAssetEntityCompanion(playbackStyle: Value(AssetPlaybackStyle.livePhoto)));
    expect(await matchingRows(), 0);
    expect((await backup.getCandidates(user, pendingMotion: true)).single.id, 'phone');
    expect(await backup.getCandidates('other', pendingMotion: true), isEmpty);
    expect(await backup.getCandidates(user, pendingMotion: true, onlyId: 'other'), isEmpty);
    await ctx.newRemoteAsset(id: 'motion', ownerId: user, type: .video);
    await remote.write(const RemoteAssetEntityCompanion(livePhotoVideoId: Value('motion')));
    expect(await matchingRows(), 1);
    expect(await backup.getCandidates(user, pendingMotion: true), isEmpty);
    await remote.write(const RemoteAssetEntityCompanion(livePhotoVideoId: Value(null)));
    await local.write(const LocalAssetEntityCompanion(playbackStyle: Value(AssetPlaybackStyle.image)));
    expect(await matchingRows(), 1);
  });
}
