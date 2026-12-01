"""Integration tests; require local postgres:17-alpine and official Immich v3.3.5 images."""

import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
import uuid


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'docker' / 'ohos-database-repair.py'
OFFICIAL = 'ghcr.io/immich-app/immich-server:v3.3.5'
POSTGRES = 'postgres:17-alpine'
spec = importlib.util.spec_from_file_location('ohos_database_repair', SCRIPT)
repair = importlib.util.module_from_spec(spec)
spec.loader.exec_module(repair)


def command(*args, input_text=None, check=True):
    return subprocess.run(args, input=input_text, capture_output=True, text=True, check=check)


class RepairIntegrationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        for image in (POSTGRES, OFFICIAL):
            if command('docker', 'image', 'inspect', image, check=False).returncode:
                raise unittest.SkipTest(f'Pull {image} before running the integration tests')
        cls.migrations = repair.migration_names(OFFICIAL)
        cls.container = command(
            'docker', 'run', '-d', '--network', 'none', '--label', 'immich.repair-test=true',
            '-e', 'POSTGRES_PASSWORD=isolated_test', POSTGRES,
        ).stdout.strip()
        try:
            deadline = time.monotonic() + 60
            while time.monotonic() < deadline:
                if command('docker', 'exec', cls.container, 'pg_isready', '-U', 'postgres', check=False).returncode == 0:
                    break
                time.sleep(1)
            else:
                raise RuntimeError('Test PostgreSQL did not become ready')
        except BaseException:
            command('docker', 'rm', '-fv', cls.container, check=False)
            raise

    @classmethod
    def tearDownClass(cls):
        command('docker', 'rm', '-fv', cls.container, check=False)

    def setUp(self):
        self.database = 'repair_test_' + uuid.uuid4().hex
        command('docker', 'exec', self.container, 'createdb', '-U', 'postgres', self.database)
        self.addCleanup(command, 'docker', 'exec', self.container, 'dropdb', '-U', 'postgres', self.database)
        self.directory = tempfile.TemporaryDirectory(prefix='immich-repair-test-')
        self.addCleanup(self.directory.cleanup)
        self.backup = Path(self.directory.name) / 'backup.dump'
        self.sql(f'''
          CREATE TABLE kysely_migrations (name text PRIMARY KEY, timestamp text NOT NULL);
          CREATE TABLE asset (id integer PRIMARY KEY, "ownerId" uuid NOT NULL, "libraryId" uuid, checksum bytea);
          CREATE UNIQUE INDEX "asset_ownerId_libraryId_checksum_idx"
            ON asset ("ownerId", "libraryId", checksum) WHERE "libraryId" IS NOT NULL;
          INSERT INTO asset VALUES (1, '00000000-0000-0000-0000-000000000001',
                                    '00000000-0000-0000-0000-000000000002', decode('0102', 'hex'));
          INSERT INTO kysely_migrations VALUES ('{self.migrations[0]}', '2026-01-01T00:00:00Z');
          INSERT INTO kysely_migrations VALUES ('{repair.LEGACY[0]}', '2026-01-01T00:00:01Z');
          INSERT INTO kysely_migrations VALUES ('{repair.LEGACY[2]}', '2026-01-01T00:00:02Z');
        ''')

    def sql(self, statement):
        return command('docker', 'exec', '-i', self.container, 'psql', '-X', '-qAt', '-v', 'ON_ERROR_STOP=1',
                       '-U', 'postgres', '-d', self.database, input_text=statement).stdout.strip()

    def tool(self, *args):
        return command(sys.executable, str(SCRIPT), '--container', self.container, '--database', self.database,
                       '--user', 'postgres', '--target-image', OFFICIAL, *args, check=False)

    def markers(self):
        return self.sql("SELECT count(*) FROM kysely_migrations WHERE name LIKE '%ExternalLibrary%'")

    def test_diagnostic_and_repair_preserve_asset_and_make_restorable_backup(self):
        before = self.sql("SELECT id || ':' || encode(checksum, 'hex') FROM asset")
        self.assertEqual(self.tool().returncode, 0)
        self.assertEqual(self.markers(), '2')
        self.assertFalse(self.backup.exists())
        result = self.tool('--apply', '--backup', str(self.backup))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.markers(), '0')
        self.assertEqual(self.sql("SELECT id || ':' || encode(checksum, 'hex') FROM asset"), before)
        restored = 'repair_test_' + uuid.uuid4().hex
        command('docker', 'exec', self.container, 'createdb', '-U', 'postgres', restored)
        self.addCleanup(command, 'docker', 'exec', self.container, 'dropdb', '-U', 'postgres', restored)
        with self.backup.open('rb') as archive:
            result = subprocess.run(['docker', 'exec', '-i', self.container, 'pg_restore', '-U', 'postgres',
                                     '-d', restored, '--exit-on-error'], stdin=archive, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(command('docker', 'exec', self.container, 'psql', '-U', 'postgres', '-d', restored,
                                 '-At', '-c', 'SELECT count(*) FROM kysely_migrations').stdout.strip(), '3')

    def test_unknown_migration_is_not_removed(self):
        self.sql("INSERT INTO kysely_migrations VALUES ('9999999999999-FutureMigration', '2099-01-01T00:00:00Z')")
        result = self.tool('--apply', '--backup', str(self.backup))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('9999999999999-FutureMigration', result.stdout)
        self.assertEqual(self.markers(), '2')
        self.assertFalse(self.backup.exists())

    def test_non_unique_index_is_not_repaired_implicitly(self):
        self.sql('''DROP INDEX "asset_ownerId_libraryId_checksum_idx";
                    CREATE INDEX "asset_ownerId_libraryId_checksum_idx" ON asset
                    ("ownerId", "libraryId", checksum) WHERE "libraryId" IS NOT NULL''')
        result = self.tool('--apply', '--backup', str(self.backup))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Expected unique external-library index: no', result.stdout)
        self.assertEqual(self.markers(), '2')
        self.assertFalse(self.backup.exists())

    def test_gap_in_target_history_is_rejected(self):
        self.sql(f"INSERT INTO kysely_migrations VALUES ('{self.migrations[3]}', '2026-01-01T00:00:03Z')")
        result = self.tool('--apply', '--backup', str(self.backup))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(self.migrations[1], result.stdout)
        self.assertEqual(self.markers(), '2')
        self.assertFalse(self.backup.exists())

    def test_existing_backup_is_not_overwritten(self):
        self.backup.write_bytes(b'keep-existing-backup')
        result = self.tool('--apply', '--backup', str(self.backup))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.backup.read_bytes(), b'keep-existing-backup')
        self.assertEqual(self.markers(), '2')

    def test_other_database_clients_block_repair(self):
        client = subprocess.Popen(
            ['docker', 'exec', '-e', 'PGAPPNAME=immich_repair_test_busy', self.container, 'psql',
             '-U', 'postgres', '-d', self.database, '-c', 'SELECT pg_sleep(30)'],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        try:
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if self.sql("SELECT count(*) FROM pg_stat_activity WHERE application_name = 'immich_repair_test_busy'") == '1':
                    break
                time.sleep(0.1)
            else:
                self.fail('Test client did not connect')
            result = self.tool('--apply', '--backup', str(self.backup))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('Other database clients: yes', result.stdout)
            self.assertEqual(self.markers(), '2')
            self.assertFalse(self.backup.exists())
        finally:
            self.sql("SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = 'immich_repair_test_busy'")
            client.communicate(timeout=5)


if __name__ == '__main__':
    unittest.main()
