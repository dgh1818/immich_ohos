import 'dart:io';

import 'package:drift/drift.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/infrastructure/repositories/external_media_size_matcher.dart';

/// Metadata-only candidates, never evidence that two files have the same bytes.
class ExternalPhotoPairingRepository {
  ExternalPhotoPairingRepository(
    this.db, {
    Future<Map<String, List<int>>> Function(List<String> ids)? getLocalPhotoSizes,
    Future<int?> Function(String id)? getRemotePhotoSize,
    Future<List<int>?> Function(String id, int size)? getRemotePhotoTail,
    Duration sizeRetryDelay = const Duration(minutes: 1),
    Duration sizeBatchBudget = const Duration(seconds: 15),
    bool? forceSize,
  }) : _forceSize = forceSize ?? Platform.operatingSystem == 'ohos',
       _sizes = ExternalMediaSizeMatcher(
         getLocalSizes: getLocalPhotoSizes,
         getRemoteSize: getRemotePhotoSize,
         getRemoteTail: getRemotePhotoTail,
         retryDelay: sizeRetryDelay,
         batchBudget: sizeBatchBudget,
       );

  final Drift db;
  final bool _forceSize;
  final ExternalMediaSizeMatcher _sizes;

  Selectable<QueryRow> photoMatches(
    String ownerId, {
    List<String>? timelineUsers,
    bool includeLocalMotionWithoutRemoteVideo = false,
  }) {
    final showLocal = includeLocalMotionWithoutRemoteVideo
        ? 'l.playback_style = 4 AND r.live_photo_video_id IS NULL'
        : '0';
    final users = timelineUsers == null ? '' : List.filled(timelineUsers.length, '?').join(', ');
    final timelineFilter = timelineUsers == null
        ? ''
        : '''
          AND r.visibility = 0 AND r.group_date IS NOT NULL
          AND (r.stack_id IS NULL OR r.id = s.primary_asset_id)
          AND NOT EXISTS (SELECT 1 FROM remote_asset_entity exact_remote
            WHERE exact_remote.checksum = l.checksum AND exact_remote.owner_id IN ($users)
              AND (exact_remote.id != r.id OR NOT ($showLocal)))
          AND (NOT ($showLocal) OR (l.group_date IS NOT NULL
            AND EXISTS (SELECT 1 FROM local_album_asset_entity laa
              JOIN local_album_entity la ON la.id = laa.album_id
              WHERE laa.asset_id = l.id AND la.backup_selection = 0)
            AND NOT EXISTS (SELECT 1 FROM local_album_asset_entity laa
              JOIN local_album_entity la ON la.id = laa.album_id
              WHERE laa.asset_id = l.id AND la.backup_selection = 2)))
        ''';
    return db.customSelect(
      '''
      WITH local_names AS MATERIALIZED (
        SELECT name, min(id) id FROM local_asset_entity
        WHERE type = 1 AND name != '' AND instr(name, '/') = 0 AND instr(name, char(92)) = 0
        GROUP BY name HAVING count(*) = 1
      ), remote_files AS MATERIALIZED (
        SELECT r.id, r.name, r.live_photo_video_id, e.file_size, ve.file_size AS video_size
        FROM remote_asset_entity r
        LEFT JOIN remote_exif_entity e ON e.asset_id = r.id
        LEFT JOIN remote_exif_entity ve ON ve.asset_id = r.live_photo_video_id
        WHERE r.type = 1 AND r.owner_id = ? AND r.library_id IS NOT NULL AND r.deleted_at IS NULL
          AND r.name IN (SELECT name FROM local_names)
      ), remote_names AS (
        SELECT name, CASE WHEN count(CASE WHEN coalesce(file_size, 0) <= 0 OR (
          live_photo_video_id IS NOT NULL AND coalesce(video_size, 0) <= 0) THEN 1 END) > 0
          THEN count(*) ELSE 1 END AS detail_group_size
        FROM remote_files GROUP BY name HAVING count(*) = 1 OR (
          count(DISTINCT CASE WHEN file_size > 0 THEN file_size END) <= 1
          AND count(DISTINCT CASE WHEN video_size > 0 THEN video_size END) <= 1
          AND count(live_photo_video_id) IN (0, count(*))
          AND (${_forceSize ? 1 : 0} = 1 OR (min(file_size) > 0 AND count(file_size) = count(*)
            AND count(CASE WHEN live_photo_video_id IS NOT NULL AND coalesce(video_size, 0) <= 0 THEN 1 END) = 0))
        )
      )
      SELECT l.id AS local_id, r.id AS remote_id, rn.detail_group_size,
        CAST(strftime('%s', l.updated_at) AS INTEGER) AS local_modified,
        r.updated_at AS remote_modified, r.checksum AS remote_checksum,
        l.playback_style = 4 AS local_live, r.live_photo_video_id AS video_id,
        rf.file_size AS remote_size, rf.video_size AS video_size,
        v.updated_at AS video_modified, v.checksum AS video_checksum,
        COALESCE((SELECT int_value FROM store_entity WHERE id = ${StoreKey.externalPhotoMatchModified.id}), 1) AS match_modified,
        COALESCE((SELECT int_value FROM store_entity WHERE id = ${StoreKey.externalPhotoMatchTaken.id}), 0) AS match_taken,
        CASE WHEN ${_forceSize ? 1 : 0} = 1 AND l.playback_style != 4 THEN 1
          WHEN ${_forceSize ? 1 : 0} = 1 AND COALESCE((SELECT int_value FROM store_entity WHERE id = ${StoreKey.externalPhotoMatchExcludeLivePhoto.id}), 0) = 1 THEN 0
          ELSE COALESCE((SELECT int_value FROM store_entity WHERE id = ${StoreKey.externalPhotoMatchSize.id}), ${_forceSize ? 1 : 0}) END AS compare_size
      FROM local_names ln JOIN remote_names rn ON rn.name = ln.name
      JOIN local_asset_entity l ON l.id = ln.id
      JOIN remote_files rf ON rf.name = rn.name
      JOIN remote_asset_entity r ON r.id = rf.id
      LEFT JOIN stack_entity s ON s.id = r.stack_id
      LEFT JOIN remote_asset_entity v ON v.id = r.live_photo_video_id
      WHERE ((l.width > 0 AND l.height > 0 AND r.width = l.width AND r.height = l.height)
        OR (${_forceSize ? 1 : 0} = 1 AND (l.playback_style != 4 OR (
          COALESCE((SELECT int_value FROM store_entity WHERE id = ${StoreKey.externalPhotoMatchSize.id}), 1) = 1
          AND COALESCE((SELECT int_value FROM store_entity WHERE id = ${StoreKey.externalPhotoMatchExcludeLivePhoto.id}), 0) = 0))))
        AND (COALESCE((SELECT int_value FROM store_entity WHERE id = ${StoreKey.externalPhotoMatchModified.id}), 1) = 0 OR (
          julianday(l.updated_at) > julianday('1970-01-02') AND julianday(r.updated_at) > julianday('1970-01-02')
          AND round(abs(julianday(l.updated_at) - julianday(r.updated_at)) * 86400000) <= 2000))
        AND (COALESCE((SELECT int_value FROM store_entity WHERE id = ${StoreKey.externalPhotoMatchTaken.id}), 0) = 0 OR (
          julianday(l.created_at) > julianday('1970-01-02') AND julianday(r.created_at) > julianday('1970-01-02')
          AND round(abs(julianday(l.created_at) - julianday(r.created_at)) * 86400000) <= 2000))
        AND (l.playback_style != 4 OR r.live_photo_video_id IS NOT NULL OR ($showLocal))
        AND NOT EXISTS (SELECT 1 FROM local_asset_entity exact_local WHERE exact_local.checksum = r.checksum
          AND (exact_local.id != l.id OR NOT ($showLocal)))
        $timelineFilter
      ORDER BY l.id, r.live_photo_video_id IS NULL, r.id
      ''',
      variables: [Variable<String>(ownerId), if (timelineUsers != null) ...timelineUsers.map(Variable<String>.new)],
      readsFrom: {
        db.localAssetEntity,
        db.remoteAssetEntity,
        db.remoteExifEntity,
        db.stackEntity,
        db.storeEntity,
        if (includeLocalMotionWithoutRemoteVideo) db.localAlbumEntity,
        if (includeLocalMotionWithoutRemoteVideo) db.localAlbumAssetEntity,
      },
    );
  }

  Future<List<QueryRow>> getPhotoMatches(String ownerId, {List<String>? timelineUsers}) async =>
      (await getPhotoMatchesWithPending(ownerId, timelineUsers: timelineUsers)).matches;

  Future<({List<QueryRow> matches, List<QueryRow> pending})> getPhotoMatchesWithPending(
    String ownerId, {
    List<String>? timelineUsers,
    bool refreshLocal = false,
  }) => _sizes.getMatches(photoMatches(ownerId, timelineUsers: timelineUsers), refreshLocal: refreshLocal);

  Stream<List<QueryRow>> watchPhotoMatches(
    String ownerId, {
    List<String>? timelineUsers,
    bool includePending = false,
    bool includeLocalMotionWithoutRemoteVideo = false,
  }) => _sizes.watchMatches(
    photoMatches(
      ownerId,
      timelineUsers: timelineUsers,
      includeLocalMotionWithoutRemoteVideo: includeLocalMotionWithoutRemoteVideo,
    ),
    includePending: includePending,
  );
}
