import { JobName, SystemMetadataKey } from 'src/enum.js';
import type { CryptoRepository } from 'src/repositories/crypto.repository.js';
import type { JobRepository } from 'src/repositories/job.repository.js';
import type { StorageRepository } from 'src/repositories/storage.repository.js';
import type { SystemMetadataRepository } from 'src/repositories/system-metadata.repository.js';

export const EXTERNAL_LIBRARY_IMAGE_HASH_BATCH_SIZE = 100;

export async function queueExternalLibraryChecksumBackfill(
  systemMetadataRepository: SystemMetadataRepository,
  jobRepository: JobRepository,
): Promise<void> {
  const state = await systemMetadataRepository.get(SystemMetadataKey.ExternalLibraryChecksumBackfill);
  if (state?.completedAt) {
    return;
  }

  await jobRepository.queue(
    state
      ? {
          name: JobName.LibraryBackfillChecksums,
          data: { backfillId: state.startedAt, afterId: state.afterId },
        }
      : { name: JobName.LibraryBackfillChecksums },
  );
}

export async function hashExternalFile(
  assetPath: string,
  storageRepository: StorageRepository,
  cryptoRepository: CryptoRepository,
) {
  const before = await storageRepository.stat(assetPath);
  const checksum = await cryptoRepository.hashFile(assetPath);
  const after = await storageRepository.stat(assetPath);

  if (before.size !== after.size || before.mtime.valueOf() !== after.mtime.valueOf()) {
    throw new Error(`File changed while hashing: ${assetPath}`);
  }

  return { checksum, stat: after };
}
