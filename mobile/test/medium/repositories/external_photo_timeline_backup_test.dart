import 'dart:async';

import 'package:drift/drift.dart' hide isNull;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/table/local/asset.drift.dart';
import 'package:immich_mobile/data/db/main/table/remote/asset.drift.dart';
import 'package:immich_mobile/data/db/main/table/remote/exif.drift.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/timeline.repository.dart';
import 'package:immich_mobile/platform/native_sync_api_ohos.g.dart';
import 'package:intl/date_symbol_data_local.dart';

import '../repository_context.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MediumRepositoryContext ctx;
  late StoreRepository store;
  late String user;
  final modified = DateTime.utc(2026, 10, 1, 12);
  const name = 'IMG_20261001_120000.jpg';

  setUpAll(() async => initializeDateFormatting());
  setUp(() async {
    ctx = MediumRepositoryContext();
    store = StoreRepository(ctx.db);
    user = (await ctx.newUser()).id;
    await ctx.newAuthUser(id: user);
    await ctx.newLocalAlbum(id: 'selected', backupSelection: .selected);
    await ctx.newLocalAsset(id: 'phone', name: name, checksum: 'local', width: 4000, height: 3000, updatedAt: modified);
    await ctx.newLocalAlbumAsset(albumId: 'selected', assetId: 'phone');
    await ctx.newRemoteAsset(
      id: 'server',
      ownerId: user,
      checksum: 'external',
      width: 4000,
      height: 3000,
      updatedAt: modified.add(const Duration(seconds: 2)),
    );
    await (ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server'))).write(
      const RemoteAssetEntityCompanion(name: Value(name), libraryId: Value('library')),
    );
  });
  tearDown(() async => ctx.dispose());

  Future<List<BaseAsset>> timeline({required bool photos}) async {
    final query = TimelineRepository(
      ctx.db,
    ).main([user], .day, weakPairOwnerId: user, matchVideos: false, matchPhotos: photos);
    final buckets = await query
        .bucketSource()
        .firstWhere((buckets) => buckets.fold(0, (int total, bucket) => total + bucket.assetCount) == (photos ? 1 : 2))
        .timeout(const Duration(seconds: 5));
    final assets = await query.assetSource(0, 100);
    expect(buckets.fold(0, (int total, bucket) => total + bucket.assetCount), assets.length);
    return assets;
  }

  Future<List<LocalAsset>> candidates({bool synced = true}) => ctx.db.backupRepository.getCandidates(
    user,
    onlyHashed: false,
    applyExternalMatching: true,
    remoteSyncComplete: synced,
  );

  group('enabled external photo matching', () {
    test('same-size cloud duplicates display once and skip backup without deleting any files', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.immich_mobile.NativeSyncApiOhos.getPhotoSizes',
        NativeSyncApiOhos.pigeonChannelCodec,
      );
      messenger.setMockDecodedMessageHandler(
        channel,
        (_) async => [
          {
            'phone': [1000, modified.millisecondsSinceEpoch ~/ 1000],
          },
        ],
      );
      addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
      await ctx.newRemoteAsset(
        id: 'server-duplicate',
        ownerId: user,
        checksum: 'different-external-checksum',
        width: 4000,
        height: 3000,
        updatedAt: modified,
      );
      await (ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server-duplicate'))).write(
        const RemoteAssetEntityCompanion(name: Value(name), libraryId: Value('library')),
      );
      for (final id in ['server', 'server-duplicate']) {
        await ctx.db
            .into(ctx.db.remoteExifEntity)
            .insert(RemoteExifEntityCompanion.insert(assetId: id, fileSize: const Value(1000)));
      }
      await store.upsert(StoreKey.externalPhotoTimelineMatch, true);
      await store.upsert(StoreKey.externalPhotoMatchSize, true);

      final assets = await timeline(photos: true);
      expect(assets, hasLength(1));
      expect(assets.single, isA<RemoteAsset>());
      expect((assets.single as RemoteAsset).isWeaklyMatched, isTrue);
      expect(await candidates(), isEmpty);
      expect(await ctx.db.backupRepository.getWeakMatchedCounts(user), (matched: 1, processing: 0));
      expect(await ctx.db.remoteAssetEntity.count().getSingle(), 2);
      expect((await ctx.db.localAssetRepository.get('phone'))?.checksum, 'local');

      await store.upsert(StoreKey.externalPhotoTimelineMatch, false);
      final query = TimelineRepository(ctx.db).main([user], .day, weakPairOwnerId: user, matchVideos: false);
      expect(await query.assetSource(0, 100), hasLength(3));
      expect((await candidates()).map((asset) => asset.id), contains('phone'));

      await (ctx.db.update(ctx.db.remoteExifEntity)..where((e) => e.assetId.equals('server-duplicate'))).write(
        const RemoteExifEntityCompanion(fileSize: Value(1001)),
      );
      await store.upsert(StoreKey.externalPhotoTimelineMatch, true);
      final unmatched = TimelineRepository(
        ctx.db,
      ).main([user], .day, weakPairOwnerId: user, matchVideos: false, matchPhotos: true);
      expect(await unmatched.assetSource(0, 100), hasLength(3));
      expect((await candidates()).map((asset) => asset.id), contains('phone'));
    });

    test('duplicate cloud stills keep the local moving photo eligible for backup', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.immich_mobile.NativeSyncApiOhos.getPhotoSizes',
        NativeSyncApiOhos.pigeonChannelCodec,
      );
      messenger.setMockDecodedMessageHandler(
        channel,
        (_) async => [
          {
            'phone': [1260, modified.millisecondsSinceEpoch ~/ 1000, 1000],
          },
        ],
      );
      addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
      await (ctx.db.update(ctx.db.localAssetEntity)..where((a) => a.id.equals('phone'))).write(
        const LocalAssetEntityCompanion(playbackStyle: Value(AssetPlaybackStyle.livePhoto)),
      );
      await ctx.newRemoteAsset(
        id: 'server-duplicate',
        ownerId: user,
        checksum: 'different-external-checksum',
        width: 4000,
        height: 3000,
        updatedAt: modified,
      );
      await (ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server-duplicate'))).write(
        const RemoteAssetEntityCompanion(name: Value(name), libraryId: Value('library')),
      );
      for (final id in ['server', 'server-duplicate']) {
        await ctx.db
            .into(ctx.db.remoteExifEntity)
            .insert(RemoteExifEntityCompanion.insert(assetId: id, fileSize: const Value(1000)));
      }
      await store.upsert(StoreKey.externalPhotoTimelineMatch, true);
      await store.upsert(StoreKey.externalPhotoMatchSize, true);

      final assets = await timeline(photos: true);
      expect(assets.single, isA<LocalAsset>());
      expect(assets.single.remoteId, isNull);
      expect((await candidates()).map((asset) => asset.id), contains('phone'));
      expect(await ctx.db.remoteAssetEntity.count().getSingle(), 2);
    });

    test('shows timeline buckets while the first match is still being checked', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.immich_mobile.NativeSyncApiOhos.getPhotoSizes',
        NativeSyncApiOhos.pigeonChannelCodec,
      );
      final sizes = Completer<Object?>();
      messenger.setMockDecodedMessageHandler(channel, (_) => sizes.future);
      addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
      await ctx.db
          .into(ctx.db.remoteExifEntity)
          .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(1000)));
      await store.upsert(StoreKey.externalPhotoMatchSize, true);
      final query = TimelineRepository(
        ctx.db,
      ).main([user], .day, weakPairOwnerId: user, matchVideos: false, matchPhotos: true);
      final first = Completer<int>();
      final matched = Completer<int>();
      final subscription = query.bucketSource().listen((buckets) {
        final total = buckets.fold(0, (int value, bucket) => value + bucket.assetCount);
        if (!first.isCompleted) {
          first.complete(total);
        } else if (total == 1 && !matched.isCompleted) {
          matched.complete(total);
        }
      });
      addTearDown(subscription.cancel);
      expect(await first.future.timeout(const Duration(seconds: 5)), 2);
      sizes.complete([
        {
          'phone': [1000, modified.millisecondsSinceEpoch ~/ 1000],
        },
      ]);
      expect(await matched.future.timeout(const Duration(seconds: 5)), 1);
    });

    test('a moving photo with matching total size is shown once and excluded from automatic backup', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.immich_mobile.NativeSyncApiOhos.getPhotoSizes',
        NativeSyncApiOhos.pigeonChannelCodec,
      );
      messenger.setMockDecodedMessageHandler(
        channel,
        (_) async => [
          {
            'phone': [1260, modified.millisecondsSinceEpoch ~/ 1000],
          },
        ],
      );
      addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
      await (ctx.db.update(ctx.db.localAssetEntity)..where((a) => a.id.equals('phone'))).write(
        const LocalAssetEntityCompanion(playbackStyle: Value(AssetPlaybackStyle.livePhoto)),
      );
      await ctx.newRemoteAsset(id: 'motion', ownerId: user, type: .video);
      await (ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('motion'))).write(
        const RemoteAssetEntityCompanion(visibility: Value(AssetVisibility.hidden)),
      );
      await (ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server'))).write(
        const RemoteAssetEntityCompanion(livePhotoVideoId: Value('motion')),
      );
      await ctx.db
          .into(ctx.db.remoteExifEntity)
          .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(1000)));
      await ctx.db
          .into(ctx.db.remoteExifEntity)
          .insert(RemoteExifEntityCompanion.insert(assetId: 'motion', fileSize: const Value(200)));
      await store.upsert(StoreKey.externalPhotoTimelineMatch, true);
      await store.upsert(StoreKey.externalPhotoMatchSize, true);

      final assets = await timeline(photos: true);
      expect(assets, hasLength(1));
      expect((assets.single as RemoteAsset).isWeaklyMatched, isTrue);
      expect(await candidates(), isEmpty);
      expect((await ctx.db.backupRepository.getAllCounts(user)).remainder, 1);
      expect((await ctx.db.localAssetRepository.getRemovalCandidates(user, DateTime(2100))).assets, isEmpty);
    });

    test('a matching local moving photo replaces a server still without marking it backed up', () async {
      await (ctx.db.update(ctx.db.localAssetEntity)..where((a) => a.id.equals('phone'))).write(
        const LocalAssetEntityCompanion(playbackStyle: Value(AssetPlaybackStyle.livePhoto)),
      );
      await (ctx.db.update(
        ctx.db.remoteAssetEntity,
      )..where((a) => a.id.equals('server'))).write(const RemoteAssetEntityCompanion(checksum: Value('local')));
      await store.upsert(StoreKey.externalPhotoTimelineMatch, true);
      await store.upsert(StoreKey.externalPhotoMatchSize, false);
      final assets = await timeline(photos: true);
      expect(assets.single, isA<LocalAsset>());
      expect(assets.single.localId, 'phone');
      expect(assets.single.remoteId, isNull);
      expect((assets.single as LocalAsset).playbackStyle, AssetPlaybackStyle.livePhoto);
    });

    test('without a server video, still metadata merges the display but remains eligible for backup', () async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.immich_mobile.NativeSyncApiOhos.getPhotoSizes',
        NativeSyncApiOhos.pigeonChannelCodec,
      );
      messenger.setMockDecodedMessageHandler(
        channel,
        (_) async => [
          {
            'phone': [1260, modified.millisecondsSinceEpoch ~/ 1000, 1000],
          },
        ],
      );
      addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
      await (ctx.db.update(ctx.db.localAssetEntity)..where((a) => a.id.equals('phone'))).write(
        const LocalAssetEntityCompanion(playbackStyle: Value(AssetPlaybackStyle.livePhoto)),
      );
      await ctx.db
          .into(ctx.db.remoteExifEntity)
          .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(1000)));
      await store.upsert(StoreKey.externalPhotoTimelineMatch, true);
      await store.upsert(StoreKey.externalPhotoMatchSize, true);
      final assets = await timeline(photos: true);
      expect(assets.single, isA<LocalAsset>());
      expect(assets.single.remoteId, isNull);
      expect((await candidates()).map((asset) => asset.id), contains('phone'));
    });

    test(
      'photo switch combines display and suppresses upload without changing files or marking a verified backup',
      () async {
        expect(await timeline(photos: false), hasLength(2));
        expect(await candidates(), hasLength(1));
        await store.upsert(StoreKey.externalPhotoTimelineMatch, true);

        final assets = await timeline(photos: true);
        expect(assets, hasLength(1));
        expect(assets.single, isA<RemoteAsset>());
        expect((assets.single as RemoteAsset).isWeaklyMatched, isTrue);
        expect(assets.single.localId, isNull);
        expect(await candidates(), isEmpty);
        expect(await ctx.db.backupRepository.getWeakMatchedCounts(user), (matched: 1, processing: 0));
        expect((await ctx.db.backupRepository.getAllCounts(user)).remainder, 1);
        expect((await ctx.db.localAssetRepository.get('phone'))?.checksum, 'local');
        expect((await ctx.db.localAssetRepository.getRemovalCandidates(user, DateTime(2100))).assets, isEmpty);

        await store.upsert(StoreKey.externalPhotoTimelineMatch, false);
        expect(await timeline(photos: false), hasLength(2));
        expect(await candidates(), hasLength(1));
      },
    );

    test('photo matching defers photos during incomplete sync without deferring videos', () async {
      await ctx.newLocalAsset(id: 'video', name: 'VID_20261001_120000.mp4', type: .video);
      await ctx.newLocalAlbumAsset(albumId: 'selected', assetId: 'video');
      await store.upsert(StoreKey.externalPhotoTimelineMatch, true);
      expect((await candidates(synced: false)).map((a) => a.id), ['video']);
    });

    test('photo and video timeline switches operate independently', () async {
      const videoName = 'VID_20261001_120000.mp4';
      await ctx.newLocalAsset(id: 'video', name: videoName, type: .video, durationMs: 12000);
      await ctx.newLocalAlbumAsset(albumId: 'selected', assetId: 'video');
      await ctx.newRemoteAsset(id: 'remote-video', ownerId: user, type: .video, durationMs: 12000);
      await (ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('remote-video'))).write(
        const RemoteAssetEntityCompanion(name: Value(videoName), libraryId: Value('library')),
      );

      Future<int> count(bool photos, bool videos) async {
        final query = TimelineRepository(
          ctx.db,
        ).main([user], .day, weakPairOwnerId: user, matchPhotos: photos, matchVideos: videos);
        return (await query.assetSource(0, 100)).length;
      }

      expect(await count(false, false), 4);
      expect(await count(true, false), 3);
      expect(await count(false, true), 3);
      expect(await count(true, true), 2);
    });
  });
}
