import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/data/db/main/table/local/album_asset.drift.dart';
import 'package:immich_mobile/data/db/main/table/local/asset.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/infrastructure/repositories/backup.repository.drift.dart';
import 'package:immich_mobile/infrastructure/repositories/external_photo_pairing.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/external_video_pairing.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/ohos_live_photo_checksum.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';

@DriftAccessor()
class BackupRepository extends DatabaseAccessor<Drift> with $BackupRepositoryMixin {
  BackupRepository(super.attachedDatabase);

  Drift get _db => attachedDatabase;
  late final _externalPhotoPairing = ExternalPhotoPairingRepository(_db);
  late final _externalVideoPairing = ExternalVideoPairingRepository(_db);

  /// Read from SQLite rather than an isolate-local cache; background workers
  /// can outlive the settings screen that changed this option.
  Future<bool> _externalMatchingEnabled(StoreKey<bool> key) async {
    final row = await (_db.select(_db.storeEntity)..where((entry) => entry.id.equals(key.id))).getSingleOrNull();
    return row?.intValue == 1;
  }

  Future<bool> externalVideoMatchingEnabled() => _externalMatchingEnabled(StoreKey.externalVideoTimelineMatch);

  Future<Set<String>> externalVideoMatches(String userId) async {
    if (!await externalVideoMatchingEnabled()) {
      return {};
    }
    final result = await _externalVideoPairing.getMatchesWithPending(userId, refreshLocal: true);
    return result.matches.map((row) => row.read<String>('local_id')).toSet();
  }

  Stream<Set<String>> watchExternalVideoMatches(String userId) {
    return _externalVideoPairing
        .watchMatches(userId)
        .map((rows) => rows.map((row) => row.read<String>('local_id')).toSet());
  }

  Future<bool> externalPhotoMatchingEnabled() => _externalMatchingEnabled(StoreKey.externalPhotoTimelineMatch);

  Future<Set<String>> externalPhotoMatches(String userId) async {
    if (!await externalPhotoMatchingEnabled()) {
      return {};
    }
    final rows = await _externalPhotoPairing.getPhotoMatches(userId);
    return rows.map((row) => row.read<String>('local_id')).toSet();
  }

  /// Only verified metadata matches are excluded; unknown sizes remain eligible.
  Future<Set<String>> externalPhotoBackupExclusions(String userId) async {
    if (!await externalPhotoMatchingEnabled()) {
      return {};
    }
    final result = await _externalPhotoPairing.getPhotoMatchesWithPending(userId, refreshLocal: true);
    return result.matches.map((row) => row.read<String>('local_id')).toSet();
  }

  Stream<Set<String>> watchExternalPhotoMatches(String userId) {
    return _externalPhotoPairing
        .watchPhotoMatches(userId)
        .map((rows) => rows.map((row) => row.read<String>('local_id')).toSet());
  }

  /// Defer the selected media type and unindexed tasks.
  Future<Set<String>> mediaOrUnknownIds(Iterable<String> ids, {bool photos = false}) async {
    final values = ids.toSet();
    if (values.isEmpty) {
      return {};
    }
    final rows = await _db
        .customSelect(
          '''SELECT wanted.value AS id FROM json_each(?) wanted
         LEFT JOIN local_asset_entity asset ON asset.id = wanted.value
         WHERE asset.id IS NULL OR asset.type IN (0, ?)''',
          variables: [Variable<String>(jsonEncode(values.toList())), Variable<int>(photos ? 1 : 2)],
          readsFrom: {_db.localAssetEntity},
        )
        .get();
    return rows.map((row) => row.read<String>('id')).toSet();
  }

  /// Count unverified matches separately; they are not confirmed backups.
  Future<({int matched, int processing})> getWeakMatchedCounts(String userId) async {
    final matches = {...await externalVideoMatches(userId), ...await externalPhotoMatches(userId)};
    if (matches.isEmpty) {
      return (matched: 0, processing: 0);
    }
    final row = await _db
        .customSelect(
          '''
      SELECT count(*) AS matched, count(*) FILTER (WHERE lae.checksum IS NULL) AS processing
      FROM local_asset_entity lae
      WHERE lae.id IN (SELECT value FROM json_each(?1))
        AND EXISTS (
          SELECT 1 FROM local_album_asset_entity laa JOIN local_album_entity la ON la.id = laa.album_id
          WHERE laa.asset_id = lae.id AND la.backup_selection = ?2
        )
        AND NOT EXISTS (
          SELECT 1 FROM local_album_asset_entity laa JOIN local_album_entity la ON la.id = laa.album_id
          WHERE laa.asset_id = lae.id AND la.backup_selection = ?3
        )
        AND NOT EXISTS (
          SELECT 1 FROM remote_asset_entity rae WHERE rae.owner_id = ?4 AND rae.checksum = lae.checksum
        )
      ''',
          variables: [
            Variable<String>(jsonEncode(matches.toList())),
            Variable<int>(BackupSelection.selected.index),
            Variable<int>(BackupSelection.excluded.index),
            Variable<String>(userId),
          ],
          readsFrom: {_db.localAssetEntity, _db.remoteAssetEntity, _db.localAlbumEntity, _db.localAlbumAssetEntity},
        )
        .getSingle();
    return (matched: row.read<int>('matched'), processing: row.read<int>('processing'));
  }

