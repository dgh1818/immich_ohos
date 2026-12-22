// Frozen repair logic for the v1 fork data migration. Do not change after release.
import { Kysely, sql } from 'kysely';
import { createHash } from 'node:crypto';
import { DB } from 'src/schema/index.js';

const prepareSql = `
SET LOCAL lock_timeout = '5s';
LOCK TABLE activity, album, album_asset, asset, asset_audio, asset_edit, asset_exif,
 asset_face, asset_file, asset_job_status, asset_keyframe, asset_metadata, asset_ocr,
 asset_video, integrity_report, memory_asset, ocr_search, person, shared_link_asset,
 smart_search, stack, system_metadata, tag_asset, video_stream_session
 IN SHARE ROW EXCLUSIVE MODE;
DO $$
BEGIN
 IF EXISTS (
   SELECT 1 FROM pg_constraint c
   JOIN pg_class t ON t.oid=c.conrelid
   JOIN pg_namespace n ON n.oid=t.relnamespace
   WHERE c.contype='f' AND c.confrelid IN ('asset'::regclass,'asset_file'::regclass)
    AND (array_length(c.conkey,1)<>1 OR array_length(c.confkey,1)<>1
      OR (SELECT a.attname FROM pg_attribute a WHERE a.attrelid=c.confrelid AND a.attnum=c.confkey[1])<>'id'
      OR NOT (n.nspname='public' AND
        (t.relname||':'||(SELECT a.attname FROM pg_attribute a
          WHERE a.attrelid=c.conrelid AND a.attnum=c.conkey[1])) = ANY(ARRAY[
          'activity:assetId','album:albumThumbnailAssetId','album_asset:assetId',
          'asset:livePhotoVideoId','asset_audio:assetId','asset_edit:assetId',
          'asset_exif:assetId','asset_face:assetId','asset_file:assetId',
          'asset_job_status:assetId','asset_keyframe:assetId','asset_metadata:assetId',
          'asset_ocr:assetId','asset_video:assetId','integrity_report:assetId',
          'integrity_report:fileAssetId','memory_asset:assetId','ocr_search:assetId',
          'shared_link_asset:assetId','smart_search:assetId','stack:primaryAssetId',
          'tag_asset:assetId','video_stream_session:assetId'
        ])))
 ) THEN RAISE EXCEPTION 'Unexpected asset foreign key; duplicate repair was not applied'; END IF;
END $$;

CREATE TEMP TABLE dedup_all ON COMMIT DROP AS
WITH groups AS (
 SELECT "ownerId","libraryId","originalPath",
        min(id::text) FILTER (WHERE "checksumAlgorithm"='sha1')::uuid AS keep_id,
        min(id::text) FILTER (WHERE "checksumAlgorithm"='sha1-path')::uuid AS extra_id
 FROM asset WHERE "isExternal" AND "libraryId" IS NOT NULL
 GROUP BY "ownerId","libraryId","originalPath"
 HAVING count(*)=2 AND count(*) FILTER (WHERE "checksumAlgorithm"='sha1')=1
 AND count(*) FILTER (WHERE "checksumAlgorithm"='sha1-path')=1
 AND count(*) FILTER (WHERE "deletedAt" IS NULL AND NOT "isOffline")=2
)
SELECT g.keep_id,g.extra_id,k.type,k."originalPath",x.checksum AS path_checksum,
  (to_jsonb(k)-ARRAY['id','checksum','checksumAlgorithm','createdAt','updatedAt','updateId','thumbhash','fileCreatedAt','localDateTime']
    IS NOT DISTINCT FROM
   to_jsonb(x)-ARRAY['id','checksum','checksumAlgorithm','createdAt','updatedAt','updateId','thumbhash','fileCreatedAt','localDateTime']) AS asset_equal,
  (k."fileCreatedAt" IS DISTINCT FROM x."fileCreatedAt"
   OR k."localDateTime" IS DISTINCT FROM x."localDateTime"
   OR (ke."dateTimeOriginal" IS NOT NULL AND xe."dateTimeOriginal" IS NOT NULL
       AND ke."dateTimeOriginal" IS DISTINCT FROM xe."dateTimeOriginal")
   OR (ke."timeZone" IS NOT NULL AND xe."timeZone" IS NOT NULL
       AND ke."timeZone" IS DISTINCT FROM xe."timeZone")) AS needs_time_refresh,
  NOT ((k."fileCreatedAt" IS DISTINCT FROM x."fileCreatedAt"
        OR k."localDateTime" IS DISTINCT FROM x."localDateTime"
        OR ke."dateTimeOriginal" IS DISTINCT FROM xe."dateTimeOriginal"
        OR ke."timeZone" IS DISTINCT FROM xe."timeZone")
       AND (coalesce(ke."lockedProperties"::text[],ARRAY[]::text[]) && ARRAY['dateTimeOriginal','timeZone']
         OR coalesce(xe."lockedProperties"::text[],ARRAY[]::text[]) && ARRAY['dateTimeOriginal','timeZone'])) AS safe_time_locks,
  NOT EXISTS (
    SELECT 1 FROM jsonb_each(to_jsonb(ke)-'assetId'-'updatedAt'-'updateId') a
    JOIN jsonb_each(to_jsonb(xe)-'assetId'-'updatedAt'-'updateId') b USING(key)
    WHERE a.key NOT IN ('dateTimeOriginal','timeZone')
      AND a.value<>'null'::jsonb AND b.value<>'null'::jsonb
      AND a.value IS DISTINCT FROM b.value
  ) AND NOT (
    -- Never construct a coordinate from one record's latitude and the
    -- other's longitude when neither record contains a complete pair.
    (ke.latitude IS NOT NULL AND ke.longitude IS NULL AND xe.latitude IS NULL AND xe.longitude IS NOT NULL)
    OR (ke.latitude IS NULL AND ke.longitude IS NOT NULL AND xe.latitude IS NOT NULL AND xe.longitude IS NULL)
  ) AS no_exif_conflict,
  (xe."assetId" IS NULL OR ke."assetId" IS NOT NULL) AS has_exif_slot,
  NOT EXISTS (
    SELECT 1 FROM asset_audio z LEFT JOIN asset_audio y ON y."assetId"=k.id
    WHERE z."assetId"=x.id AND (y."assetId" IS NULL OR to_jsonb(z)-'assetId' IS DISTINCT FROM to_jsonb(y)-'assetId')
  ) AND NOT EXISTS (
    SELECT 1 FROM asset_video z LEFT JOIN asset_video y ON y."assetId"=k.id
    WHERE z."assetId"=x.id AND (y."assetId" IS NULL OR to_jsonb(z)-'assetId' IS DISTINCT FROM to_jsonb(y)-'assetId')
  ) AND NOT EXISTS (
    SELECT 1 FROM asset_keyframe z LEFT JOIN asset_keyframe y ON y."assetId"=k.id
    WHERE z."assetId"=x.id AND (y."assetId" IS NULL OR to_jsonb(z)-'assetId' IS DISTINCT FROM to_jsonb(y)-'assetId')
  ) AS same_derived,
  NOT EXISTS (
    SELECT 1 FROM asset_file f WHERE f."assetId"=x.id AND (
      f.type NOT IN ('preview','thumbnail') OR f."isEdited" OR NOT EXISTS (
       SELECT 1 FROM asset_file y WHERE y."assetId"=k.id AND y.type=f.type AND y."isEdited"=f."isEdited"
      ) OR EXISTS (SELECT 1 FROM integrity_report r WHERE r."fileAssetId"=f.id))
  ) AS safe_files,
  NOT EXISTS (SELECT 1 FROM activity y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM album y WHERE y."albumThumbnailAssetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM album_asset y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM asset_edit y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM asset_face y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM person y WHERE y."faceAssetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM asset_metadata y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM asset_ocr y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM integrity_report y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM memory_asset y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM ocr_search y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM shared_link_asset y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM smart_search y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM stack y WHERE y."primaryAssetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM tag_asset y WHERE y."assetId"=x.id)
    AND NOT EXISTS (SELECT 1 FROM video_stream_session y WHERE y."assetId"=x.id)
    AS safe_relations,
  NOT EXISTS (SELECT 1 FROM asset y WHERE y."livePhotoVideoId"=x.id AND
    (y."ownerId"<>k."ownerId" OR y."libraryId" IS DISTINCT FROM k."libraryId"
     OR y.type<>'IMAGE' OR k.type<>'VIDEO')) AS safe_incoming_live
FROM groups g JOIN asset k ON k.id=g.keep_id JOIN asset x ON x.id=g.extra_id
LEFT JOIN asset_exif ke ON ke."assetId"=k.id LEFT JOIN asset_exif xe ON xe."assetId"=x.id;
`;
const applySql = `CREATE TEMP TABLE dedup_selected ON COMMIT DROP AS
 SELECT keep_id,extra_id,needs_time_refresh FROM dedup_all
 WHERE asset_equal AND extra_id IN (SELECT extra_id FROM dedup_verified_path_ids) AND no_exif_conflict AND has_exif_slot
   AND safe_time_locks AND same_derived AND safe_files AND safe_relations AND safe_incoming_live
   AND (NOT needs_time_refresh OR EXISTS (SELECT 1 FROM asset_exif WHERE "assetId"=keep_id))
 ORDER BY keep_id LIMIT 200;

-- Persist a before-image inside the existing metadata table in the same
-- transaction. A separate complete database backup is still required.
INSERT INTO system_metadata(key,value)
SELECT 'external-library-duplicate-backup-v1-'||gen_random_uuid()::text,
  jsonb_build_object(
    'pairs',jsonb_build_array(to_jsonb(p)),
    'assets',(SELECT coalesce(jsonb_agg(to_jsonb(a)),'[]') FROM asset a
      WHERE a.id IN (p.keep_id,p.extra_id) OR a."livePhotoVideoId"=p.extra_id),
    'exif',(SELECT coalesce(jsonb_agg(to_jsonb(a)),'[]') FROM asset_exif a
      WHERE a."assetId" IN (p.keep_id,p.extra_id)),
    'files',(SELECT coalesce(jsonb_agg(to_jsonb(a)),'[]') FROM asset_file a
      WHERE a."assetId"=p.extra_id),
    'audio',(SELECT coalesce(jsonb_agg(to_jsonb(a)),'[]') FROM asset_audio a
      WHERE a."assetId"=p.extra_id),
    'video',(SELECT coalesce(jsonb_agg(to_jsonb(a)),'[]') FROM asset_video a
      WHERE a."assetId"=p.extra_id),
    'keyframe',(SELECT coalesce(jsonb_agg(to_jsonb(a)),'[]') FROM asset_keyframe a
      WHERE a."assetId"=p.extra_id),
    'jobs',(SELECT coalesce(jsonb_agg(to_jsonb(a)),'[]') FROM asset_job_status a
      WHERE a."assetId"=p.extra_id)
  )
FROM dedup_selected p;

INSERT INTO system_metadata(key,value)
SELECT 'external-library-duplicate-reparse-v1',
 jsonb_build_object('pending',jsonb_agg(jsonb_build_object(
   'id',k.id,'originalPath',k."originalPath",'fileCreatedAt',k."fileCreatedAt",
   'localDateTime',k."localDateTime",'dateTimeOriginal',e."dateTimeOriginal",'timeZone',e."timeZone"
 ) ORDER BY k.id))
FROM dedup_selected p JOIN asset k ON k.id=p.keep_id
JOIN asset_exif e ON e."assetId"=k.id WHERE p.needs_time_refresh
HAVING count(*)>0
ON CONFLICT (key) DO UPDATE SET value = system_metadata.value || jsonb_build_object(
 'pending', coalesce(system_metadata.value->'pending','[]'::jsonb) || (excluded.value->'pending'));

-- Generic null-only EXIF enrichment avoids losing a non-null camera, GPS or
-- other field. Conflicting non-null EXIF values were filtered in preflight.
DO $$
DECLARE column_names text; select_names text;
BEGIN
 SELECT string_agg(format('%I',attname),',' ORDER BY attnum),
        string_agg(format('merged.%I',attname),',' ORDER BY attnum)
 INTO column_names,select_names
 FROM pg_attribute
 WHERE attrelid='asset_exif'::regclass AND attnum>0 AND NOT attisdropped
   AND attname NOT IN ('assetId','updatedAt','updateId');
 EXECUTE format(
  'UPDATE asset_exif AS e SET (%s) = (SELECT %s FROM jsonb_populate_record(e,
    jsonb_strip_nulls(to_jsonb(other) - ARRAY[''assetId'',''updatedAt'',''updateId'']
     - CASE WHEN p.needs_time_refresh THEN ARRAY[''dateTimeOriginal'',''timeZone''] ELSE ARRAY[]::text[] END)) AS merged)
   FROM dedup_selected p JOIN asset_exif other ON other."assetId"=p.extra_id
   WHERE e."assetId"=p.keep_id AND EXISTS (
     SELECT 1 FROM jsonb_each(to_jsonb(e)-ARRAY[''assetId'',''updatedAt'',''updateId'']) kv
     WHERE kv.value=''null''::jsonb AND (to_jsonb(other)->kv.key)<>''null''::jsonb
       AND (NOT p.needs_time_refresh OR kv.key NOT IN (''dateTimeOriginal'',''timeZone'')))',
  column_names,select_names);
END $$;

UPDATE asset a SET "livePhotoVideoId"=p.keep_id
 FROM dedup_selected p WHERE a."livePhotoVideoId"=p.extra_id;
DELETE FROM asset a USING dedup_selected p WHERE a.id=p.extra_id;

`;

