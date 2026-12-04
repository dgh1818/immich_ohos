import 'dart:io';

import 'package:drift/drift.dart';

Future<void> createOhosLivePhotoChecksumTable(GeneratedDatabase db) async {
  if (Platform.operatingSystem != 'ohos') {
    return;
  }
  await db.customStatement('''
    CREATE TABLE IF NOT EXISTS ohos_live_photo_checksum (
      asset_id TEXT NOT NULL REFERENCES local_asset_entity(id) ON DELETE CASCADE,
      original_checksum TEXT NOT NULL,
      upload_checksum TEXT NOT NULL,
      PRIMARY KEY (asset_id, original_checksum)
    )
  ''');
}

Future<void> saveOhosLivePhotoChecksum(
  GeneratedDatabase db,
  String assetId,
  String originalChecksum,
  String uploadChecksum,
) async {
  await db.customStatement(
    '''
    INSERT INTO ohos_live_photo_checksum (asset_id, original_checksum, upload_checksum)
    SELECT id, ?2, ?3
    FROM local_asset_entity
    WHERE id = ?1 AND (checksum = ?2 OR checksum IS NULL)
    ON CONFLICT (asset_id, original_checksum) DO UPDATE SET upload_checksum = excluded.upload_checksum
    ''',
    [assetId, originalChecksum, uploadChecksum],
  );
}

String ohosLivePhotoChecksumMatch(String local, String remote) {
  final exact = '$local.checksum = $remote.checksum';
  if (Platform.operatingSystem != 'ohos') {
    return exact;
  }
  return '''
    ($exact OR EXISTS (
      SELECT 1 FROM ohos_live_photo_checksum cid
      WHERE cid.asset_id = $local.id
        AND cid.original_checksum = $local.checksum
        AND cid.upload_checksum = $remote.checksum
        AND $remote.live_photo_video_id IS NOT NULL
    ))
  ''';
}
