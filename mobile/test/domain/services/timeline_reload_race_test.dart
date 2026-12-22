import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/timeline.model.dart';
import 'package:immich_mobile/domain/services/timeline.service.dart';

import '../../fixtures/asset.stub.dart';

void main() {
  test('loads available assets while the bucket count is still catching up', () async {
    final buckets = StreamController<List<Bucket>>.broadcast();
    final assets = List<BaseAsset>.generate(3, (index) => LocalAssetStub.image1.copyWith(id: '$index'));
    final service = TimelineService((
      assetSource: (offset, count) async => assets.skip(offset).take(count).toList(),
      bucketSource: () => buckets.stream,
      origin: TimelineOrigin.main,
    ));
    addTearDown(() async {
      await service.dispose();
      await buckets.close();
    });

    expect(service.totalAssets, 0);
    expect(await service.loadAssets(0, 3), assets);
    buckets.add([const Bucket(assetCount: 3)]);
    await Future<void>.delayed(Duration.zero);
    expect(service.totalAssets, 3);
    expect(await service.loadAssets(0, 3), assets);
  });

  test('returns the available rows while a stale bucket count is being refreshed', () async {
    final buckets = StreamController<List<Bucket>>.broadcast();
    final assets = List<BaseAsset>.generate(2, (index) => LocalAssetStub.image1.copyWith(id: '$index'));
    final service = TimelineService((
      assetSource: (offset, count) async => assets.skip(offset).take(count).toList(),
      bucketSource: () => buckets.stream,
      origin: TimelineOrigin.main,
    ));
    addTearDown(() async {
      await service.dispose();
      await buckets.close();
    });

    buckets.add([const Bucket(assetCount: 3)]);
    await Future<void>.delayed(Duration.zero);
    expect(service.totalAssets, 3);
    expect(await service.loadAssets(0, 3), assets);
    buckets.add([const Bucket(assetCount: 2)]);
    await Future<void>.delayed(Duration.zero);
    expect(service.totalAssets, 2);
    expect(await service.loadAssets(0, 2), assets);
  });

  test('ignores a preload index that is no longer in the timeline', () async {
    final buckets = StreamController<List<Bucket>>.broadcast();
    final assets = List<BaseAsset>.generate(2, (index) => LocalAssetStub.image1.copyWith(id: '$index'));
    final service = TimelineService((
      assetSource: (offset, count) async => assets.skip(offset).take(count).toList(),
      bucketSource: () => buckets.stream,
      origin: TimelineOrigin.main,
    ));
    addTearDown(() async {
      await service.dispose();
      await buckets.close();
    });

    buckets.add([const Bucket(assetCount: 2)]);
    await Future<void>.delayed(Duration.zero);
    await service.preloadAssets(-1);
    await service.preloadAssets(3);
    expect(await service.loadAssets(0, 2), assets);
  });
}
