import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/data/db/main/table/local/album_asset.drift.dart';
import 'package:immich_mobile/data/db/main/table/local/asset.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/infrastructure/repositories/backup.repository.drift.dart';
import 'package:immich_mobile/infrastructure/repositories/ohos_live_photo_checksum.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';

@DriftAccessor()
class BackupRepository extends DatabaseAccessor<Drift> with $BackupRepositoryMixin {
  BackupRepository(super.attachedDatabase);

  Drift get _db => attachedDatabase;

  Future<void> rememberOhosLivePhotoUpload(String assetId, String sourceChecksum, String uploadChecksum) async {
    await saveOhosLivePhotoChecksum(_db, assetId, sourceChecksum, uploadChecksum);
    _db.markTablesUpdated([_db.localAssetEntity]);
  }

  Future<String?> readRemoteUploadChecksum(String remoteId) async {
    final query = _db.select(_db.remoteAssetEntity)..where((asset) => asset.id.equals(remoteId));
    return (await query.getSingleOrNull())?.checksum;
  }

  Future<String?> findUploadedOhosLivePhoto(String userId, String sourceChecksum, String uploadChecksum) async {
    final query = _db.select(_db.remoteAssetEntity)
      ..where(
        (asset) =>
            asset.ownerId.equals(userId) &
            asset.checksum.isIn([sourceChecksum, uploadChecksum]) &
            asset.livePhotoVideoId.isNotNull(),
      )
      ..limit(1);
    return (await query.getSingleOrNull())?.id;
  }

  JoinedSelectStatement<$LocalAlbumAssetEntityTable, LocalAlbumAssetEntityData> _getExcludedSubquery() {
    return _db.localAlbumAssetEntity.selectOnly()
      ..addColumns([_db.localAlbumAssetEntity.assetId])
      ..join([
        innerJoin(
          _db.localAlbumEntity,
          _db.localAlbumAssetEntity.albumId.equalsExp(_db.localAlbumEntity.id),
          useColumns: false,
        ),
      ])
      ..where(_db.localAlbumEntity.backupSelection.equalsValue(BackupSelection.excluded));
  }

  /// Returns all backup-related counts in a single query.
  ///
  /// - total:     number of distinct assets in selected albums, excluding those that are also in excluded albums
  /// - backup:    number of those assets that already exist on the server for [userId]
  /// - remainder: number of those assets that do not yet exist on the server for [userId]
  ///              (includes processing)
  /// - processing: number of those assets that are still preparing/have a null checksum
  ///
  /// Unsupported assets that are not on the server are left out.
  Future<({int total, int remainder, int processing})> getAllCounts(String userId) async {
    final remainderFilter = Platform.isOhos
        ? '''
          NOT EXISTS (
              SELECT 1 FROM main.remote_asset_entity rae
              WHERE ${ohosLivePhotoChecksumMatch('lae', 'rae')} AND rae.owner_id = ?1
          )
          '''
        : 'rae.id IS NULL';
    final remoteJoin = Platform.isOhos
        ? ''
        : '''
          LEFT JOIN main.remote_asset_entity rae
              ON lae.checksum = rae.checksum AND rae.owner_id = ?1
          ''';
    final sql =
        '''
        SELECT
        COUNT(*) AS total_count,
        COUNT(*) FILTER (WHERE lae.checksum IS NULL) AS processing_count,
        COUNT(*) FILTER (WHERE $remainderFilter) AS remainder_count
        FROM local_asset_entity lae
        $remoteJoin
        WHERE EXISTS (
            SELECT 1
            FROM local_album_asset_entity laa
            INNER JOIN main.local_album_entity la on laa.album_id = la.id
            WHERE laa.asset_id = lae.id
                AND la.backup_selection = ?2
        )
        AND (lae.unsupported = 0 OR rae.id IS NOT NULL)
        AND NOT EXISTS (
            SELECT 1
            FROM local_album_asset_entity laa
            INNER JOIN main.local_album_entity la on laa.album_id = la.id
            WHERE laa.asset_id = lae.id
                AND la.backup_selection = ?3
        );
      ''';

    final row = await _db
        .customSelect(
          sql,
          variables: [
            Variable.withString(userId),
            Variable.withInt(BackupSelection.selected.index),
            Variable.withInt(BackupSelection.excluded.index),
          ],
          readsFrom: {_db.localAlbumAssetEntity, _db.localAlbumEntity, _db.localAssetEntity, _db.remoteAssetEntity},
        )
        .getSingle();

    final data = row.data;
    return (
      total: (data['total_count'] as int?) ?? 0,
      remainder: (data['remainder_count'] as int?) ?? 0,
      processing: (data['processing_count'] as int?) ?? 0,
    );
  }

  Future<List<LocalAsset>> getCandidates(String userId, {bool onlyHashed = true}) async {
    final selectedAlbumIds = _db.localAlbumEntity.selectOnly(distinct: true)
      ..addColumns([_db.localAlbumEntity.id])
      ..where(_db.localAlbumEntity.backupSelection.equalsValue(BackupSelection.selected));

    final query = _db.localAssetEntity.select()
      ..where(
        (lae) =>
            existsQuery(
              _db.localAlbumAssetEntity.selectOnly()
                ..addColumns([_db.localAlbumAssetEntity.assetId])
                ..where(
                  _db.localAlbumAssetEntity.albumId.isInQuery(selectedAlbumIds) &
                      _db.localAlbumAssetEntity.assetId.equalsExp(lae.id),
                ),
            ) &
            notExistsQuery(
              _db.remoteAssetEntity.selectOnly()
                ..addColumns([_db.remoteAssetEntity.checksum])
                ..where(
                  CustomExpression<bool>(ohosLivePhotoChecksumMatch('local_asset_entity', 'remote_asset_entity')) &
                      _db.remoteAssetEntity.ownerId.equals(userId),
                ),
            ) &
            lae.id.isNotInQuery(_getExcludedSubquery()),
      )
      ..where((lae) => lae.unsupported.equals(false))
      ..orderBy([(localAsset) => OrderingTerm.desc(localAsset.createdAt)]);

    if (onlyHashed) {
      query.where((lae) => lae.checksum.isNotNull());
    }

    return query.map((localAsset) => localAsset.toDto()).get();
  }

  Future<bool> markIfUnsupported(String assetId, String extension) async {
    // TODO: Move to a base backup service once the upload services are refactored
    final supported = SettingsRepository.instance.appConfig.supportedFileExtensions;
    if (supported == null || supported.contains(extension.toLowerCase())) {
      return false;
    }

    await _db.managers.localAssetEntity
        .filter((e) => e.id.equals(assetId))
        .update((o) => o(unsupported: const Value(true)));
    return true;
  }

  Future<void> clearUnsupported() {
    return _db.managers.localAssetEntity
        .filter((e) => e.unsupported.equals(true))
        .update((o) => o(unsupported: const Value(false)));
  }
}