export type ExternalDuplicateRepairResult = {
  candidates: number;
  selected: number;
  refresh: number;
  remaining: number;
};
/** Run one bounded batch inside the caller's transaction, including a migration transaction. */
export async function repairExternalDuplicatePathsInTransaction(
  db: Kysely<DB>,
): Promise<ExternalDuplicateRepairResult> {
  await sql`SET LOCAL lock_timeout = '5s'`.execute(db);
  await sql`LOCK TABLE asset IN SHARE ROW EXCLUSIVE MODE`.execute(db);
  const {
    rows: [check],
  } = await sql<{ exists: boolean }>`
    SELECT EXISTS (SELECT 1 FROM asset WHERE "isExternal" AND "libraryId" IS NOT NULL AND "deletedAt" IS NULL
      GROUP BY "ownerId", "libraryId", "originalPath" HAVING count(*) > 1) AS "exists"
  `.execute(db);
  if (!check.exists) {
    return { candidates: 0, selected: 0, refresh: 0, remaining: 0 };
  }

  await sql.raw(prepareSql).execute(db);
  await sql`CREATE TEMP TABLE dedup_verified_path_ids (extra_id uuid PRIMARY KEY) ON COMMIT DROP`.execute(db);
  let after: string | undefined;
  let verified = 0;
  while (verified < 200) {
    const { rows } = await sql<{ extra_id: string; originalPath: string; path_checksum: Uint8Array }>`
      SELECT extra_id, "originalPath", path_checksum FROM dedup_all
      WHERE asset_equal AND no_exif_conflict AND has_exif_slot AND safe_time_locks
        AND same_derived AND safe_files AND safe_relations AND safe_incoming_live
        AND (NOT needs_time_refresh OR EXISTS (SELECT 1 FROM asset_exif WHERE "assetId"=keep_id))
        ${after ? sql`AND extra_id > ${after}::uuid` : sql``}
      ORDER BY extra_id LIMIT 500
    `.execute(db);
    if (rows.length === 0) {
      break;
    }
    const ids: string[] = [];
    for (const row of rows) {
      const expected = createHash('sha1').update(`path:${row.originalPath}`, 'utf8').digest();
      if (!expected.equals(Buffer.from(row.path_checksum))) {
        continue;
      }
      ids.push(row.extra_id);
      if (verified + ids.length === 200) {
        break;
      }
    }
    if (ids.length > 0) {
      await sql`INSERT INTO dedup_verified_path_ids (extra_id) VALUES ${sql.join(ids.map((id) => sql`(${id}::uuid)`))}`.execute(
        db,
      );
      verified += ids.length;
    }
    after = rows.at(-1)!.extra_id;
  }

  await sql.raw(applySql).execute(db);
  const {
    rows: [result],
  } = await sql<ExternalDuplicateRepairResult>`
    SELECT (SELECT count(*)::int FROM dedup_all) AS candidates,
           (SELECT count(*)::int FROM dedup_selected) AS selected,
           (SELECT count(*)::int FROM dedup_selected WHERE needs_time_refresh) AS refresh,
           (SELECT count(*)::int FROM (
             SELECT 1 FROM asset WHERE "isExternal" AND "libraryId" IS NOT NULL AND "deletedAt" IS NULL
             GROUP BY "ownerId", "libraryId", "originalPath" HAVING count(*) > 1
           ) duplicate_paths) AS remaining
  `.execute(db);
  return result;
}
