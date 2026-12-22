import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/table/remote/asset.drift.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';

import '../repository_context.dart';

void main() {
  test('matching is off by default and each persisted setting works independently', () async {
    final ctx = MediumRepositoryContext();
    addTearDown(ctx.dispose);
    final user = (await ctx.newUser()).id;
    final time = DateTime.utc(2026, 10, 1, 12);
    await ctx.newLocalAlbum(id: 'selected', backupSelection: .selected);
    await ctx.newLocalAsset(
      id: 'phone-photo',
      name: 'IMG_20261001_120000.jpg',
      width: 4000,
      height: 3000,
      updatedAt: time,
    );
    await ctx.newLocalAsset(id: 'phone-video', name: 'VID_20261001_120000.mp4', type: .video, durationMs: 5000);
    await ctx.newLocalAlbumAsset(albumId: 'selected', assetId: 'phone-photo');
    await ctx.newLocalAlbumAsset(albumId: 'selected', assetId: 'phone-video');
    await ctx.newRemoteAsset(id: 'remote-photo', ownerId: user, width: 4000, height: 3000, updatedAt: time);
    await ctx.newRemoteAsset(id: 'remote-video', ownerId: user, type: .video, durationMs: 5000);
    for (final item in [
      (id: 'remote-photo', name: 'IMG_20261001_120000.jpg'),
      (id: 'remote-video', name: 'VID_20261001_120000.mp4'),
    ]) {
      await (ctx.db.update(ctx.db.remoteAssetEntity)..where((asset) => asset.id.equals(item.id))).write(
        RemoteAssetEntityCompanion(name: Value(item.name), libraryId: const Value('library')),
      );
    }
    final store = StoreRepository(ctx.db);
    final backup = ctx.db.backupRepository;
    expect(await backup.externalVideoMatchingEnabled(), isFalse);
    expect(await backup.externalPhotoMatchingEnabled(), isFalse);
    expect(await backup.getWeakMatchedCounts(user), (matched: 0, processing: 0));
    for (final remoteSyncComplete in [false, true]) {
      final candidates = await backup.getCandidates(
        user,
        onlyHashed: false,
        applyExternalMatching: true,
        remoteSyncComplete: remoteSyncComplete,
      );
      expect(candidates.map((asset) => asset.id), containsAll(['phone-photo', 'phone-video']));
    }
    await store.upsert(StoreKey.externalVideoTimelineMatch, true);
    expect(await backup.externalVideoMatchingEnabled(), isTrue);
    expect(await backup.externalPhotoMatchingEnabled(), isFalse);
    var candidates = await backup.getCandidates(
      user,
      onlyHashed: false,
      applyExternalMatching: true,
      remoteSyncComplete: true,
    );
    expect(candidates.map((asset) => asset.id), contains('phone-photo'));
    expect(candidates.map((asset) => asset.id), isNot(contains('phone-video')));
    await store.upsert(StoreKey.externalPhotoTimelineMatch, true);
    expect(await backup.externalPhotoMatchingEnabled(), isTrue);
    candidates = await backup.getCandidates(
      user,
      onlyHashed: false,
      applyExternalMatching: true,
      remoteSyncComplete: true,
    );
    expect(candidates, isEmpty);
    await store.upsert(StoreKey.externalVideoTimelineMatch, false);
    await store.upsert(StoreKey.externalPhotoMatchSize, true);
    candidates = await backup.getCandidates(
      user,
      onlyHashed: false,
      applyExternalMatching: true,
      remoteSyncComplete: true,
    );
    expect(candidates.map((asset) => asset.id), contains('phone-video'));
    expect(candidates.map((asset) => asset.id), contains('phone-photo'));
    expect(await backup.getWeakMatchedCounts(user), (matched: 0, processing: 0));
  });
}
