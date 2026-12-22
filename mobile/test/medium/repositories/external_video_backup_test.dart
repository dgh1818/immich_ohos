import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/table/remote/asset.drift.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/infrastructure/repositories/backup.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/utils/option.dart';

import '../repository_context.dart';

void main() {
  late MediumRepositoryContext ctx;
  late BackupRepository backup;
  late StoreRepository store;
  late String user;
  const name = 'DJI_20250924214750_0017_D_A01.MP4';

  setUp(() async {
    ctx = MediumRepositoryContext();
    backup = ctx.db.backupRepository;
    store = StoreRepository(ctx.db);
    user = (await ctx.newUser()).id;
    await ctx.newLocalAlbum(id: 'selected', backupSelection: .selected);
  });
  tearDown(() async => ctx.dispose());

  Future<void> local(String id, {String filename = name, int duration = 10500, bool hashed = true}) async {
    await ctx.newLocalAsset(
      id: id,
      name: filename,
      type: .video,
      durationMs: duration,
      checksumOption: hashed ? Option.some('local-$id') : const Option.none(),
    );
    await ctx.newLocalAlbumAsset(albumId: 'selected', assetId: id);
  }

  Future<void> remote(
    String id, {
    String filename = name,
    String? owner,
    String? library = 'library',
    int duration = 10500,
    AssetVisibility visibility = .timeline,
    DateTime? deletedAt,
  }) async {
    await ctx.newRemoteAsset(
      id: id,
      ownerId: owner ?? user,
      type: .video,
      durationMs: duration,
      checksum: 'remote-$id',
      visibility: visibility,
      deletedAt: deletedAt,
    );
    await (ctx.db.update(ctx.db.remoteAssetEntity)..where((asset) => asset.id.equals(id))).write(
      RemoteAssetEntityCompanion(name: Value(filename), libraryId: Value(library)),
    );
  }

  Future<List<String>> candidates({bool syncComplete = true}) async => (await backup.getCandidates(
    user,
    onlyHashed: false,
    applyExternalMatching: true,
    remoteSyncComplete: syncComplete,
  )).map((asset) => asset.id).toList();

  group('enabled external video matching', () {
    test('setting and completed sync control reversible upload suppression', () async {
      await local('phone');
      await remote('server', duration: 11500, visibility: .archive);
      expect(await candidates(), ['phone']);

      await store.upsert(StoreKey.externalVideoTimelineMatch, true);
      expect(await candidates(), isEmpty);
      expect(await backup.getWeakMatchedCounts(user), (matched: 1, processing: 0));
      expect((await ctx.db.localAssetRepository.get('phone'))?.checksum, 'local-phone');
      expect((await ctx.db.localAssetRepository.getRemovalCandidates(user, DateTime(2100))).assets, isEmpty);

      await store.upsert(StoreKey.externalVideoTimelineMatch, false);
      expect(await candidates(), ['phone']);
      expect(await backup.getWeakMatchedCounts(user), (matched: 0, processing: 0));

      await store.upsert(StoreKey.externalVideoTimelineMatch, true);
      await (ctx.db.delete(ctx.db.remoteAssetEntity)..where((asset) => asset.id.equals('server'))).go();
      expect(await candidates(), ['phone']);
    });

    test('incomplete sync defers videos instead of deciding from a partial remote index', () async {
      await local('video');
      final image = await ctx.newLocalAsset(id: 'image', checksum: 'image-hash');
      await ctx.newLocalAlbumAsset(albumId: 'selected', assetId: image.id);
      await store.upsert(StoreKey.externalVideoTimelineMatch, true);
      expect(await candidates(syncComplete: false), ['image']);
      expect(await candidates(), containsAll(['video', 'image']));
      await store.upsert(StoreKey.externalVideoTimelineMatch, false);
      expect(await candidates(syncComplete: false), containsAll(['video', 'image']));
    });

    test('queued video and unknown IDs are deferred, but known photo IDs are retained', () async {
      await local('video');
      await ctx.newLocalAsset(id: 'image', type: .image);
      await ctx.newLocalAsset(id: 'unknown-type', type: .other);
      expect(await backup.mediaOrUnknownIds(['video', 'image', 'missing', 'unknown-type']), {
        'video',
        'missing',
        'unknown-type',
      });
      expect(await backup.mediaOrUnknownIds([]), isEmpty);
    });

    test('does not suppress ambiguous, foreign, uploaded-only or deleted candidates', () async {
      final other = (await ctx.newUser()).id;
      await local('phone');
      await remote('other-owner', owner: other);
      await remote('uploaded', library: null);
      await remote('deleted', deletedAt: DateTime(2025));
      await store.upsert(StoreKey.externalVideoTimelineMatch, true);
      expect(await candidates(), ['phone']);

      await remote('server-a');
      expect(await candidates(), isEmpty);
      await remote('server-b');
      expect(await candidates(), ['phone']);
      await (ctx.db.delete(ctx.db.remoteAssetEntity)..where((asset) => asset.id.equals('server-b'))).go();
      await local('second-phone');
      expect((await candidates()).toSet(), {'phone', 'second-phone'});
    });

    test('reports unhashed weak matches separately without marking them backed up', () async {
      await local('phone', hashed: false);
      await remote('server');
      await store.upsert(StoreKey.externalVideoTimelineMatch, true);
      expect(await backup.getWeakMatchedCounts(user), (matched: 1, processing: 1));
      final counts = await backup.getAllCounts(user);
      expect(counts.total, 1);
      expect(counts.remainder, 1);
      expect(counts.processing, 1);
    });
  });
}
