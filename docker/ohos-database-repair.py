#!/usr/bin/env python3
"""Diagnose or retire known OHOS migration markers before switching to official Immich."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import uuid


LEGACY = (
    '1781748259837-AllowDuplicateExternalLibraryChecksums',
    '1781960000000-RestoreExternalLibraryChecksumUniqueness',
    '1782500000000-RestoreExternalLibraryPathChecksums',
)
OFFICIAL_IMAGE = re.compile(r'^ghcr\.io/immich-app/immich-server(?::v[0-9]+\.[0-9]+\.[0-9]+(?:-rc\.[0-9]+)?|@sha256:[a-f0-9]{64})$')
MIGRATION_FILE = re.compile(r'^[0-9]{13}-[A-Za-z0-9_.-]+\.js$')

# Match the same unique external-library index required by the server's migration guard.
VALID_INDEX = '''EXISTS (
  SELECT 1 FROM pg_index i
  JOIN pg_class idx ON idx.oid = i.indexrelid
  JOIN pg_class tbl ON tbl.oid = i.indrelid AND tbl.relnamespace = idx.relnamespace
  JOIN pg_am am ON am.oid = idx.relam
  JOIN pg_attribute owner_col ON owner_col.attrelid = i.indrelid AND owner_col.attnum = i.indkey[0]
  JOIN pg_attribute library_col ON library_col.attrelid = i.indrelid AND library_col.attnum = i.indkey[1]
  JOIN pg_attribute checksum_col ON checksum_col.attrelid = i.indrelid AND checksum_col.attnum = i.indkey[2]
  JOIN pg_opclass uuid_ops ON uuid_ops.oid = i.indclass[0] AND uuid_ops.oid = i.indclass[1]
  JOIN pg_opclass bytea_ops ON bytea_ops.oid = i.indclass[2]
  WHERE tbl.oid = to_regclass('asset') AND idx.relname = 'asset_ownerId_libraryId_checksum_idx'
    AND am.amname = 'btree' AND i.indisunique AND i.indisvalid AND i.indisready
    AND i.indislive AND i.indimmediate AND NOT i.indisexclusion AND i.indexprs IS NULL
    AND i.indnkeyatts = 3 AND i.indnatts = 3
    AND owner_col.attname = 'ownerId' AND NOT owner_col.attisdropped
    AND library_col.attname = 'libraryId' AND NOT library_col.attisdropped
    AND checksum_col.attname = 'checksum' AND NOT checksum_col.attisdropped
    AND uuid_ops.opcname = 'uuid_ops' AND uuid_ops.opcmethod = am.oid
    AND uuid_ops.opcnamespace = 'pg_catalog'::regnamespace
    AND bytea_ops.opcname = 'bytea_ops' AND bytea_ops.opcmethod = am.oid
    AND bytea_ops.opcnamespace = 'pg_catalog'::regnamespace
    AND i.indcollation[0] = 0 AND i.indcollation[1] = 0 AND i.indcollation[2] = 0
    AND i.indoption[0] = 0 AND i.indoption[1] = 0 AND i.indoption[2] = 0
    AND NOT COALESCE((to_jsonb(i)->>'indnullsnotdistinct')::boolean, false)
    AND pg_get_expr(i.indpred, i.indrelid, false) = '("libraryId" IS NOT NULL)'
)'''
OTHER_CLIENTS = """EXISTS (
  SELECT 1 FROM pg_stat_activity WHERE datname = current_database()
    AND pid <> pg_backend_pid() AND backend_type = 'client backend'
)"""


def docker(*args, input_text=None):
    result = subprocess.run(['docker', *args], input=input_text, text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or 'Docker command failed')
    return result.stdout.strip()


def migration_names(image):
    if not OFFICIAL_IMAGE.fullmatch(image):
        raise RuntimeError('Target must be a pinned official ghcr.io/immich-app/immich-server:vX.Y.Z image or digest')
    image_id = docker('image', 'inspect', '--format', '{{.Id}}', image)
    container = ''
    try:
        container = docker('create', '--name', f'immich-migration-inspect-{uuid.uuid4().hex}',
                           '--network', 'none', '--entrypoint', '/bin/false', image_id)
        with tempfile.TemporaryDirectory(prefix='immich-migrations-') as directory:
            docker('cp', f'{container}:/usr/src/app/server/dist/schema/migrations/.', directory)
            names = sorted(path.name[:-3] for path in Path(directory).iterdir()
                           if path.is_file() and MIGRATION_FILE.fullmatch(path.name))
    finally:
        if container:
            docker('rm', container)
    if not names:
        raise RuntimeError('The target image has no supported Kysely migration files')
    return names


def sql_array(values):
    return 'ARRAY[' + ','.join("'" + value.replace("'", "''") + "'" for value in values) + ']::text[]'


def psql(args, sql):
    return docker('exec', '-i', args.container, 'psql', '-X', '-qAt', '-v', 'ON_ERROR_STOP=1',
                  '-U', args.user, '-d', args.database, input_text=sql)


def diagnose(args):
    output = psql(args, f'''
      BEGIN READ ONLY;
      SELECT json_build_object(
        'postgres_version', current_setting('server_version'),
        'history', (SELECT COALESCE(json_agg(name ORDER BY name), '[]'::json) FROM kysely_migrations),
        'valid_unique_index', {VALID_INDEX},
        'other_clients', {OTHER_CLIENTS}
      )::text;
      ROLLBACK;
    ''')
    return json.loads(output)


def backup(args, path):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'wb') as destination:
        result = subprocess.run(['docker', 'exec', args.container, 'pg_dump', '-U', args.user,
                                 '-d', args.database, '-Fc', '--no-owner', '--no-acl'],
                                stdout=destination, stderr=subprocess.PIPE)
    if result.returncode or path.stat().st_size == 0:
        raise RuntimeError(f'Backup failed; do not use the incomplete file: {path}')
    with path.open('rb') as source:
        result = subprocess.run(['docker', 'exec', '-i', args.container, 'pg_restore', '--list'],
                                stdin=source, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    if result.returncode:
        raise RuntimeError(f'Backup archive list could not be read: {path}')


def apply(args, target):
    legacy = sql_array(LEGACY)
    manifest = sql_array(target)
    psql(args, f'''
      BEGIN;
      SET LOCAL lock_timeout = '5s';
      DO $$ BEGIN
        IF NOT pg_try_advisory_xact_lock(3853314791062309107::bigint) THEN
          RAISE EXCEPTION 'Another database migration is running';
        END IF;
      END $$;
      LOCK TABLE kysely_migrations IN ACCESS EXCLUSIVE MODE;
      LOCK TABLE asset IN ACCESS EXCLUSIVE MODE;
      DO $$ BEGIN
        IF {OTHER_CLIENTS} THEN
          RAISE EXCEPTION 'Other clients are connected; stop all Immich servers first';
        END IF;
        IF NOT {VALID_INDEX} THEN
          RAISE EXCEPTION 'The expected unique external-library index is missing or different';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM kysely_migrations WHERE name = ANY({legacy})) THEN
          RAISE EXCEPTION 'No recognized legacy migration marker remains';
        END IF;
        IF EXISTS (SELECT 1 FROM kysely_migrations WHERE NOT (name = ANY({legacy}))
                   AND NOT (name = ANY({manifest}))) THEN
          RAISE EXCEPTION 'A non-legacy migration is absent from the target image';
        END IF;
        IF EXISTS (
          SELECT 1 FROM unnest({manifest}) AS target(name)
          WHERE target.name < (SELECT max(name) FROM kysely_migrations WHERE NOT (name = ANY({legacy})))
            AND NOT EXISTS (SELECT 1 FROM kysely_migrations WHERE name = target.name)
        ) THEN
          RAISE EXCEPTION 'The applied migration history is not a prefix of the target image';
        END IF;
        DELETE FROM kysely_migrations WHERE name = ANY({legacy});
      END $$;
      COMMIT;
    ''')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--container', required=True, help='PostgreSQL container name')
    parser.add_argument('--database', required=True, help='Immich database name')
    parser.add_argument('--user', required=True, help='PostgreSQL user')
    parser.add_argument('--target-image', required=True, help='locally available pinned official Immich server image')
    parser.add_argument('--apply', action='store_true', help='remove recognized migration markers after checks')
    parser.add_argument('--backup', type=Path, help='new local backup file, required with --apply')
    args = parser.parse_args()
    if args.apply != (args.backup is not None):
        parser.error('--apply and --backup must be supplied together')

    target = migration_names(args.target_image)
    result = diagnose(args)
    history = set(result['history'])
    found = sorted(history.intersection(LEGACY))
    unknown = sorted(history.difference(LEGACY).difference(target))
    applied = sorted(history.difference(LEGACY))
    missing_earlier = [name for name in target if applied and name < applied[-1] and name not in history]
    print(f"PostgreSQL {result['postgres_version']}; applied migrations: {len(history)}")
    print('Recognized legacy markers:', ', '.join(found) if found else 'none')
    print('Expected unique external-library index:', 'yes' if result['valid_unique_index'] else 'no')
    print('Other database clients:', 'yes' if result['other_clients'] else 'no')
    print('Migrations absent from target:', ', '.join(unknown) if unknown else 'none')
    print('Missing earlier target migrations:', ', '.join(missing_earlier) if missing_earlier else 'none')
    if not args.apply:
        print('Diagnostic only: no database changes made')
        return
    if not found or unknown or missing_earlier or not result['valid_unique_index'] or result['other_clients']:
        raise RuntimeError('Checks did not permit repair; no changes were made')
    backup_path = args.backup.resolve()
    backup(args, backup_path)
    print(f'Backup archive created and its contents list verified: {backup_path}', flush=True)
    apply(args, target)
    print('Removed recognized legacy migration markers; asset rows and checksums were not changed')


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError, json.JSONDecodeError) as error:
        print(f'Error: {error}', file=sys.stderr)
        sys.exit(1)
