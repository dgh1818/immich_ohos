import 'package:drift/drift.dart';
import 'package:immich_mobile/data/db/main/database.dart';

/// Metadata-only candidates, never evidence that two files have the same bytes.
class ExternalVideoPairingRepository {
  const ExternalVideoPairingRepository(this.db);

  final Drift db;

  Selectable<QueryRow> matches(String ownerId, {List<String>? timelineUsers}) {
    final users = timelineUsers == null ? '' : List.filled(timelineUsers.length, '?').join(', ');
    final timelineFilter = timelineUsers == null
        ? ''
        : '''
          AND r.visibility = 0 AND r.group_date IS NOT NULL
          AND (r.stack_id IS NULL OR r.id = s.primary_asset_id)
          AND NOT EXISTS (SELECT 1 FROM remote_asset_entity exact_remote
            WHERE exact_remote.checksum = l.checksum AND exact_remote.owner_id IN ($users))
        ''';
    return db.customSelect(
      '''
      WITH local_videos AS (
        SELECT id, name, duration_ms, checksum FROM local_asset_entity
        WHERE type = 2 AND duration_ms > 0
          AND instr(name, '/') = 0 AND instr(name, char(92)) = 0
          AND CASE WHEN instr(name, '.') = 0 THEN length(name)
              ELSE length(rtrim(name, replace(name, '.', ''))) - 1 END >= 16
        LIMIT -1
      ), candidates AS (
        SELECT l.id AS local_id, r.id AS remote_id
        FROM local_videos l JOIN remote_asset_entity r ON r.name = l.name
        WHERE r.owner_id = ? AND r.library_id IS NOT NULL AND r.deleted_at IS NULL
          AND r.type = 2 AND r.duration_ms > 0 AND abs(l.duration_ms - r.duration_ms) <= 1000
        LIMIT -1
      ), local_unique AS (
        SELECT local_id, min(remote_id) AS remote_id FROM candidates
        GROUP BY local_id HAVING count(*) = 1
      ), remote_unique AS (
        SELECT remote_id FROM candidates GROUP BY remote_id HAVING count(*) = 1
      )
      SELECT l.id AS local_id, r.id AS remote_id
      FROM local_unique p JOIN remote_unique u ON u.remote_id = p.remote_id
      JOIN local_asset_entity l ON l.id = p.local_id
      JOIN remote_asset_entity r ON r.id = p.remote_id
      LEFT JOIN stack_entity s ON s.id = r.stack_id
      WHERE NOT EXISTS (SELECT 1 FROM local_asset_entity exact_local WHERE exact_local.checksum = r.checksum)
      $timelineFilter
      ORDER BY l.id
      ''',
      variables: [Variable<String>(ownerId), if (timelineUsers != null) ...timelineUsers.map(Variable<String>.new)],
      readsFrom: {db.localAssetEntity, db.remoteAssetEntity, db.stackEntity},
    );
  }
}