  Future<void> rememberOhosLivePhotoUpload(String assetId, String sourceChecksum, String uploadChecksum) async {
    await saveOhosLivePhotoChecksum(_db, assetId, sourceChecksum, uploadChecksum);
    _db.markTablesUpdated([_db.localAssetEntity]);
  }

  Future<bool> hasUploadedStill(String userId, String? checksum) async {
    if (checksum == null) {
      return false;
    }
    final query = _db.select(_db.remoteAssetEntity)
      ..where(
        (remote) =>
            remote.ownerId.equals(userId) &
            remote.checksum.equals(checksum) &
            remote.deletedAt.isNull() &
            remote.type.equalsValue(AssetType.image),
      )
      ..limit(1);
    return await query.getSingleOrNull() != null;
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
  Future<({int total, int remainder, int processing})> getAllCounts(String userId, {bool? isOhos}) async {
    isOhos ??= Platform.operatingSystem == 'ohos';
    final remainderFilter = isOhos
        ? '''
          NOT EXISTS (
              SELECT 1 FROM main.remote_asset_entity rae
              WHERE ${ohosLivePhotoChecksumMatch('lae', 'rae', isOhos: true)} AND likely(rae.owner_id = ?1)
          )
          '''
        : 'rae.id IS NULL';
    final remoteJoin = isOhos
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
        AND (lae.unsupported = 0 OR NOT ($remainderFilter))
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

  Future<List<LocalAsset>> getCandidates(
    String userId, {
    String? onlyId,
    bool pendingMotion = false,
    bool onlyHashed = true,
    bool applyExternalMatching = false,
    bool remoteSyncComplete = false,
  }) async {
    final selectedAlbumIds = _db.localAlbumEntity.selectOnly(distinct: true)
      ..addColumns([_db.localAlbumEntity.id])
      ..where(_db.localAlbumEntity.backupSelection.equalsValue(BackupSelection.selected));

    // Before ANALYZE, SQLite can prefer scanning all of an owner's assets over
    // the two checksum probes. Keep this hint in sync with getAllCounts.
    final owner = _db.remoteAssetEntity.ownerId.equals(userId);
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
                  CustomExpression<bool>(
                        ohosLivePhotoChecksumMatch(
                          'local_asset_entity',
                          'remote_asset_entity',
                          isOhos: pendingMotion ? true : null,
                        ),
                      ) &
                      (Platform.operatingSystem == 'ohos' ? FunctionCallExpression<bool>('likely', [owner]) : owner),
                ),
            ) &
            lae.id.isNotInQuery(_getExcludedSubquery()),
      )
      ..where((lae) => lae.unsupported.equals(false))
      ..orderBy([(localAsset) => OrderingTerm.desc(localAsset.createdAt)]);

    if (onlyHashed) {
      query.where((lae) => lae.checksum.isNotNull());
    }

    if (onlyId != null) query.where((lae) => lae.id.equals(onlyId));
    if (pendingMotion) {
      final remote = _db.remoteAssetEntity;
      query.where(
        (lae) =>
            lae.playbackStyle.equalsValue(AssetPlaybackStyle.livePhoto) &
            existsQuery(
              remote.selectOnly()
                ..addColumns([remote.id])
                ..where(
                  owner &
                      remote.checksum.equalsExp(lae.checksum) &
                      remote.deletedAt.isNull() &
                      remote.type.equalsValue(AssetType.image),
                ),
            ),
      );
    }
    final assets = await query.map((localAsset) => localAsset.toDto()).get();
    if (!applyExternalMatching) {
      return assets;
    }
    final matchVideos = await externalVideoMatchingEnabled();
    final matchPhotos = await externalPhotoMatchingEnabled();
    if (!matchVideos && !matchPhotos) {
      return assets;
    }
    // Defer enabled media types until a complete remote sync, never mark success.
    if (!remoteSyncComplete) {
      return assets
          .where((asset) => !(matchVideos && asset.isVideo) && !(matchPhotos && asset.isImage))
          .toList(growable: false);
    }
    final matches = {...await externalVideoMatches(userId), ...await externalPhotoBackupExclusions(userId)};
    return assets.where((asset) => !matches.contains(asset.id)).toList(growable: false);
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
