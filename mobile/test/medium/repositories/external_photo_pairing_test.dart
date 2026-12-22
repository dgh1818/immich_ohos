import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' hide isNull;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/table/local/asset.drift.dart';
import 'package:immich_mobile/data/db/main/table/remote/asset.drift.dart';
import 'package:immich_mobile/data/db/main/table/remote/exif.drift.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/infrastructure/repositories/external_photo_pairing.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/platform/native_sync_api_ohos.g.dart';

import '../repository_context.dart';

void main() {
  late MediumRepositoryContext ctx;
  late ExternalPhotoPairingRepository pairing;
  late String user;
  final modified = DateTime.utc(2026, 10, 1, 12);
  const name = 'IMG_20261001_120000.jpg';

  setUp(() async {
    ctx = MediumRepositoryContext();
    pairing = ExternalPhotoPairingRepository(ctx.db);
    user = (await ctx.newUser()).id;
  });
  tearDown(() async => ctx.dispose());

  Future<void> local(String id, {String filename = name, bool live = false}) async {
    await ctx.newLocalAsset(
      id: id,
      name: filename,
      type: .image,
      checksum: 'local-$id',
      width: 4000,
      height: 3000,
      createdAt: modified,
      updatedAt: modified,
    );
    if (live) {
      await (ctx.db.update(ctx.db.localAssetEntity)..where((a) => a.id.equals(id))).write(
        const LocalAssetEntityCompanion(playbackStyle: Value(AssetPlaybackStyle.livePhoto)),
      );
    }
  }

  Future<void> remote(String id, {String filename = name, String? videoId}) async {
    await ctx.newRemoteAsset(
      id: id,
      ownerId: user,
      type: .image,
      checksum: 'remote-$id',
      width: 4000,
      height: 3000,
      createdAt: modified,
      updatedAt: modified,
      livePhotoVideoId: videoId,
    );
    await (ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals(id))).write(
      RemoteAssetEntityCompanion(name: Value(filename), libraryId: const Value('library')),
    );
  }

  Future<int> count() async => (await pairing.photoMatches(user).get()).length;

  test('requires the same name and dimensions with modification times within two seconds', () async {
    await local('phone');
    await remote('server');
    final row = ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server'));

    await row.write(RemoteAssetEntityCompanion(updatedAt: Value(modified.add(const Duration(seconds: 2)))));
    expect(await count(), 1);
    await row.write(RemoteAssetEntityCompanion(updatedAt: Value(modified.add(const Duration(milliseconds: 2001)))));
    expect(await count(), 0);
    await row.write(RemoteAssetEntityCompanion(updatedAt: Value(modified), width: const Value(3999)));
    expect(await count(), 0);
    await row.write(
      RemoteAssetEntityCompanion(updatedAt: Value(modified), width: const Value(4000), name: const Value('other.jpg')),
    );
    expect(await count(), 0);
  });

  test('requires unique names and a remote motion asset for a live photo', () async {
    await local('phone', live: true);
    await remote('server');
    expect(await count(), 0);
    final row = ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server'));
    await row.write(const RemoteAssetEntityCompanion(livePhotoVideoId: Value('motion')));
    expect(await count(), 1);
    await remote('second-server', videoId: 'motion-2');
    expect(await count(), 0);
    await (ctx.db.delete(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('second-server'))).go();
    await local('second-phone', live: true);
    expect(await count(), 0);
  });

  test('short photo names can match but still require the same file size', () async {
    const filename = 'P1040949.JPG';
    await local('phone', filename: filename);
    await remote('server', filename: filename);
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(1000)));
    var bytes = 1000;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      forceSize: true,
      getLocalPhotoSizes: (_) async => {
        'phone': [bytes, modified.millisecondsSinceEpoch ~/ 1000],
      },
    );
    expect((await pairing.getPhotoMatchesWithPending(user, refreshLocal: true)).matches, hasLength(1));
    bytes = 1001;
    expect((await pairing.getPhotoMatchesWithPending(user, refreshLocal: true)).matches, isEmpty);
  });

  test('an empty filename cannot match', () async {
    await local('phone', filename: '');
    await remote('server', filename: '');
    expect(await count(), 0);
  });

  test('same-name cloud photos can match only when their sizes and the phone size agree', () async {
    await local('phone');
    await remote('server-a');
    await remote('server-b');
    for (final id in ['server-a', 'server-b']) {
      await ctx.db
          .into(ctx.db.remoteExifEntity)
          .insert(RemoteExifEntityCompanion.insert(assetId: id, fileSize: const Value(1000)));
    }
    var bytes = 1000;
    int? detailSize;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      forceSize: true,
      sizeRetryDelay: Duration.zero,
      getRemotePhotoSize: (_) async => detailSize,
      getLocalPhotoSizes: (_) async => {
        'phone': [bytes, modified.millisecondsSinceEpoch ~/ 1000],
      },
    );
    expect((await pairing.getPhotoMatchesWithPending(user, refreshLocal: true)).matches, hasLength(2));
    bytes = 1001;
    expect((await pairing.getPhotoMatchesWithPending(user, refreshLocal: true)).matches, isEmpty);
    bytes = 1000;
    await (ctx.db.update(
      ctx.db.remoteExifEntity,
    )..where((e) => e.assetId.equals('server-b'))).write(const RemoteExifEntityCompanion(fileSize: Value(1001)));
    expect(await pairing.getPhotoMatches(user), isEmpty);
    await (ctx.db.update(
      ctx.db.remoteExifEntity,
    )..where((e) => e.assetId.equals('server-b'))).write(const RemoteExifEntityCompanion(fileSize: Value(null)));
    final unknown = await pairing.getPhotoMatchesWithPending(user, refreshLocal: true);
    expect(unknown.matches, isEmpty);
    expect(unknown.pending, hasLength(2));
    detailSize = 1000;
    expect(await pairing.getPhotoMatches(user), hasLength(2));
    await (ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server-b'))).write(
      RemoteAssetEntityCompanion(updatedAt: Value(modified.add(const Duration(seconds: 1)))),
    );
    detailSize = 999;
    expect(await pairing.getPhotoMatches(user), isEmpty);
  });

  test('an archived or date-filtered duplicate cannot leave a partial match', () async {
    await local('phone');
    await remote('a');
    await remote('b');
    final second = ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('b'));
    await second.write(const RemoteAssetEntityCompanion(visibility: Value(.archive)));
    var reads = 0;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      forceSize: true,
      getRemotePhotoSize: (_) async {
        reads++;
        return 1000;
      },
      getLocalPhotoSizes: (_) async => {
        'phone': [1000, modified.millisecondsSinceEpoch ~/ 1000],
      },
    );
    expect(await pairing.getPhotoMatches(user, timelineUsers: [user]), isEmpty);
    expect(reads, 0);
    await second.write(RemoteAssetEntityCompanion(updatedAt: Value(modified.add(const Duration(days: 1)))));
    expect(await pairing.getPhotoMatches(user), isEmpty);
    expect(reads, 0);
    for (final id in ['a', 'b']) {
      await ctx.db
          .into(ctx.db.remoteExifEntity)
          .insert(RemoteExifEntityCompanion.insert(assetId: id, fileSize: const Value(1000)));
    }
    expect(await pairing.getPhotoMatches(user, timelineUsers: [user]), hasLength(1));
    expect(reads, 0);
  });

  test('a different resolution does not block an OHOS photo with matching size', () async {
    await local('phone');
    await remote('server');
    await (ctx.db.update(
      ctx.db.remoteAssetEntity,
    )..where((a) => a.id.equals('server'))).write(const RemoteAssetEntityCompanion(width: Value(3999)));
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(1000)));
    var bytes = 1000;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      forceSize: true,
      getLocalPhotoSizes: (_) async => {
        'phone': [bytes, modified.millisecondsSinceEpoch ~/ 1000],
      },
    );
    expect((await pairing.getPhotoMatchesWithPending(user, refreshLocal: true)).matches, hasLength(1));
    bytes = 1001;
    expect((await pairing.getPhotoMatchesWithPending(user, refreshLocal: true)).matches, isEmpty);
  });

  test('same-name moving photos with different cloud video sizes remain unmatched', () async {
    await local('phone', live: true);
    await ctx.newRemoteAsset(id: 'video-a', ownerId: user, type: .video);
    await ctx.newRemoteAsset(id: 'video-b', ownerId: user, type: .video);
    await remote('server-a', videoId: 'video-a');
    await remote('server-b', videoId: 'video-b');
    for (final id in ['server-a', 'server-b']) {
      await ctx.db
          .into(ctx.db.remoteExifEntity)
          .insert(RemoteExifEntityCompanion.insert(assetId: id, fileSize: const Value(1000)));
    }
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'video-a', fileSize: const Value(200)));
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'video-b', fileSize: const Value(201)));
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      forceSize: true,
      getRemotePhotoSize: (id) async => id == 'video-b' ? 200 : null,
      getLocalPhotoSizes: (_) async => {
        'phone': [1260, modified.millisecondsSinceEpoch ~/ 1000],
      },
    );
    expect(await pairing.getPhotoMatches(user), isEmpty);
    await (ctx.db.delete(ctx.db.remoteExifEntity)..where((e) => e.assetId.equals('video-b'))).go();
    expect(await pairing.getPhotoMatches(user), hasLength(2));
    await StoreRepository(ctx.db).upsert(StoreKey.externalPhotoMatchSize, false);
    var localReads = 0;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      forceSize: true,
      getRemotePhotoSize: (id) async => id == 'video-b' ? 200 : null,
      getLocalPhotoSizes: (_) async {
        localReads++;
        return {};
      },
    );
    expect(await pairing.getPhotoMatches(user), hasLength(2));
    expect(localReads, 0);
  });

  test('selected date conditions are combined and capture time is optional', () async {
    await local('phone');
    await remote('server');
    final store = StoreRepository(ctx.db);
    final row = ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server'));

    await row.write(RemoteAssetEntityCompanion(updatedAt: Value(modified.add(const Duration(days: 1)))));
    expect(await count(), 0);
    await store.upsert(StoreKey.externalPhotoMatchModified, false);
    expect(await count(), 1);

    await store.upsert(StoreKey.externalPhotoMatchTaken, true);
    await row.write(RemoteAssetEntityCompanion(createdAt: Value(modified.add(const Duration(seconds: 2)))));
    expect(await count(), 1);
    await row.write(RemoteAssetEntityCompanion(createdAt: Value(modified.add(const Duration(milliseconds: 2001)))));
    expect(await count(), 0);
    await row.write(RemoteAssetEntityCompanion(createdAt: Value(modified)));
    await store.upsert(StoreKey.externalPhotoMatchModified, true);
    expect(await count(), 0);
  });

  test('file size uses stored photo metadata and requires an exact byte match', () async {
    await local('phone');
    await remote('server');
    await StoreRepository(ctx.db).upsert(StoreKey.externalPhotoMatchSize, true);
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(1000)));
    var remoteQueries = 0;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      getLocalPhotoSizes: (_) async => {
        'phone': [1000, modified.millisecondsSinceEpoch ~/ 1000],
      },
      getRemotePhotoSize: (_) async {
        remoteQueries++;
        return null;
      },
    );
    expect(await pairing.getPhotoMatches(user), hasLength(1));
    expect(remoteQueries, 0);

    await (ctx.db.update(
      ctx.db.remoteExifEntity,
    )..where((e) => e.assetId.equals('server'))).write(const RemoteExifEntityCompanion(fileSize: Value(940)));
    expect(await pairing.getPhotoMatches(user), isEmpty);

    await (ctx.db.update(
      ctx.db.remoteExifEntity,
    )..where((e) => e.assetId.equals('server'))).write(const RemoteExifEntityCompanion(fileSize: Value(1001)));
    expect(await pairing.getPhotoMatches(user), isEmpty);
  });

  test('ordinary photos require size even when the size option is off', () async {
    await local('phone');
    await remote('server');
    await StoreRepository(ctx.db).upsert(StoreKey.externalPhotoMatchSize, false);
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(1000)));
    var bytes = 1000;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      forceSize: true,
      getLocalPhotoSizes: (_) async => {
        'phone': [bytes, modified.millisecondsSinceEpoch ~/ 1000],
      },
    );
    expect((await pairing.getPhotoMatchesWithPending(user, refreshLocal: true)).matches, hasLength(1));
    bytes = 1001;
    expect((await pairing.getPhotoMatchesWithPending(user, refreshLocal: true)).matches, isEmpty);
  });

  test('moving photos compare total size and allow the 60-byte system difference', () async {
    await local('phone', live: true);
    await ctx.newRemoteAsset(id: 'motion', ownerId: user, type: .video);
    await remote('server', videoId: 'motion');
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(1000)));
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'motion', fileSize: const Value(200)));
    await StoreRepository(ctx.db).upsert(StoreKey.externalPhotoMatchTaken, true);
    var bytes = 1260;
    var tailQueries = 0;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      forceSize: true,
      getLocalPhotoSizes: (_) async => {
        'phone': [bytes, modified.millisecondsSinceEpoch ~/ 1000],
      },
      getRemotePhotoTail: (_, _) async {
        tailQueries++;
        return List.filled(64, 0);
      },
    );
    expect(await pairing.getPhotoMatches(user), hasLength(1));
    expect(tailQueries, 0);
    bytes = 1261;
    expect((await pairing.getPhotoMatchesWithPending(user, refreshLocal: true)).matches, isEmpty);
    expect(tailQueries, 0);
    await StoreRepository(ctx.db).upsert(StoreKey.externalPhotoMatchExcludeLivePhoto, true);
    expect(await pairing.getPhotoMatches(user), hasLength(1));
  });

  test('embedded moving photo compares the total without counting its extracted video twice', () async {
    await local('phone', live: true);
    await ctx.newRemoteAsset(id: 'motion', ownerId: user, type: .video);
    await remote('server', videoId: 'motion');
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(11068037)));
    var queries = 0;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      forceSize: true,
      getLocalPhotoSizes: (_) async => {
        'phone': [11068037, modified.millisecondsSinceEpoch ~/ 1000],
      },
      getRemotePhotoTail: (id, size) async {
        queries++;
        expect(id, 'server');
        expect(size, 11068037);
        return [...List<int>.filled(44, 0), ...ascii.encode('LIVE_8298853'.padRight(20))];
      },
    );
    expect(await pairing.getPhotoMatches(user), hasLength(1));
    expect(await pairing.getPhotoMatches(user), hasLength(1));
    expect(queries, 1);
  });

  test('an unreadable embedded-photo trailer remains unmatched', () async {
    await local('phone', live: true);
    await ctx.newRemoteAsset(id: 'motion', ownerId: user, type: .video);
    await remote('server', videoId: 'motion');
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(11068037)));
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      forceSize: true,
      getLocalPhotoSizes: (_) async => {
        'phone': [11068037, modified.millisecondsSinceEpoch ~/ 1000],
      },
      getRemotePhotoTail: (_, _) async => null,
    );
    final result = await pairing.getPhotoMatchesWithPending(user);
    expect(result.matches, isEmpty);
    expect(result.pending, hasLength(1));
  });

  test('does not match a photo changed while its size was being read', () async {
    await local('phone');
    await remote('server');
    await StoreRepository(ctx.db).upsert(StoreKey.externalPhotoMatchSize, true);
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(1000)));
    final requested = Completer<void>();
    final sizes = Completer<Map<String, List<int>>>();
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      getLocalPhotoSizes: (_) {
        requested.complete();
        return sizes.future;
      },
    );
    final pending = pairing.getPhotoMatches(user);
    await requested.future;
    await (ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server'))).write(
      RemoteAssetEntityCompanion(updatedAt: Value(modified.add(const Duration(days: 1)))),
    );
    sizes.complete({
      'phone': [1000, modified.millisecondsSinceEpoch ~/ 1000],
    });
    expect(await pending, isEmpty);
  });

  test('refreshes local size before backup even when the modification time did not change', () async {
    await local('phone');
    await remote('server');
    await StoreRepository(ctx.db).upsert(StoreKey.externalPhotoMatchSize, true);
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(1000)));
    var bytes = 1000;
    var fail = false;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      getLocalPhotoSizes: (_) async {
        if (fail) {
          throw StateError('photo metadata unavailable');
        }
        return {
          'phone': [bytes, modified.millisecondsSinceEpoch ~/ 1000],
        };
      },
    );
    expect(await pairing.getPhotoMatches(user), hasLength(1));
    bytes = 1001;
    final changed = await pairing.getPhotoMatchesWithPending(user, refreshLocal: true);
    expect(changed.matches, isEmpty);
    expect(changed.pending, isEmpty);
    fail = true;
    final unavailable = await pairing.getPhotoMatchesWithPending(user, refreshLocal: true);
    expect(unavailable.matches, isEmpty);
    expect(unavailable.pending, hasLength(1));
  });

  test('retries an unavailable server size and updates the timeline without a database change', () async {
    await local('phone');
    await remote('server');
    await StoreRepository(ctx.db).upsert(StoreKey.externalPhotoMatchSize, true);
    var attempts = 0;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      sizeRetryDelay: const Duration(milliseconds: 40),
      getRemotePhotoSize: (_) async => ++attempts == 1 ? null : 1000,
      getLocalPhotoSizes: (_) async => {
        'phone': [1000, modified.millisecondsSinceEpoch ~/ 1000],
      },
    );
    final events = await pairing.watchPhotoMatches(user).take(2).toList().timeout(const Duration(seconds: 3));
    expect(events.first, isEmpty);
    expect(events.last, hasLength(1));
    expect(attempts, 2);
  });

  test('continues with unattempted server sizes after the time budget is exhausted', () async {
    await StoreRepository(ctx.db).upsert(StoreKey.externalPhotoMatchSize, true);
    for (var i = 0; i < 6; i++) {
      final filename = 'IMG_20261001_12000$i.jpg';
      await local('phone-$i', filename: filename);
      await remote('server-$i', filename: filename);
    }
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      sizeBatchBudget: const Duration(milliseconds: 5),
      getRemotePhotoSize: (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 15));
        return 1000;
      },
      getLocalPhotoSizes: (ids) async => {
        for (final id in ids) id: [1000, modified.millisecondsSinceEpoch ~/ 1000],
      },
    );
    final events = await pairing.watchPhotoMatches(user).take(2).toList().timeout(const Duration(seconds: 3));
    expect(events.first, hasLength(4));
    expect(events.last, hasLength(6));
  });

  test('reads local sizes in bounded batches while the timeline watches matches', () async {
    for (var i = 0; i < 130; i++) {
      final filename = 'IMG_20261001_${i.toString().padLeft(6, '0')}.jpg';
      await local('phone-$i', filename: filename);
      await remote('server-$i', filename: filename);
      await ctx.db
          .into(ctx.db.remoteExifEntity)
          .insert(RemoteExifEntityCompanion.insert(assetId: 'server-$i', fileSize: const Value(1000)));
    }
    final batchSizes = <int>[];
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      forceSize: true,
      getLocalPhotoSizes: (ids) async {
        batchSizes.add(ids.length);
        return {
          for (final id in ids) id: [1000, modified.millisecondsSinceEpoch ~/ 1000],
        };
      },
    );
    final events = await pairing.watchPhotoMatches(user).take(2).toList().timeout(const Duration(seconds: 5));
    expect(batchSizes, [128, 2]);
    expect(events.map((event) => event.length), [128, 130]);
  });

  test('reads the still size only when the server has no motion video', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await local('phone', live: true);
    await ctx.newRemoteAsset(id: 'motion', ownerId: user, type: .video);
    await remote('server', videoId: 'motion');
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(800)));
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'motion', fileSize: const Value(200)));
    final requests = <List<String>>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.immich_mobile.NativeSyncApiOhos.getPhotoSizes',
      NativeSyncApiOhos.pigeonChannelCodec,
    );
    messenger.setMockDecodedMessageHandler(channel, (message) async {
      final args = message! as List<Object?>;
      final stillIds = (args[1]! as List<Object?>).cast<String>();
      requests.add(stillIds);
      return [
        <String, Object?>{
          'phone': <Object?>[1000, modified.millisecondsSinceEpoch ~/ 1000, stillIds.isEmpty ? -1 : 800],
        },
      ];
    });
    addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));
    pairing = ExternalPhotoPairingRepository(ctx.db, forceSize: true);
    expect(await pairing.getPhotoMatches(user), hasLength(1));
    await (ctx.db.update(
      ctx.db.remoteAssetEntity,
    )..where((a) => a.id.equals('server'))).write(const RemoteAssetEntityCompanion(livePhotoVideoId: Value(null)));
    final matches = await pairing.watchPhotoMatches(user, includeLocalMotionWithoutRemoteVideo: true).first;
    expect(matches, hasLength(1));
    expect(requests, [
      <String>[],
      <String>['phone'],
    ]);
  });

  test('invalidates a server size cached before the remote asset changed', () async {
    await local('phone');
    await remote('server');
    await StoreRepository(ctx.db).upsert(StoreKey.externalPhotoMatchSize, true);
    var bytes = 1000;
    var calls = 0;
    pairing = ExternalPhotoPairingRepository(
      ctx.db,
      getRemotePhotoSize: (_) async {
        calls++;
        return bytes;
      },
      getLocalPhotoSizes: (_) async => {
        'phone': [1000, modified.millisecondsSinceEpoch ~/ 1000],
      },
    );
    expect(await pairing.getPhotoMatches(user), hasLength(1));
    bytes = 1001;
    await (ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server'))).write(
      const RemoteAssetEntityCompanion(checksum: Value('changed-checksum')),
    );
    expect(await pairing.getPhotoMatches(user), isEmpty);
    expect(calls, 2);
  });
}
