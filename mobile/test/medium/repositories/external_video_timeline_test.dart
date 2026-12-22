import 'dart:async';

import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/table/remote/asset.drift.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/timeline.model.dart';
import 'package:immich_mobile/infrastructure/repositories/timeline.repository.dart';
import 'package:intl/date_symbol_data_local.dart';

import '../repository_context.dart';

void main() {
  late MediumRepositoryContext ctx;
  late TimelineRepository timeline;
  late String userId;

  setUpAll(() async => initializeDateFormatting());
  setUp(() async {
    ctx = MediumRepositoryContext();
    timeline = TimelineRepository(ctx.db);
    userId = (await ctx.newUser()).id;
    await ctx.newAuthUser(id: userId);
    await ctx.newLocalAlbum(id: 'selected', backupSelection: .selected);
  });
  tearDown(() async => ctx.dispose());

  Future<void> local(String id, String name, {int duration = 10500, AssetType type = .video, String? checksum}) async {
    await ctx.newLocalAsset(id: id, name: name, type: type, durationMs: duration, checksum: checksum ?? 'local-$id');
    await ctx.newLocalAlbumAsset(albumId: 'selected', assetId: id);
  }

  Future<void> remote(
    String id,
    String name, {
    int duration = 10500,
    AssetType type = .video,
    String? owner,
    String? checksum,
    String? library = 'library',
    AssetVisibility visibility = .timeline,
  }) async {
    await ctx.newRemoteAsset(
      id: id,
      ownerId: owner ?? userId,
      type: type,
      durationMs: duration,
      checksum: checksum ?? 'remote-$id',
      visibility: visibility,
    );
    await (ctx.db.update(ctx.db.remoteAssetEntity)..where((asset) => asset.id.equals(id))).write(
      RemoteAssetEntityCompanion(name: Value(name), libraryId: Value(library)),
    );
  }

  Future<List<BaseAsset>> items({bool enabled = true, List<String>? users}) async {
    final query = timeline.main(users ?? [userId], .day, weakPairOwnerId: enabled ? userId : null);
    return query.assetSource(0, 100);
  }

  test('display match never supplies localId, changes checksum, or marks the file safe to clean', () async {
    const name = 'DJI_20250924214750_0017_D_A01.MP4';
    await local('phone', name);
    await remote('server', name, duration: 11500);
    expect(await items(enabled: false), hasLength(2));

    final assets = await items();
    expect(assets, hasLength(1));
    expect(assets.single, isA<RemoteAsset>());
    expect(assets.single.remoteId, 'server');
    expect(assets.single.localId, isNull);
    expect(assets.single.isRemoteOnly, isTrue);
    expect((assets.single as RemoteAsset).isWeaklyMatched, isTrue);
    expect((assets.single as RemoteAsset).copyWith().isWeaklyMatched, isTrue);
    expect((await ctx.db.localAssetRepository.get('phone'))?.checksum, 'local-phone');
    final cleanup = await ctx.db.localAssetRepository.getRemovalCandidates(userId, DateTime(2100));
    expect(cleanup.assets, isEmpty);
  });

  test('asset pages are matched even before anyone subscribes to the bucket stream', () async {
    const name = 'DJI_20250924214750_0017_D_A01.MP4';
    await local('phone', name);
    await remote('server', name);
    final query = timeline.main([userId], .day, weakPairOwnerId: userId);
    final assets = await query.assetSource(0, 10);
    expect(assets, hasLength(1));
    expect(assets.single.remoteId, 'server');
    expect(assets.single.localId, isNull);
    expect((assets.single as RemoteAsset).isWeaklyMatched, isTrue);
    await remote('duplicate', name);
    expect(await query.assetSource(0, 10), hasLength(3));
  });

  test('does not pair when the filename and duration yield multiple local or remote candidates', () async {
    const name = 'VID_20250926_210044_long.mp4';
    await local('phone-a', name);
    await local('phone-b', name);
    await remote('server-a', name);
    expect(await items(), hasLength(3));

    await (ctx.db.delete(ctx.db.localAssetEntity)..where((asset) => asset.id.equals('phone-b'))).go();
    await remote('server-b', name, visibility: .archive);
    // Even an archived second path makes the association ambiguous.
    expect(await items(), hasLength(2));
    await (ctx.db.delete(ctx.db.remoteAssetEntity)..where((asset) => asset.id.equals('server-b'))).go();
    expect(await items(), hasLength(1));
  });

  test('requires full long filename, video type, positive matching duration and an owned external library', () async {
    final partner = (await ctx.newUser()).id;
    await local('short', 'shortname.mp4');
    await remote('short-r', 'shortname.mp4');
    await local('different-case', 'DJI_20250924214750_0017_D_A01.MP4');
    await remote('different-case-r', 'dji_20250924214750_0017_D_A01.MP4');
    await local('duration', 'DJI_20250924214750_0018_D_A01.MP4');
    await remote('duration-r', 'DJI_20250924214750_0018_D_A01.MP4', duration: 11501);
    await local('zero', 'DJI_20250924214750_0019_D_A01.MP4', duration: 0);
    await remote('zero-r', 'DJI_20250924214750_0019_D_A01.MP4', duration: 0);
    await local('image', 'IMG_20250924214750_0020_D_A01.MP4', type: .image);
    await remote('image-r', 'IMG_20250924214750_0020_D_A01.MP4');
    await local('uploaded', 'VID_20250924214750_0021_D_A01.MP4');
    await remote('uploaded-r', 'VID_20250924214750_0021_D_A01.MP4', library: null);
    await local('partner', 'VID_20250924214750_0022_D_A01.MP4');
    await remote('partner-r', 'VID_20250924214750_0022_D_A01.MP4', owner: partner);
    expect(await items(users: [userId, partner]), hasLength(14));
  });

  test('does not hide a local file when the candidate server item is not visible', () async {
    const name = 'SVID_20250924214750_0023_D_A01.MP4';
    await local('phone', name);
    await remote('server', name, visibility: .archive);
    final assets = await items();
    expect(assets, hasLength(1));
    expect(assets.single.localId, 'phone');
  });

  test('accepts 16-character stems, including dots, and rejects shorter stems', () async {
    await local('long', 'A.12345678901234.mp4');
    await remote('long-r', 'A.12345678901234.mp4');
    await local('short', 'A.1234567890123.mp4');
    await remote('short-r', 'A.1234567890123.mp4');
    final assets = await items();
    expect(assets, hasLength(3));
    expect(assets.whereType<LocalAsset>().single.id, 'short');
  });

  test('a verified checksum link takes precedence over an unrelated filename match', () async {
    const name = 'DJI_20250924214750_0024_D_A01.MP4';
    await local('actual', 'renamed-local-file.mp4', checksum: 'matching-content');
    await local('coincidence', name);
    await remote('server', name, checksum: 'matching-content');

    final assets = await items();
    expect(assets, hasLength(2));
    final server = assets.whereType<RemoteAsset>().single;
    expect(server.localId, 'actual');
    expect(assets.whereType<LocalAsset>().single.id, 'coincidence');
  });

  test('re-evaluates ambiguity as remote assets arrive and leave', () async {
    const name = 'DJI_20250924214750_0025_D_A01.MP4';
    await local('phone', name);
    await remote('server-a', name);
    final query = timeline.main([userId], .day, weakPairOwnerId: userId);
    final controller = StreamController<List<Bucket>>.broadcast();
    final subscription = query.bucketSource().listen(controller.add, onError: controller.addError);
    addTearDown(() async {
      await subscription.cancel();
      await controller.close();
    });
    final stream = controller.stream;
    int count(List<Bucket> buckets) => buckets.fold(0, (int sum, bucket) => sum + bucket.assetCount);
    expect(count(await stream.firstWhere((buckets) => count(buckets) == 1)), 1);

    final duplicate = stream.firstWhere((buckets) => count(buckets) == 3).timeout(const Duration(seconds: 5));
    await remote('server-b', name);
    await duplicate;
    expect(await query.assetSource(0, 100), hasLength(3));

    final unique = stream.firstWhere((buckets) => count(buckets) == 1).timeout(const Duration(seconds: 5));
    await (ctx.db.delete(ctx.db.remoteAssetEntity)..where((asset) => asset.id.equals('server-b'))).go();
    await unique;
    expect(await query.assetSource(0, 100), hasLength(1));
  });
}
