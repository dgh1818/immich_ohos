import 'package:drift/drift.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/data/db/main/table/remote/asset.drift.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:openapi/api.dart' as api;
import 'package:path/path.dart' as p;

final _movingPhotoName = RegExp(r'^(IMG_\d{8}_\d{6}(?:_\d+)?)\.[^.]+$');

String _directory(String path) => path.startsWith('/') ? p.posix.dirname(path) : p.windows.dirname(path);

class OhosLivePhotoPair {
  const OhosLivePhotoPair(this.photo, this.video, {this.directory, this.ambiguous = false});

  final RemoteAssetEntityData photo;
  final RemoteAssetEntityData video;
  final String? directory;
  final bool ambiguous;
}

class OhosLivePhotoScan {
  const OhosLivePhotoScan(this.pairs, this.unknownDuration, this.missingPaths);

  final List<OhosLivePhotoPair> pairs;
  final int unknownDuration;
  final int missingPaths;
}

class OhosLivePhotoPairingService {
  const OhosLivePhotoPairingService(this.db, this.apiService, this.userId);

  final Drift db;
  final ApiService apiService;
  final String userId;

  Future<OhosLivePhotoScan> scan({Future<void> Function(int done, int total)? onPaths}) async {
    final query = db.select(db.remoteAssetEntity)
      ..where(
        (asset) =>
            asset.ownerId.equals(userId) &
            asset.deletedAt.isNull() &
            asset.name.like('IMG_%') &
            (asset.visibility.equalsValue(AssetVisibility.timeline) |
                asset.visibility.equalsValue(AssetVisibility.archive)) &
            (asset.type.equalsValue(AssetType.image) | asset.type.equalsValue(AssetType.video)),
      );
    final assets = await query.get();
    final photos = <(String?, String), List<RemoteAssetEntityData>>{};
    final videos = <RemoteAssetEntityData>[];
    var unknownDuration = 0;
    for (final asset in assets) {
      final stem = _movingPhotoName.firstMatch(asset.name)?.group(1);
      if (stem == null) {
        continue;
      }
      if (asset.type == AssetType.image && asset.livePhotoVideoId == null) {
        (photos[(asset.libraryId, stem)] ??= []).add(asset);
      } else if (asset.type == AssetType.video) {
        if (asset.durationMs == null || asset.durationMs! <= 0) {
          unknownDuration++;
        } else if (asset.durationMs! <= 10000) {
          videos.add(asset);
        }
      }
    }
    videos.sort((a, b) {
      final name = a.name.compareTo(b.name);
      return name == 0 ? a.id.compareTo(b.id) : name;
    });
    for (final group in photos.values) {
      group.sort((a, b) => a.id.compareTo(b.id));
    }

    final externalIds = <String>{};
    for (final video in videos.where((v) => v.libraryId != null)) {
      final group = photos[(video.libraryId, _movingPhotoName.firstMatch(video.name)!.group(1)!)];
      if (group != null) {
        externalIds.add(video.id);
        externalIds.addAll(group.map((photo) => photo.id));
      }
    }
    final paths = <String, String>{};
    final ids = externalIds.toList();
    for (var offset = 0; offset < ids.length; offset += 100) {
      final batch = ids.skip(offset).take(100).toList();
      final response = await apiService.searchApi.searchAssets(
        api.MetadataSearchDto(
          albumIds: const api.Optional.absent(),
          personIds: const api.Optional.absent(),
          tagIds: const api.Optional.absent(),
          size: api.Optional.present(batch.length),
          withStacked: const api.Optional.present(true),
          filter: api.Optional.present(
            api.SearchFilter(
              or: api.Optional.present(
                batch
                    .map(
                      (id) =>
                          api.SearchFilterBranch(id: api.Optional.present(api.IdFilter(eq: api.Optional.present(id)))),
                    )
                    .toList(),
              ),
            ),
          ),
        ),
      );
      if (response == null) {
        throw StateError('Unable to retrieve candidate paths');
      }
      for (final item in response.assets.items) {
        if (item.ownerId == userId) {
          paths[item.id] = item.originalPath;
        }
      }
      await onPaths?.call(offset + batch.length, ids.length);
    }

    final pairs = <OhosLivePhotoPair>[];
    final used = <String>{};
    var missingPaths = 0;
    for (final video in videos) {
      final stem = _movingPhotoName.firstMatch(video.name)!.group(1)!;
      var group = (photos[(video.libraryId, stem)] ?? []).where((photo) => !used.contains(photo.id)).toList();
      if (group.isEmpty) {
        continue;
      }
      String? directory;
      if (video.libraryId != null) {
        final path = paths[video.id];
        if (path == null) {
          missingPaths++;
          continue;
        }
        directory = _directory(path);
        final available = group.where((photo) => paths.containsKey(photo.id)).toList();
        missingPaths += group.length - available.length;
        group = available.where((photo) => _directory(paths[photo.id]!) == directory).toList();
      }
      if (group.isEmpty) {
        continue;
      }
      final photo = group.first;
      used.add(photo.id);
      pairs.add(OhosLivePhotoPair(photo, video, directory: directory, ambiguous: group.length > 1));
    }
    return OhosLivePhotoScan(pairs, unknownDuration, missingPaths);
  }

  Future<void> link(OhosLivePhotoPair pair) async {
    final photo = await apiService.assetsApi.getAssetInfo(pair.photo.id);
    final video = await apiService.assetsApi.getAssetInfo(pair.video.id);
    if (photo == null || video == null) {
      throw StateError('Asset not found');
    }
    final photoStem = _movingPhotoName.firstMatch(photo.originalFileName)?.group(1);
    final videoStem = _movingPhotoName.firstMatch(video.originalFileName)?.group(1);
    final library = photo.libraryId.orElse(null);
    if (photo.ownerId != userId ||
        video.ownerId != userId ||
        photo.type != api.AssetTypeEnum.IMAGE ||
        video.type != api.AssetTypeEnum.VIDEO ||
        photo.isTrashed ||
        video.isTrashed ||
        photo.livePhotoVideoId.orElse(null) != null ||
        library != video.libraryId.orElse(null) ||
        photoStem == null ||
        photoStem != videoStem ||
        video.duration == null ||
        video.duration! <= 0 ||
        video.duration! > 10000 ||
        ![api.AssetVisibility.timeline, api.AssetVisibility.archive].contains(photo.visibility) ||
        ![api.AssetVisibility.timeline, api.AssetVisibility.archive].contains(video.visibility) ||
        (library != null && _directory(photo.originalPath) != _directory(video.originalPath))) {
      throw StateError('Asset changed since the scan');
    }
    final result = await apiService.assetsApi.updateAsset(
      photo.id,
      api.UpdateAssetDto(livePhotoVideoId: api.Optional.present(video.id)),
    );
    if (result == null || result.livePhotoVideoId.orElse(null) != video.id) {
      throw StateError('Server did not confirm the pairing');
    }
  }
}
